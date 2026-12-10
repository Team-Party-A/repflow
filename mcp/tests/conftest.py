"""用 httpx.MockTransport 模拟后端；不连网。"""

import json
from zoneinfo import ZoneInfo

import httpx
import pytest

from repflow_mcp import server
from repflow_mcp.client import Config, RepFlowClient

USERNAME = "tester"
PASSWORD = "secret-pass-123"


def make_set(exercise_id, reps, grams, source="automatic", set_id="s"):
    return {
        "set_id": set_id,
        "exercise_id": exercise_id,
        "final_rep_count": reps,
        "estimated_rep_count": reps if source == "automatic" else None,
        "record_source": source,
        "weight_grams": grams,
    }


def make_workout(workout_id, started_at, sets, ended_at=None):
    return {
        "workout_id": workout_id,
        "revision": 1,
        "record_kind": "actual",
        "started_at": started_at,
        "ended_at": ended_at,
        "time_zone": "Asia/Shanghai",
        "sets": sets,
    }


def error_body(code, message, fields=()):
    return {"error": {"code": code, "message": message, "fields": list(fields)}}


class FakeBackend:
    def __init__(self):
        self.requests: list[httpx.Request] = []
        self.logins = 0
        self.reject_all = False  # 即使 token 正确也返回 401
        self.valid_token = None
        self.workouts: list[dict] = []
        self.page_size = 100  # 调小可以强制多页
        self.meals: dict[str, dict] = {}
        self.templates: dict[str, dict] = {}
        self.deleted_at: dict[str, str] = {}
        self.template_put_error: tuple[int, dict] | None = None
        self.forced: dict[tuple[str, str], tuple[int, dict]] = {}

    def revoke_token(self):
        self.valid_token = None

    def calls(self, method=None, path_prefix=""):
        return [
            r
            for r in self.requests
            if (method is None or r.method == method)
            and r.url.path.removeprefix("/api/v1").startswith(path_prefix)
        ]

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        path = request.url.path.removeprefix("/api/v1")
        if path == "/auth/login":
            return self._login(request)
        if (
            self.reject_all
            or request.headers.get("authorization") != f"Bearer {self.valid_token}"
        ):
            return httpx.Response(401, json=error_body("AUTH_REQUIRED", "请重新登录"))
        forced = self.forced.get((request.method, path))
        if forced:
            return httpx.Response(forced[0], json=forced[1])
        if path == "/workouts":
            return self._workouts(request)
        if path == "/nutrition/meals":
            return self._meals(request)
        if path == "/templates" and request.method == "GET":
            items = sorted(
                self.templates.values(), key=lambda t: (t["name"], t["template_id"])
            )
            return httpx.Response(200, json={"items": items})
        if path.startswith("/templates/"):
            return self._template(request, path.removeprefix("/templates/"))
        return httpx.Response(404, json=error_body("NOT_FOUND", "没有这个接口"))

    def _login(self, request):
        body = json.loads(request.content)
        if body != {"username": USERNAME, "password": PASSWORD}:
            return httpx.Response(
                401, json=error_body("INVALID_CREDENTIALS", "用户名或密码错误")
            )
        self.logins += 1
        self.valid_token = f"token-{self.logins}"
        return httpx.Response(
            200,
            json={
                "user_id": "u",
                "username": USERNAME,
                "access_token": self.valid_token,
                "token_type": "Bearer",
                "expires_at": "2027-12-10T00:00:00Z",
            },
        )

    def _workouts(self, request):
        q = request.url.params
        items = sorted(
            self.workouts,
            key=lambda w: (w["started_at"], w["workout_id"]),
            reverse=True,
        )
        if "started_from" in q:
            items = [w for w in items if w["started_at"] >= q["started_from"]]
        if "started_before" in q:
            items = [w for w in items if w["started_at"] < q["started_before"]]
        offset = int(q.get("cursor", 0))
        size = min(int(q.get("limit", 50)), self.page_size)
        page = items[offset : offset + size]
        more = offset + size < len(items)
        return httpx.Response(
            200,
            json={"items": page, "next_cursor": str(offset + size) if more else None},
        )

    def _meals(self, request):
        q = request.url.params
        assert q["timezone"], "timezone 必传"
        empty = {"carbs_g": 0, "protein_g": 0, "fat_g": 0, "energy_kcal": 0}
        body = self.meals.get(q["date"]) or {"meals": [], "totals": empty}
        return httpx.Response(
            200, json={"date": q["date"], "timezone": q["timezone"], **body}
        )

    def _template(self, request, template_id):
        stored = self.templates.get(template_id)
        if request.method == "GET":
            if stored is None:
                return httpx.Response(404, json=error_body("NOT_FOUND", "模板不存在"))
            return httpx.Response(200, json=stored)
        assert request.method == "PUT"
        if self.template_put_error:
            return httpx.Response(
                self.template_put_error[0], json=self.template_put_error[1]
            )
        body = json.loads(request.content)
        deleted = self.deleted_at.get(template_id)
        if deleted and body["updated_at"] <= deleted:
            return httpx.Response(
                409, json=error_body("TEMPLATE_DELETED", "模板已删除")
            )
        if stored is None:
            self.templates[template_id] = {"template_id": template_id, **body}
            return httpx.Response(201, json=self.templates[template_id])
        if body["updated_at"] > stored["updated_at"]:
            self.templates[template_id] = {"template_id": template_id, **body}
        return httpx.Response(200, json=self.templates[template_id])


@pytest.fixture
def backend():
    return FakeBackend()


@pytest.fixture
def config():
    return Config("https://repflow.test", USERNAME, PASSWORD, ZoneInfo("Asia/Shanghai"))


@pytest.fixture
def client(backend, config):
    return RepFlowClient(config, transport=httpx.MockTransport(backend))


@pytest.fixture(autouse=True)
def install_client(client):
    server._client = client
    yield
    server._client = None
