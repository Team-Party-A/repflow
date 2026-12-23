import asyncio
import threading
from types import SimpleNamespace

import pytest
from fastapi import FastAPI
from httpx import ASGITransport, AsyncClient

from app.auth import SlidingWindowLimiter, client_ip, password_work
from app.errors import install_error_handlers


@pytest.mark.asyncio
async def test_internal_error_is_handled_without_rethrowing_private_details(caplog):
    application = FastAPI()
    install_error_handlers(application)

    @application.get("/failure")
    async def failure():
        raise RuntimeError("a-private-password-or-connection-string")

    async with AsyncClient(
        transport=ASGITransport(app=application), base_url="https://test"
    ) as client:
        response = await client.get("/failure")
    assert response.status_code == 500
    assert response.headers["cache-control"] == "no-store"
    assert response.json()["error"]["code"] == "INTERNAL_ERROR"
    assert "a-private-password-or-connection-string" not in response.text + caplog.text


@pytest.mark.asyncio
async def test_cancelled_password_work_holds_capacity_until_thread_finishes():
    request = SimpleNamespace(
        app=SimpleNamespace(state=SimpleNamespace(password_gate=asyncio.Semaphore(1)))
    )
    first_started, release_first, second_started = (
        threading.Event(),
        threading.Event(),
        threading.Event(),
    )

    def first_work():
        first_started.set()
        assert release_first.wait(3)

    first = asyncio.create_task(password_work(request, first_work))
    while not first_started.is_set():
        await asyncio.sleep(0.001)
    first.cancel()
    second = asyncio.create_task(password_work(request, second_started.set))
    try:
        await asyncio.sleep(0.02)
        assert not second_started.is_set()
    finally:
        release_first.set()
    with pytest.raises(asyncio.CancelledError):
        await first
    await second
    assert second_started.is_set()


def test_sliding_window_limiter_enforces_rules_recovery_and_capacity():
    now = [100.0]
    limiter = SlidingWindowLimiter(
        window_seconds=60.0, max_keys=2, clock=lambda: now[0]
    )

    assert limiter.check((("ip:1", 2), ("account:alice", 1))) is None
    # account 达到上限时不得消耗 ip 配额。
    assert limiter.check((("ip:1", 2), ("account:alice", 1))) == 60
    assert limiter.check((("ip:1", 2), ("account:bob", 1))) is None
    assert len(limiter._buckets) == 2

    # 窗口滑动后旧记录失效，部分过期与全部过期都能正确清理。
    now[0] += 10.0
    assert limiter.check((("ip:1", 2), ("account:bob", 1))) == 50
    now[0] += 50.0
    assert limiter.check((("ip:1", 2), ("account:alice", 1))) is None
    assert limiter.check((("ip:1", 2), ("account:bob", 2))) is None
    now[0] += 10.0
    assert limiter.check((("ip:1", 2), ("account:carol", 1))) == 50
    now[0] += 50.0
    assert limiter.check((("ip:1", 2), ("account:carol", 1))) is None

    # 超出桶容量上限时先清理过期桶，再淘汰最旧键。
    limiter.check((("fresh:1", 5),))
    assert len(limiter._buckets) <= 2
    now[0] += 61.0
    assert limiter.check((("fresh:2", 5),)) is None
    assert len(limiter._buckets) <= 2


def test_client_ip_prefers_valid_x_real_ip_and_falls_back():
    valid = SimpleNamespace(
        headers={"X-Real-IP": " 2001:db8::0001 "},
        client=SimpleNamespace(host="10.0.0.1"),
    )
    invalid = SimpleNamespace(
        headers={"X-Real-IP": "not-an-ip"}, client=SimpleNamespace(host="10.0.0.2")
    )
    missing = SimpleNamespace(headers={}, client=None)

    assert client_ip(valid) == "2001:db8::1"
    assert client_ip(invalid) == "10.0.0.2"
    assert client_ip(missing) == "unknown"
