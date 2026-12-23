"""可丢弃 Compose 项目的 HTTPS 验收；只生成测试证书，不访问 ACME。"""

import http.client
import json
import logging
import os
import shutil
import socket
import ssl
import subprocess
import tempfile
import time
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from uuid import uuid4

import nutrition_check
from https_probe import STATUS_PATH, TLSCheckError, probe
from release_probe import status_of, status_path
from test_https_probe import create_test_certificates
from tls import TLSManager

logger = logging.getLogger(__name__)


def free_ports():
    with socket.socket() as first, socket.socket() as second:
        first.bind(("127.0.0.1", 0))
        second.bind(("127.0.0.1", 0))
        return first.getsockname()[1], second.getsockname()[1]


def expect_rejected(operation):
    try:
        operation()
    except TLSCheckError:
        logger.info("Invalid candidate or failed status was correctly rejected")
        return
    raise AssertionError("invalid candidate or failed status was accepted")


def expect_fingerprint(verify, expected):
    # nginx 热加载时旧 worker 可能短暂继续完成 TLS 握手。
    deadline = time.monotonic() + 10
    while True:
        actual = verify()
        if actual == expected:
            return
        assert time.monotonic() < deadline, (actual, expected)
        time.sleep(0.25)


def check():
    source = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(prefix="repflow-https-check-") as temporary:
        root = Path(temporary)
        for name in (
            "compose.yaml",
            "compose.tls.yaml",
            "nginx.conf",
            "nginx.acme.conf",
            "nginx.tls.conf",
        ):
            shutil.copyfile(source / name, root / name)
        shutil.copytree(source / "web-placeholder", root / "web-placeholder")
        create_test_certificates(root)
        http_port, https_port = free_ports()
        environment = dict(
            os.environ,
            POSTGRES_DB="repflow_https_test",
            POSTGRES_USER="repflow_https_test",
            POSTGRES_PASSWORD="repflow_https_test_only",
            HTTP_BIND="127.0.0.1",
            ACME_HTTP_PORT=str(http_port),
            HTTPS_PORT=str(https_port),
            TLS_STATE_DIR=str(root / "tls"),
            TLS_NGINX_CONFIG=str(root / "nginx.tls.conf"),
        )
        for name in ("TLS_CERT_DIR", "CERTBOT_IMAGE", "WEB_DIST_DIR"):
            environment.pop(name, None)
        compose = [
            "docker",
            "compose",
            "--env-file",
            os.devnull,
            "-p",
            f"repflow-https-check-{os.getpid()}",
            "-f",
            str(root / "compose.yaml"),
            "-f",
            str(root / "compose.tls.yaml"),
        ]
        manager = TLSManager(
            root / "tls", "127.0.0.1", compose, environment, cafile=root / "ca.pem"
        )
        manager.initialize()

        def command(*arguments):
            return subprocess.run(
                [*compose, *arguments],
                env=environment,
                text=True,
                capture_output=True,
                check=True,
                timeout=180,
            ).stdout

        def verify():
            return probe("127.0.0.1", https_port, cafile=root / "ca.pem")

        def expect_route(url, status, context=None):
            try:
                with urlopen(url, timeout=5, context=context) as response:
                    actual = response.status
            except HTTPError as error:
                actual = error.code
                error.close()
            assert actual == status, (actual, status)

        try:
            command("config", "--quiet")
            version = command("run", "--rm", "--no-deps", "certbot", "--version")
            assert version.strip() == "certbot 5.9.0", version
            command("up", "-d", "--wait", "--wait-timeout", "120", "db", "api")
            manager.bootstrap()
            challenge = manager.state / "webroot/.well-known/acme-challenge/probe"
            challenge.parent.mkdir(parents=True, exist_ok=True)
            challenge.write_text("repflow-http-01-test")
            for attempt in range(10):
                try:
                    with urlopen(
                        f"http://127.0.0.1:{http_port}/.well-known/acme-challenge/probe",
                        timeout=5,
                    ) as response:
                        assert response.read() == b"repflow-http-01-test"
                    break
                except HTTPError:
                    raise
                except (OSError, http.client.HTTPException):
                    if attempt == 9:
                        raise
                    time.sleep(0.25)
            manager.lineage.mkdir(parents=True)
            shutil.copyfile(root / "certificate.pem", manager.lineage / "fullchain.pem")
            shutil.copyfile(root / "key.pem", manager.lineage / "privkey.pem")
            (manager.lineage / "privkey.pem").chmod(0o600)
            manager.activate(recreate=True)
            original = verify()
            for path in (
                "/",
                "/api/v1/nutrition/foods",
                "/api/v1/nutrition/analyses",
                "/health",
                "/docs",
                "/docs/openapi.yaml",
                "/docs/templates.yaml",
                STATUS_PATH,
                "/api/v1/auth/login",
                "/api/v1/auth/password",
                "/api/v1/workouts",
                "/api/v1/templates",
            ):
                expect_route(f"http://127.0.0.1:{http_port}{path}", 404)
            tls_context = ssl.create_default_context(cafile=root / "ca.pem")
            for path, status in (
                ("/api/v1/auth/login", 405),
                ("/api/v1/auth/password", 405),
                ("/api/v1/workouts", 401),
                ("/api/v1/templates", 401),
                ("/api/v1/templates/00000000-0000-4000-8000-000000000001", 401),
                ("/api/v1/nutrition/foods", 401),
                ("/api/v1/nutrition/meals/00000000-0000-4000-8000-000000000001", 401),
                ("/api", 404),
                ("/api/v1/nutrition/admin", 404),
                ("/api/v1/templates/00000000-0000-4000-8000-000000000001/extra", 404),
                ("/api/v1/unknown", 404),
                ("/docs/missing", 404),
                ("/openapi.json", 404),
                ("/.well-known/unknown", 404),
                ("/assets/missing.js", 404),
            ):
                expect_route(
                    f"https://127.0.0.1:{https_port}{path}", status, tls_context
                )
            docs_url = f"https://127.0.0.1:{https_port}"
            placeholder_bytes = (source / "web-placeholder/index.html").read_bytes()
            for web_path in ("/", "/index.html", "/workouts/demo"):
                with urlopen(
                    docs_url + web_path, timeout=5, context=tls_context
                ) as response:
                    assert response.status == 200, web_path
                    assert response.headers.get_content_type() == "text/html", web_path
                    assert response.headers["cache-control"] == "no-cache", web_path
                    assert response.headers["x-content-type-options"] == "nosniff", (
                        web_path
                    )
                    assert response.read() == placeholder_bytes, web_path
            assets = root / "web-placeholder/assets"
            assets.mkdir()
            (assets / "probe.js").write_text("export const ok = true;\n")
            (assets / "probe.css").write_text("body { margin: 0; }\n")
            for asset_path, allowed_types in (
                ("/assets/probe.js", {"text/javascript", "application/javascript"}),
                ("/assets/probe.css", {"text/css"}),
            ):
                with urlopen(
                    docs_url + asset_path, timeout=5, context=tls_context
                ) as response:
                    assert response.status == 200, asset_path
                    assert response.headers.get_content_type() in allowed_types, (
                        asset_path,
                        response.headers.get_content_type(),
                    )
                    assert "immutable" in response.headers["cache-control"], asset_path
            connection = http.client.HTTPSConnection(
                "127.0.0.1", https_port, context=tls_context, timeout=10
            )
            try:
                body = json.dumps(
                    {"current_password": "x", "new_password": "newpass1"}
                ).encode()
                connection.request(
                    "POST",
                    "/api/v1/auth/password",
                    body=body,
                    headers={"Content-Type": "application/json"},
                )
                response = connection.getresponse()
                assert response.status == 401, response.status
                assert json.load(response)["error"]["code"] == "AUTH_REQUIRED"
            finally:
                connection.close()
            contracts = source.parent / "docs/api"
            for path, media_type, marker in (
                ("/docs", "text/html", b"/docs/init.js"),
                ("/docs/init.js", "text/javascript", b"supportedSubmitMethods: []"),
                ("/docs/swagger-ui-bundle.js", "text/javascript", b"SwaggerUIBundle"),
                ("/docs/swagger-ui.css", "text/css", b".swagger-ui"),
                ("/docs/openapi.yaml", "application/yaml", None),
                ("/docs/nutrition.yaml", "application/yaml", None),
                ("/docs/templates.yaml", "application/yaml", None),
                ("/docs/licenses.txt", "text/plain", b"Apache License"),
            ):
                with urlopen(
                    docs_url + path, timeout=5, context=tls_context
                ) as response:
                    assert response.status == 200, path
                    assert response.headers.get_content_type() == media_type, path
                    body = response.read()
                    if marker is None:
                        assert body == (contracts / Path(path).name).read_bytes(), path
                    else:
                        assert marker in body, path
            backup_digest = nutrition_check.check(command, docs_url, tls_context)
            logger.info(
                "Nutrition HTTPS flow and pre-upgrade archive restore passed: sha256=%s",
                backup_digest,
            )
            # 此时数据库已升级至 head（0004_templates），验证模板读写删经 HTTPS 代理直通。
            template_auth = Request(
                f"{docs_url}/api/v1/auth/register",
                method="POST",
                headers={"Content-Type": "application/json"},
                data=json.dumps(
                    {
                        "username": "template_demo",
                        "password": "isolated-check-template",
                    }
                ).encode(),
            )
            with urlopen(template_auth, timeout=10, context=tls_context) as response:
                template_headers = {
                    "Authorization": "Bearer " + json.load(response)["access_token"],
                    "Content-Type": "application/json",
                }
            template_id = str(uuid4())
            template_url = f"{docs_url}/api/v1/templates/{template_id}"
            template_payload = json.dumps(
                {
                    "name": "推日",
                    "updated_at": "2026-12-12T12:00:00Z",
                    "targets": [
                        {
                            "exercise_id": "bench_press",
                            "sets": 4,
                            "reps": 8,
                            "weight_grams": 60000,
                        }
                    ],
                }
            ).encode()
            with urlopen(
                Request(
                    template_url,
                    method="PUT",
                    headers=template_headers,
                    data=template_payload,
                ),
                timeout=10,
                context=tls_context,
            ) as response:
                assert response.status == 201, response.status
                assert json.load(response)["template_id"] == template_id
            with urlopen(
                Request(f"{docs_url}/api/v1/templates", headers=template_headers),
                timeout=10,
                context=tls_context,
            ) as response:
                items = json.load(response)["items"]
                assert [item["template_id"] for item in items] == [template_id]
            with urlopen(
                Request(template_url, headers=template_headers),
                timeout=10,
                context=tls_context,
            ) as response:
                assert json.load(response)["name"] == "推日"
            with urlopen(
                Request(
                    f"{template_url}?deleted_at=2026-12-12T12:01:00Z",
                    method="DELETE",
                    headers=template_headers,
                ),
                timeout=10,
                context=tls_context,
            ) as response:
                assert response.status == 204, response.status
            with urlopen(
                Request(f"{docs_url}/api/v1/templates", headers=template_headers),
                timeout=10,
                context=tls_context,
            ) as response:
                assert json.load(response)["items"] == []
            for size, expected in ((2 * 1024 * 1024, 401), (4 * 1024 * 1024 + 1, 413)):
                # 在发送正文前，超限由 nginx 拒绝；允许大小的请求可到达业务鉴权。
                connection = http.client.HTTPSConnection(
                    "127.0.0.1", https_port, context=tls_context, timeout=10
                )
                try:
                    connection.putrequest("POST", "/api/v1/nutrition/analyses")
                    connection.putheader("Content-Type", "image/jpeg")
                    connection.putheader("Content-Length", str(size))
                    connection.endheaders()
                    response = connection.getresponse()
                    assert response.status == expected, (size, response.status)
                    if expected == 413:
                        assert json.load(response)["error"]["code"] == "IMAGE_TOO_LARGE"
                finally:
                    connection.close()
            # 突发注册超过 nginx 限流阈值时直接返回 429，且不影响 /health。
            rate_limited = False
            for _ in range(15):
                try:
                    with urlopen(
                        Request(
                            f"{docs_url}/api/v1/auth/register",
                            method="POST",
                            headers={"Content-Type": "application/json"},
                            data=b"{}",
                        ),
                        timeout=5,
                        context=tls_context,
                    ):
                        raise AssertionError("empty register payload should not pass")
                except HTTPError as error:
                    status = error.code
                    headers = error.headers
                    body = json.loads(error.read().decode())
                    error.close()
                    if status == 429:
                        assert headers["cache-control"] == "no-store"
                        assert int(headers["retry-after"]) >= 1
                        assert body["error"]["code"] == "RATE_LIMITED"
                        rate_limited = True
                        break
                    assert status == 422, status
            assert rate_limited, "auth register rate limit was not enforced by nginx"
            expect_route(f"{docs_url}/health", 200, tls_context)
            identity = {
                "run_id": 81,
                "attempt": 2,
                "commit": "1" * 40,
                "digest": "sha256:" + "2" * 64,
            }
            candidate = manager.state / "status/deploy-81-2.json"
            candidate.write_text(json.dumps(dict(identity, state="candidate")))
            candidate.chmod(0o644)
            path = status_path(81, 2)
            expect_route(f"http://127.0.0.1:{http_port}{path}", 404)
            assert (
                status_of("127.0.0.1", https_port, identity, cafile=root / "ca.pem")
                == "candidate"
            )
            assert (
                status_of(
                    "127.0.0.1",
                    https_port,
                    dict(identity, attempt=1),
                    cafile=root / "ca.pem",
                )
                is None
            )

            # 真实替换证书并验证 nginx 发出的指纹改变，覆盖 reload 链路。
            # 模拟 Certbot 切换到新文件。原地覆盖可能让 nginx 沿用旧证书缓存。
            next_certificate = manager.lineage / "fullchain.next.pem"
            shutil.copyfile(root / "replacement.pem", next_certificate)
            next_certificate.replace(manager.lineage / "fullchain.pem")
            manager.pending.touch()
            renewed = manager.validate_candidate()
            assert renewed != original
            manager.activate()
            expect_fingerprint(verify, renewed)
            (manager.lineage / "fullchain.pem").write_text("invalid certificate")
            expect_rejected(manager.activate)
            expect_fingerprint(verify, renewed)
            shutil.copyfile(root / "replacement.pem", manager.lineage / "fullchain.pem")

            # 原子替换配置，预检应阻止重建；恢复配置后显式重建以完成回退。
            nginx = root / "nginx.tls.conf"
            saved = nginx.read_text()
            candidate = root / "candidate.conf"
            candidate.write_text(saved + "\ninvalid_repflow_directive;\n")
            candidate.replace(nginx)
            expect_rejected(lambda: manager.activate(recreate=True))
            expect_fingerprint(verify, renewed)
            candidate.write_text(saved)
            candidate.replace(nginx)
            manager.activate(recreate=True)
            expect_fingerprint(verify, renewed)
            command("restart", "nginx")
            manager.activate()
            expect_fingerprint(verify, renewed)
            manager.status(False)
            expect_rejected(verify)
            manager.activate()
            assert json.loads((manager.state / "status/status.json").read_text())["ok"]
            logger.info(
                "HTTPS checks passed: HTTP-01, TLS trust, certificate reload, failure detection, nginx restart and configuration rollback"
            )
        finally:
            # 仅删除本脚本新建的独立测试项目和测试库卷。
            command("down", "--volumes", "--remove-orphans")


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    check()
