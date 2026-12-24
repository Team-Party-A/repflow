import asyncio
import hashlib
import ipaddress
import math
import secrets
from collections import deque
from datetime import UTC, datetime, timedelta
from time import monotonic
from typing import Annotated, Literal
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, FastAPI, Request, Response
from pwdlib import PasswordHash
from pydantic import BaseModel, ConfigDict, Field, SecretStr
from sqlalchemy import select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession
from starlette.concurrency import run_in_threadpool

from app.errors import APIError
from app.models import LoginSession, User

router = APIRouter(prefix="/api/v1/auth")
passwords = PasswordHash.recommended()
AUTH_RATE_WINDOW_SECONDS = 60.0
LOGIN_IP_LIMIT = 20
LOGIN_ACCOUNT_LIMIT = 10
REGISTER_IP_LIMIT = 10
MAX_RATE_BUCKETS = 4096


class SlidingWindowLimiter:
    def __init__(
        self,
        *,
        window_seconds: float = AUTH_RATE_WINDOW_SECONDS,
        max_keys: int = MAX_RATE_BUCKETS,
        clock=monotonic,
    ) -> None:
        self.window_seconds = window_seconds
        self.max_keys = max_keys
        self.clock = clock
        self._buckets: dict[str, deque[float]] = {}

    def _prune(self, bucket: deque[float], cutoff: float) -> None:
        while bucket and bucket[0] <= cutoff:
            bucket.popleft()

    def _evict_if_full(self, cutoff: float) -> None:
        if len(self._buckets) < self.max_keys:
            return
        expired = [key for key, bucket in self._buckets.items() if bucket[-1] <= cutoff]
        for key in expired:
            del self._buckets[key]
        while len(self._buckets) >= self.max_keys:
            self._buckets.pop(next(iter(self._buckets)))

    def check(self, rules: tuple[tuple[str, int], ...]) -> int | None:
        now = self.clock()
        cutoff = now - self.window_seconds
        retry_after = 0
        for key, limit in rules:
            bucket = self._buckets.get(key)
            if bucket is None:
                continue
            self._prune(bucket, cutoff)
            if not bucket:
                del self._buckets[key]
                continue
            if len(bucket) >= limit:
                wait = math.ceil(bucket[0] + self.window_seconds - now)
                retry_after = max(retry_after, max(1, wait))
        if retry_after > 0:
            return retry_after
        for key, _ in rules:
            bucket = self._buckets.pop(key, None)
            if bucket is None:
                self._evict_if_full(cutoff)
                bucket = deque()
            bucket.append(now)
            self._buckets[key] = bucket
        return None


def client_ip(request: Request) -> str:
    # 生产环境由 nginx 覆写 X-Real-IP 为真实对端地址；非法值或直连时回退到 client.host。
    forwarded = request.headers.get("X-Real-IP", "").strip()
    if forwarded:
        try:
            return str(ipaddress.ip_address(forwarded))
        except ValueError:
            pass
    return request.client.host if request.client else "unknown"


def enforce_auth_rate_limit(
    request: Request, rules: tuple[tuple[str, int], ...]
) -> None:
    retry_after = request.app.state.auth_rate_limiter.check(rules)
    if retry_after is not None:
        raise APIError(
            429,
            "RATE_LIMITED",
            "请求过于频繁，请稍后重试",
            retry_after=retry_after,
        )


def now_utc() -> datetime:
    return datetime.now(UTC)


def token_digest(token: str) -> bytes:
    return hashlib.sha256(token.encode("utf-8")).digest()


async def initialize_auth(application: FastAPI) -> None:
    # 骨架资源有限，先串行执行密码计算；生产参数仍须在目标服务器实测。
    application.state.password_gate = asyncio.Semaphore(1)
    application.state.auth_rate_limiter = SlidingWindowLimiter()
    application.state.login_ip_limit = LOGIN_IP_LIMIT
    application.state.login_account_limit = LOGIN_ACCOUNT_LIMIT
    application.state.register_ip_limit = REGISTER_IP_LIMIT
    application.state.dummy_password_hash = await run_in_threadpool(
        passwords.hash, secrets.token_urlsafe(32)
    )


async def password_work(request: Request, function, *arguments):
    async with request.app.state.password_gate:
        task = asyncio.create_task(run_in_threadpool(function, *arguments))
        try:
            return await asyncio.shield(task)
        except asyncio.CancelledError:
            # 线程无法随请求取消；等实际计算结束再释放并发额度。
            await task
            raise


async def database_session(request: Request):
    async with request.app.state.database_sessions() as session:
        yield session


DatabaseSession = Annotated[AsyncSession, Depends(database_session)]


def bearer_digest(request: Request) -> bytes:
    scheme, separator, token = request.headers.get("Authorization", "").partition(" ")
    if scheme.lower() != "bearer" or not separator or not token:
        raise APIError(401, "AUTH_REQUIRED", "请重新登录")
    return token_digest(token)


async def authenticated_user_id(request: Request, session: AsyncSession) -> UUID:
    digest = bearer_digest(request)
    user_id = await session.scalar(
        select(LoginSession.user_id).where(
            LoginSession.token_hash == digest,
            LoginSession.revoked_at.is_(None),
            LoginSession.expires_at > now_utc(),
        )
    )
    if user_id is None:
        raise APIError(401, "AUTH_REQUIRED", "请重新登录")
    return user_id


class Credentials(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, hide_input_in_errors=True)
    username: str = Field(min_length=3, max_length=32, pattern=r"^[A-Za-z0-9_]+$")
    password: SecretStr = Field(min_length=8, max_length=128)


class ChangePasswordRequest(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, hide_input_in_errors=True)
    current_password: SecretStr = Field(min_length=1, max_length=128)
    new_password: SecretStr = Field(min_length=8, max_length=128)


class AuthResult(BaseModel):
    user_id: UUID
    username: str
    access_token: str
    token_type: Literal["Bearer"] = "Bearer"
    expires_at: datetime


def issue_session(session: AsyncSession, user: User) -> AuthResult:
    token = secrets.token_urlsafe(32)
    issued_at = now_utc()
    expires_at = issued_at + timedelta(days=365)
    session.add(
        LoginSession(
            token_hash=token_digest(token),
            user_id=user.user_id,
            issued_at=issued_at,
            expires_at=expires_at,
        )
    )
    return AuthResult(
        user_id=user.user_id,
        username=user.username,
        access_token=token,
        expires_at=expires_at,
    )


@router.post("/register", status_code=201, response_model=AuthResult)
async def register(
    credentials: Credentials, request: Request, session: DatabaseSession
):
    enforce_auth_rate_limit(
        request,
        ((f"register:ip:{client_ip(request)}", request.app.state.register_ip_limit),),
    )
    encoded = await password_work(
        request, passwords.hash, credentials.password.get_secret_value()
    )
    user = User(
        user_id=uuid4(),
        username=credentials.username.lower(),
        password_hash=encoded,
        created_at=now_utc(),
    )
    try:
        async with session.begin():
            session.add(user)
            await session.flush()
            result = issue_session(session, user)
    except IntegrityError as error:
        diagnostic = getattr(error.orig, "diag", None)
        if getattr(diagnostic, "constraint_name", None) == "users_username_key":
            raise APIError(409, "USERNAME_TAKEN", "用户名已被使用") from None
        raise
    return result


@router.post("/login", response_model=AuthResult)
async def login(credentials: Credentials, request: Request, session: DatabaseSession):
    username = credentials.username.lower()
    enforce_auth_rate_limit(
        request,
        (
            (f"login:ip:{client_ip(request)}", request.app.state.login_ip_limit),
            (f"login:account:{username}", request.app.state.login_account_limit),
        ),
    )
    async with session.begin():
        row = (
            await session.execute(
                select(User.user_id, User.password_hash).where(
                    User.username == username
                )
            )
        ).one_or_none()
    user_id, stored_hash = row if row is not None else (None, None)
    # 未知账号也执行哈希校验，避免直接跳过昂贵运算；校验期间不占用数据库连接。
    encoded = stored_hash or request.app.state.dummy_password_hash
    valid, replacement = await password_work(
        request,
        passwords.verify_and_update,
        credentials.password.get_secret_value(),
        encoded,
    )
    if not valid or user_id is None:
        raise APIError(401, "INVALID_CREDENTIALS", "用户名或密码错误")
    async with session.begin():
        # 哈希计算期间账号可能被改密或删除，写入会话前加行锁复核。
        user = await session.scalar(
            select(User).where(User.user_id == user_id).with_for_update()
        )
        if user is None or user.password_hash != stored_hash:
            raise APIError(401, "INVALID_CREDENTIALS", "用户名或密码错误")
        if replacement is not None:
            user.password_hash = replacement
        result = issue_session(session, user)
    return result


@router.post("/logout", status_code=204)
async def logout(request: Request, session: DatabaseSession):
    digest = bearer_digest(request)
    timestamp = now_utc()
    async with session.begin():
        revoked = await session.scalar(
            update(LoginSession)
            .where(
                LoginSession.token_hash == digest,
                LoginSession.revoked_at.is_(None),
                LoginSession.expires_at > timestamp,
            )
            .values(revoked_at=timestamp)
            .returning(LoginSession.token_hash)
        )
        if revoked is None:
            raise APIError(401, "AUTH_REQUIRED", "请重新登录")
    return Response(status_code=204)


@router.post("/password", status_code=204)
async def change_password(
    payload: ChangePasswordRequest, request: Request, session: DatabaseSession
):
    digest = bearer_digest(request)
    async with session.begin():
        row = (
            await session.execute(
                select(User.user_id, User.password_hash)
                .join(LoginSession, LoginSession.user_id == User.user_id)
                .where(
                    LoginSession.token_hash == digest,
                    LoginSession.revoked_at.is_(None),
                    LoginSession.expires_at > now_utc(),
                )
            )
        ).one_or_none()
    if row is None:
        raise APIError(401, "AUTH_REQUIRED", "请重新登录")
    user_id, stored_hash = row
    valid = await password_work(
        request,
        passwords.verify,
        payload.current_password.get_secret_value(),
        stored_hash,
    )
    if not valid:
        raise APIError(401, "INVALID_CREDENTIALS", "旧密码错误")
    encoded = await password_work(
        request, passwords.hash, payload.new_password.get_secret_value()
    )
    timestamp = now_utc()
    async with session.begin():
        # 哈希计算期间会话可能被并发注销或其他设备改密撤销，写入前加行锁复核。
        active = await session.scalar(
            select(LoginSession.token_hash)
            .where(
                LoginSession.token_hash == digest,
                LoginSession.user_id == user_id,
                LoginSession.revoked_at.is_(None),
                LoginSession.expires_at > timestamp,
            )
            .with_for_update()
        )
        if active is None:
            raise APIError(401, "AUTH_REQUIRED", "请重新登录")
        await session.execute(
            update(User).where(User.user_id == user_id).values(password_hash=encoded)
        )
        await session.execute(
            update(LoginSession)
            .where(
                LoginSession.user_id == user_id,
                LoginSession.token_hash != digest,
                LoginSession.revoked_at.is_(None),
            )
            .values(revoked_at=timestamp)
        )
    return Response(status_code=204)
