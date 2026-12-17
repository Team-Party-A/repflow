"""RepFlow 后端的 HTTP 客户端：环境变量配置、懒登录、401 后重登一次。"""

import logging
import os
from collections.abc import Iterator, Mapping
from dataclasses import dataclass
from typing import Any
from urllib.parse import urlsplit
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import httpx

logger = logging.getLogger(__name__)

DEFAULT_TIME_ZONE = "Asia/Shanghai"
LOOPBACK_HOSTS = {"localhost", "127.0.0.1", "::1"}


class ToolFailure(Exception):
    """可直接展示给 Agent 的中文错误；消息里不得出现密码或 token。"""


class ConfigError(ToolFailure):
    pass


class ApiError(ToolFailure):
    """后端拒绝请求或无法连接。status 为 None 表示没有拿到 HTTP 响应。"""

    def __init__(
        self, status: int | None, code: str, message: str, fields: list | None = None
    ):
        self.status = status
        self.code = code
        self.message = message
        self.fields = fields or []
        super().__init__(self.describe())

    def describe(self) -> str:
        status = f"HTTP {self.status}，" if self.status else ""
        text = f"后端返回错误（{status}error.code={self.code}）：{self.message}"
        if self.fields:
            text += f"；fields={self.fields}"
        return text


@dataclass(frozen=True)
class Config:
    base_url: str
    username: str
    password: str
    time_zone: ZoneInfo

    @classmethod
    def from_env(cls, env: Mapping[str, str] | None = None) -> "Config":
        env = os.environ if env is None else env
        names = ("REPFLOW_API_BASE_URL", "REPFLOW_USERNAME", "REPFLOW_PASSWORD")
        missing = [name for name in names if not env.get(name)]
        if missing:
            raise ConfigError(
                f"缺少环境变量：{', '.join(missing)}。请在 MCP server 的配置里设置 "
                "REPFLOW_API_BASE_URL（如 https://example.com，不含 /api/v1）、"
                "REPFLOW_USERNAME、REPFLOW_PASSWORD。"
            )
        base_url = env["REPFLOW_API_BASE_URL"].rstrip("/")
        parts = urlsplit(base_url)
        # 密码会随登录请求发出，明文 http 只允许本机调试
        if parts.scheme != "https" and not (
            parts.scheme == "http" and parts.hostname in LOOPBACK_HOSTS
        ):
            raise ConfigError(
                "REPFLOW_API_BASE_URL 必须是 https 地址（不含 /api/v1）。"
            )
        if parts.path or parts.query:
            raise ConfigError(
                "REPFLOW_API_BASE_URL 只写协议和主机，不要带 /api/v1 等路径。"
            )
        zone_name = env.get("REPFLOW_TIME_ZONE") or DEFAULT_TIME_ZONE
        try:
            time_zone = ZoneInfo(zone_name)
        except (ZoneInfoNotFoundError, ValueError) as exc:
            raise ConfigError(
                f"REPFLOW_TIME_ZONE 不是有效的 IANA 时区：{zone_name}"
            ) from exc
        return cls(
            base_url, env["REPFLOW_USERNAME"], env["REPFLOW_PASSWORD"], time_zone
        )


class RepFlowClient:
    def __init__(self, config: Config, transport: httpx.BaseTransport | None = None):
        self.config = config
        self._token: str | None = None
        self._http = httpx.Client(
            base_url=f"{config.base_url}/api/v1", transport=transport, timeout=30.0
        )

    def request(
        self,
        method: str,
        path: str,
        *,
        params: dict[str, Any] | None = None,
        json: Any = None,
    ) -> tuple[int, Any]:
        """返回 (状态码, JSON 或 None)。2xx 以外抛 ApiError。"""
        if self._token is None:
            self._login()
        response = self._send(method, path, params, json)
        if response.status_code == 401:
            logger.info("收到 401，重新登录后重试一次：%s %s", method, path)
            self._login()
            response = self._send(method, path, params, json)
        return self._unwrap(response)

    def iter_workouts(
        self, started_from: str | None = None, started_before: str | None = None
    ) -> Iterator[dict]:
        """按后端顺序（开始时间降序）逐条产出训练，翻页直到 next_cursor 为 null。"""
        cursor: str | None = None
        while True:
            params: dict[str, Any] = {"limit": 100}
            if started_from:
                params["started_from"] = started_from
            if started_before:
                params["started_before"] = started_before
            if cursor:
                params["cursor"] = cursor
            _, page = self.request("GET", "/workouts", params=params)
            yield from page["items"]
            cursor = page["next_cursor"]
            if cursor is None:
                return

    def _login(self) -> None:
        # token 只放内存；登录失败时不重试，直接报错
        response = self._send(
            "POST",
            "/auth/login",
            None,
            {"username": self.config.username, "password": self.config.password},
            auth=False,
        )
        _, body = self._unwrap(response)
        token = body.get("access_token") if isinstance(body, dict) else None
        if not token:
            raise ApiError(
                response.status_code, "BAD_RESPONSE", "登录响应里没有 access_token"
            )
        self._token = token
        logger.info("登录成功")

    def _send(
        self, method: str, path: str, params: dict | None, json: Any, auth: bool = True
    ) -> httpx.Response:
        headers = {"Authorization": f"Bearer {self._token}"} if auth else {}
        try:
            return self._http.request(
                method, path, params=params, json=json, headers=headers
            )
        except httpx.HTTPError as exc:
            raise ApiError(
                None, "NETWORK_ERROR", f"无法连接后端（{type(exc).__name__}）"
            ) from exc

    @staticmethod
    def _unwrap(response: httpx.Response) -> tuple[int, Any]:
        status = response.status_code
        if status < 400:
            return status, (response.json() if response.content else None)
        try:
            error = response.json()["error"]
            code, message = str(error["code"]), str(error["message"])
            fields = error.get("fields") or []
        except ValueError, KeyError, TypeError, AttributeError:
            # 不是契约错误体（如网关的 502 页面）；不回显正文，避免带出无关内容
            raise ApiError(
                status, "HTTP_ERROR", "后端返回了非契约格式的错误响应"
            ) from None
        raise ApiError(status, code, message, fields)
