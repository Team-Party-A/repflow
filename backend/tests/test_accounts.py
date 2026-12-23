import asyncio
import threading
from datetime import UTC, datetime, timedelta
from time import monotonic
from uuid import UUID, uuid4

import pytest
from alembic import command
from alembic.autogenerate import compare_metadata
from alembic.migration import MigrationContext
from httpx import ASGITransport, AsyncClient
from sqlalchemy import delete, event, inspect, select, text
from sqlalchemy.exc import DataError, IntegrityError, OperationalError
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app import auth
from app.main import HEALTH_TIMEOUT_SECONDS, create_app
from app.models import Base, LoginSession, User

PASSWORD = " account test passphrase "


async def register(client, username="Account_One", password=PASSWORD):
    return await client.post(
        "/api/v1/auth/register", json={"username": username, "password": password}
    )


def bearer(token):
    return {"Authorization": "Bearer " + token}


@pytest.mark.asyncio
async def test_registration_persists_only_hashes_and_matches_contract(account_client):
    application, client = account_client
    response = await register(client)
    assert response.status_code == 201
    assert response.headers["cache-control"] == "no-store"
    result = response.json()
    assert set(result) == {
        "user_id",
        "username",
        "access_token",
        "token_type",
        "expires_at",
    }
    assert UUID(result["user_id"]).version == 4
    assert result["username"] == "account_one" and result["token_type"] == "Bearer"
    assert PASSWORD not in response.text
    async with application.state.database_sessions() as session:
        user = await session.get(User, UUID(result["user_id"]))
        stored = await session.get(
            LoginSession, auth.token_digest(result["access_token"])
        )
        assert user.password_hash.startswith("$argon2id$")
        assert auth.passwords.verify(PASSWORD, user.password_hash)
        assert not auth.passwords.verify(PASSWORD.strip(), user.password_hash)
        assert stored.user_id == user.user_id
        assert stored.expires_at - stored.issued_at == timedelta(days=365)
        assert stored.revoked_at is None
        assert len(stored.token_hash) == 32
        assert datetime.fromisoformat(result["expires_at"]) == stored.expires_at
        assert result["access_token"] not in repr(stored.token_hash)


@pytest.mark.asyncio
async def test_case_insensitive_and_concurrent_registration_is_unique(account_client):
    application, client = account_client
    responses = await asyncio.gather(
        register(client, "Concurrent"), register(client, "CONCURRENT")
    )
    assert sorted(response.status_code for response in responses) == [201, 409]
    conflict = next(response for response in responses if response.status_code == 409)
    assert conflict.json()["error"]["code"] == "USERNAME_TAKEN"
    async with application.state.database_sessions() as session:
        assert len((await session.scalars(select(User))).all()) == 1
        assert len((await session.scalars(select(LoginSession))).all()) == 1


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "changes",
    [
        {"username": "ab"},
        {"username": "a" * 33},
        {"username": " spaced"},
        {"username": "测试账号"},
        {"username": "new\n"},
        {"username": "abc' OR 1=1"},
        {"password": "x" * 7},
        {"password": "x" * 129},
        {"username": 123},
        {"password": 123},
        {"password": None},
        {"private-key-name": "must-not-echo"},
    ],
)
async def test_invalid_credentials_do_not_echo_input(account_client, caplog, changes):
    _, client = account_client
    payload = {"username": "valid_name", "password": PASSWORD} | changes
    response = await client.post("/api/v1/auth/register", json=payload)
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "VALIDATION_ERROR"
    assert response.headers["cache-control"] == "no-store"
    assert PASSWORD not in response.text + caplog.text
    for value in changes.values():
        if isinstance(value, str) and len(value) > 6:
            assert value not in response.text + caplog.text
    assert "private-key-name" not in response.text


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "username,password",
    [("a_0", "密码🙂a密码🙂a"), ("a_1", "密码🙂" * 5), ("a" * 32, "x" * 128)],
)
async def test_valid_input_boundaries(account_client, username, password):
    _, client = account_client
    assert (await register(client, username, password)).status_code == 201
    response = await client.post(
        "/api/v1/auth/login", json={"username": username.upper(), "password": password}
    )
    assert response.status_code == 200


@pytest.mark.asyncio
async def test_malformed_json_is_400_without_echo(account_client, caplog):
    _, client = account_client
    response = await client.post(
        "/api/v1/auth/login",
        content='{"password":"sensitive-malformed',
        headers={"Content-Type": "application/json"},
    )
    assert response.status_code == 400
    assert response.json()["error"]["code"] == "INVALID_REQUEST"
    assert "sensitive-malformed" not in response.text + caplog.text


@pytest.mark.asyncio
async def test_login_preserves_identity_and_creates_independent_sessions(
    account_client,
):
    application, client = account_client
    original = (await register(client)).json()
    response = await client.post(
        "/api/v1/auth/login", json={"username": "ACCOUNT_ONE", "password": PASSWORD}
    )
    assert response.status_code == 200
    current = response.json()
    assert original["user_id"] == current["user_id"]
    assert original["access_token"] != current["access_token"]
    async with application.state.database_sessions() as session:
        assert len((await session.scalars(select(LoginSession))).all()) == 2
    response = await client.post(
        "/api/v1/auth/logout", headers=bearer(current["access_token"])
    )
    assert response.status_code == 204 and response.content == b""
    assert response.headers["cache-control"] == "no-store"
    assert (
        await client.post(
            "/api/v1/auth/logout", headers=bearer(current["access_token"])
        )
    ).status_code == 401
    assert (
        await client.post(
            "/api/v1/auth/logout", headers=bearer(original["access_token"])
        )
    ).status_code == 204


@pytest.mark.asyncio
async def test_unknown_account_and_wrong_password_have_identical_failures(
    account_client, monkeypatch
):
    _, client = account_client
    await register(client)
    original = auth.passwords.verify_and_update
    calls = []

    def verify(password, encoded):
        calls.append(encoded)
        return original(password, encoded)

    monkeypatch.setattr(auth.passwords, "verify_and_update", verify)
    failures = []
    for username in ("account_one", "unknown_name"):
        response = await client.post(
            "/api/v1/auth/login",
            json={"username": username, "password": "different passphrase"},
        )
        assert response.status_code == 401
        assert response.headers["www-authenticate"] == "Bearer"
        failures.append(response.json())
    assert failures[0] == failures[1]
    assert len(calls) == 2


@pytest.mark.asyncio
@pytest.mark.parametrize("offset,expected", [(-1, 204), (0, 401), (1, 401)])
async def test_exact_fixed_expiry_without_renewal(
    account_client, monkeypatch, offset, expected
):
    application, client = account_client
    issued_at = datetime(2026, 1, 1, tzinfo=UTC)
    monkeypatch.setattr(auth, "now_utc", lambda: issued_at)
    result = (await register(client)).json()
    expires_at = issued_at + timedelta(days=365)
    assert datetime.fromisoformat(result["expires_at"]) == expires_at
    monkeypatch.setattr(auth, "now_utc", lambda: expires_at + timedelta(seconds=offset))
    response = await client.post(
        "/api/v1/auth/logout", headers=bearer(result["access_token"])
    )
    assert response.status_code == expected
    async with application.state.database_sessions() as session:
        stored = await session.get(
            LoginSession, auth.token_digest(result["access_token"])
        )
        assert stored.expires_at == expires_at


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "authorization",
    [None, "Basic not-a-token", "Bearer", "Bearer ", "Bearer unknown-token"],
)
async def test_missing_or_invalid_token_is_401(account_client, authorization):
    _, client = account_client
    response = await client.post(
        "/api/v1/auth/logout",
        headers={} if authorization is None else {"Authorization": authorization},
    )
    assert response.status_code == 401
    assert response.headers["www-authenticate"] == "Bearer"
    assert response.json()["error"]["code"] == "AUTH_REQUIRED"


@pytest.mark.asyncio
async def test_two_accounts_keep_independent_sessions(account_client):
    application, client = account_client
    first = (await register(client, "first_user")).json()
    second = (await register(client, "second_user")).json()
    assert first["user_id"] != second["user_id"]
    assert (
        await client.post("/api/v1/auth/logout", headers=bearer(first["access_token"]))
    ).status_code == 204
    async with application.state.database_sessions() as session:
        stored = await session.get(
            LoginSession, auth.token_digest(second["access_token"])
        )
        assert stored.revoked_at is None


@pytest.mark.asyncio
async def test_session_failure_rolls_back_registration(
    account_client, monkeypatch, caplog
):
    application, client = account_client
    original = auth.issue_session

    def fail_session(session, user):
        raise RuntimeError("private-database-password-and-token")

    monkeypatch.setattr(auth, "issue_session", fail_session)
    response = await register(client)
    assert response.status_code == 500
    assert response.json()["error"]["code"] == "INTERNAL_ERROR"
    assert "private-database-password-and-token" not in response.text + caplog.text
    async with application.state.database_sessions() as session:
        assert (await session.scalars(select(User))).all() == []
    monkeypatch.setattr(auth, "issue_session", original)
    assert (await register(client)).status_code == 201


@pytest.mark.asyncio
async def test_database_failure_is_503_and_redacted(account_client, caplog):
    application, client = account_client
    engine = application.state.database_sessions.kw["bind"]

    def fail(*_):
        raise OperationalError(
            "private-sql", None, RuntimeError("private-connection-string")
        )

    event.listen(engine.sync_engine, "before_cursor_execute", fail)
    try:
        response = await client.post(
            "/api/v1/auth/login", json={"username": "valid_user", "password": PASSWORD}
        )
    finally:
        event.remove(engine.sync_engine, "before_cursor_execute", fail)
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "SERVICE_UNAVAILABLE"
    assert "private-connection-string" not in response.text + caplog.text
    assert "private-sql" not in response.text + caplog.text


def test_real_migrations_match_models_and_round_trip(account_database):
    _, schema, engine, config = account_database
    with engine.begin() as connection:
        assert set(inspect(connection).get_table_names()) == {
            "users",
            "sessions",
            "workouts",
            "workout_sets",
            "nutrition_foods",
            "nutrition_food_versions",
            "nutrition_submissions",
            "nutrition_meals",
            "nutrition_meal_items",
            "nutrition_analyses",
            "training_templates",
            "alembic_version",
        }
        assert (
            compare_metadata(MigrationContext.configure(connection), Base.metadata)
            == []
        )
        config.attributes["connection"] = connection
        command.upgrade(config, "head")
        command.downgrade(config, "base")
        assert inspect(connection).get_table_names(schema) == ["alembic_version"]
        command.upgrade(config, "head")
        assert set(inspect(connection).get_table_names()) == {
            "users",
            "sessions",
            "workouts",
            "workout_sets",
            "nutrition_foods",
            "nutrition_food_versions",
            "nutrition_submissions",
            "nutrition_meals",
            "nutrition_meal_items",
            "nutrition_analyses",
            "training_templates",
            "alembic_version",
        }


@pytest.mark.parametrize("username", ["Upper", "ab", "bad name", "bad!", "a" * 33])
def test_database_rejects_invalid_username(account_database, username):
    _, _, engine, _ = account_database
    with pytest.raises((IntegrityError, DataError)):
        with engine.begin() as connection:
            connection.execute(
                User.__table__.insert().values(
                    user_id=uuid4(),
                    username=username,
                    password_hash="hash",
                    created_at=datetime.now(UTC),
                )
            )


def test_database_enforces_session_hash_length_and_user_reference(account_database):
    _, _, engine, _ = account_database
    user_id = uuid4()
    with engine.begin() as connection:
        connection.execute(
            User.__table__.insert().values(
                user_id=user_id,
                username="valid_user",
                password_hash="hash",
                created_at=datetime.now(UTC),
            )
        )
    for digest in (b"too-short", b"x" * 32):
        with pytest.raises(IntegrityError):
            with engine.begin() as connection:
                connection.execute(
                    LoginSession.__table__.insert().values(
                        token_hash=digest,
                        user_id=user_id if digest == b"too-short" else uuid4(),
                        issued_at=datetime.now(UTC),
                        expires_at=datetime.now(UTC),
                    )
                )
    with engine.connect() as connection:
        assert connection.scalar(text("SELECT count(*) FROM users")) == 1


@pytest.mark.asyncio
async def test_concurrent_logout_confirms_only_one_revocation(account_client):
    _, client = account_client
    result = (await register(client)).json()
    responses = await asyncio.gather(
        *(
            client.post("/api/v1/auth/logout", headers=bearer(result["access_token"]))
            for _ in range(2)
        )
    )
    assert sorted(response.status_code for response in responses) == [204, 401]


@pytest.mark.asyncio
async def test_password_rehash_is_updated_on_successful_login(account_client):
    from pwdlib import PasswordHash
    from pwdlib.hashers.argon2 import Argon2Hasher

    application, client = account_client
    result = (await register(client)).json()
    old_hash = PasswordHash((Argon2Hasher(time_cost=1),)).hash(PASSWORD)
    async with application.state.database_sessions() as session, session.begin():
        user = await session.get(User, UUID(result["user_id"]))
        user.password_hash = old_hash
    response = await client.post(
        "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
    )
    assert response.status_code == 200
    async with application.state.database_sessions() as session:
        user = await session.get(User, UUID(result["user_id"]))
        assert user.password_hash != old_hash
        assert auth.passwords.verify_and_update(PASSWORD, user.password_hash) == (
            True,
            None,
        )


@pytest.mark.asyncio
async def test_database_session_insert_failure_rolls_back_user(account_client):
    application, client = account_client
    engine = application.state.database_sessions.kw["bind"]

    def fail(connection, cursor, statement, parameters, context, executemany):
        if statement.startswith("INSERT INTO sessions"):
            raise OperationalError(
                "private statement", None, RuntimeError("private credentials")
            )

    event.listen(engine.sync_engine, "before_cursor_execute", fail)
    try:
        response = await register(client)
    finally:
        event.remove(engine.sync_engine, "before_cursor_execute", fail)
    assert response.status_code == 503
    async with application.state.database_sessions() as session:
        assert (await session.scalars(select(User))).all() == []
        assert (await session.scalars(select(LoginSession))).all() == []


@pytest.mark.asyncio
async def test_change_password_keeps_current_session_and_revokes_others(account_client):
    application, client = account_client
    current = (await register(client)).json()
    other_device = (
        await client.post(
            "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
        )
    ).json()
    other_user = (await register(client, "other_user")).json()
    new_password = " 新密码🙂123"
    assert len(new_password) == 8

    response = await client.post(
        "/api/v1/auth/password",
        headers=bearer(current["access_token"]),
        json={"current_password": PASSWORD, "new_password": new_password},
    )
    assert response.status_code == 204 and response.content == b""
    assert response.headers["cache-control"] == "no-store"

    # 其他设备的会话被撤销，当前会话与其他账号不受影响。
    revoked = await client.get(
        "/api/v1/workouts", headers=bearer(other_device["access_token"])
    )
    assert revoked.status_code == 401
    assert revoked.json()["error"]["code"] == "AUTH_REQUIRED"
    assert (
        await client.get("/api/v1/workouts", headers=bearer(current["access_token"]))
    ).status_code == 200
    assert (
        await client.get("/api/v1/workouts", headers=bearer(other_user["access_token"]))
    ).status_code == 200

    # 旧密码拒绝登录，新密码按原样（含前导空格）校验通过。
    assert (
        await client.post(
            "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
        )
    ).status_code == 401
    assert (
        await client.post(
            "/api/v1/auth/login",
            json={"username": "account_one", "password": new_password.strip()},
        )
    ).status_code == 422
    assert (
        await client.post(
            "/api/v1/auth/login",
            json={"username": "account_one", "password": new_password},
        )
    ).status_code == 200

    async with application.state.database_sessions() as session:
        user = await session.get(User, UUID(current["user_id"]))
        assert user.password_hash.startswith("$argon2id$")
        assert auth.passwords.verify(new_password, user.password_hash)
        assert not auth.passwords.verify(PASSWORD, user.password_hash)
        kept = await session.get(
            LoginSession, auth.token_digest(current["access_token"])
        )
        dropped = await session.get(
            LoginSession, auth.token_digest(other_device["access_token"])
        )
        assert kept.revoked_at is None and dropped.revoked_at is not None


@pytest.mark.asyncio
@pytest.mark.parametrize("wrong_password", ["x", "wrong current password"])
async def test_change_password_wrong_current_keeps_password_and_sessions(
    account_client, wrong_password
):
    application, client = account_client
    current = (await register(client)).json()
    other_device = (
        await client.post(
            "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
        )
    ).json()
    async with application.state.database_sessions() as session:
        before_hash = (await session.get(User, UUID(current["user_id"]))).password_hash

    response = await client.post(
        "/api/v1/auth/password",
        headers=bearer(current["access_token"]),
        json={"current_password": wrong_password, "new_password": "newpass123"},
    )
    assert response.status_code == 401
    assert response.headers["www-authenticate"] == "Bearer"
    assert response.headers["cache-control"] == "no-store"
    assert response.json()["error"]["code"] == "INVALID_CREDENTIALS"
    assert response.json()["error"]["message"] == "旧密码错误"

    async with application.state.database_sessions() as session:
        after_hash = (await session.get(User, UUID(current["user_id"]))).password_hash
        assert after_hash == before_hash
        assert (
            await session.get(
                LoginSession, auth.token_digest(other_device["access_token"])
            )
        ).revoked_at is None
    assert (
        await client.post(
            "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
        )
    ).status_code == 200


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "changes,expected_paths",
    [
        ({"current_password": ""}, ["/current_password"]),
        ({"current_password": "x" * 129}, ["/current_password"]),
        ({"new_password": "x" * 7}, ["/new_password"]),
        ({"new_password": "x" * 129}, ["/new_password"]),
        ({"current_password": 123}, ["/current_password"]),
        ({"new_password": None}, ["/new_password"]),
        ({"private-extra-key": "must-not-echo"}, []),
    ],
)
async def test_change_password_invalid_payload_does_not_echo(
    account_client, caplog, changes, expected_paths
):
    _, client = account_client
    current = (await register(client)).json()
    payload = {"current_password": PASSWORD, "new_password": "valid_new_pw"} | changes
    response = await client.post(
        "/api/v1/auth/password",
        headers=bearer(current["access_token"]),
        json=payload,
    )
    assert response.status_code == 422
    assert response.headers["cache-control"] == "no-store"
    body = response.json()["error"]
    assert body["code"] == "VALIDATION_ERROR"
    assert [item["path"] for item in body["fields"]] == expected_paths
    assert PASSWORD not in response.text + caplog.text
    assert "valid_new_pw" not in response.text + caplog.text
    for value in changes.values():
        if isinstance(value, str) and len(value) > 6:
            assert value not in response.text + caplog.text
    assert "private-extra-key" not in response.text


@pytest.mark.asyncio
async def test_change_password_requires_active_session(account_client, monkeypatch):
    _, client = account_client
    body = {"current_password": PASSWORD, "new_password": "valid_new_pw"}
    for headers in (
        {},
        {"Authorization": "Basic not-a-token"},
        {"Authorization": "Bearer unknown-token"},
    ):
        response = await client.post(
            "/api/v1/auth/password", headers=headers, json=body
        )
        assert response.status_code == 401
        assert response.headers["www-authenticate"] == "Bearer"
        assert response.json()["error"]["code"] == "AUTH_REQUIRED"

    issued_at = datetime(2026, 1, 1, tzinfo=UTC)
    monkeypatch.setattr(auth, "now_utc", lambda: issued_at)
    first = (await register(client)).json()
    await client.post("/api/v1/auth/logout", headers=bearer(first["access_token"]))
    revoked = await client.post(
        "/api/v1/auth/password", headers=bearer(first["access_token"]), json=body
    )
    assert revoked.status_code == 401
    assert revoked.json()["error"]["code"] == "AUTH_REQUIRED"

    second = (
        await client.post(
            "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
        )
    ).json()
    monkeypatch.setattr(auth, "now_utc", lambda: issued_at + timedelta(days=365))
    expired = await client.post(
        "/api/v1/auth/password", headers=bearer(second["access_token"]), json=body
    )
    assert expired.status_code == 401
    assert expired.json()["error"]["code"] == "AUTH_REQUIRED"


@pytest.mark.asyncio
async def test_change_password_rejects_session_revoked_during_hashing(
    account_client, monkeypatch
):
    application, client = account_client
    first = (await register(client)).json()
    second = (
        await client.post(
            "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
        )
    ).json()
    async with application.state.database_sessions() as session:
        before_hash = (await session.get(User, UUID(first["user_id"]))).password_hash

    original = auth.password_work

    async def revoke_after_hash(request, function, *arguments):
        result = await original(request, function, *arguments)
        if function == auth.passwords.hash:
            logout_response = await client.post(
                "/api/v1/auth/logout", headers=bearer(first["access_token"])
            )
            assert logout_response.status_code == 204
        return result

    monkeypatch.setattr(auth, "password_work", revoke_after_hash)
    response = await client.post(
        "/api/v1/auth/password",
        headers=bearer(first["access_token"]),
        json={"current_password": PASSWORD, "new_password": "newpass123"},
    )
    assert response.status_code == 401
    assert response.json()["error"]["code"] == "AUTH_REQUIRED"
    async with application.state.database_sessions() as session:
        assert (
            await session.get(User, UUID(first["user_id"]))
        ).password_hash == before_hash
        assert (
            await session.get(LoginSession, auth.token_digest(second["access_token"]))
        ).revoked_at is None


@pytest.mark.asyncio
@pytest.mark.parametrize("mutation", ["password_changed", "user_deleted"])
async def test_login_rechecks_account_and_password_hash_before_issuing_session(
    account_client, monkeypatch, mutation
):
    application, client = account_client
    registered = (await register(client)).json()
    user_id = UUID(registered["user_id"])
    original = auth.password_work

    async def mutate_after_verify(request, function, *arguments):
        result = await original(request, function, *arguments)
        if function == auth.passwords.verify_and_update:
            async with (
                application.state.database_sessions() as session,
                session.begin(),
            ):
                if mutation == "password_changed":
                    user = await session.get(User, user_id)
                    user.password_hash = auth.passwords.hash("updated password 2026")
                else:
                    await session.execute(
                        delete(LoginSession).where(LoginSession.user_id == user_id)
                    )
                    await session.execute(delete(User).where(User.user_id == user_id))
        return result

    monkeypatch.setattr(auth, "password_work", mutate_after_verify)
    response = await client.post(
        "/api/v1/auth/login", json={"username": "account_one", "password": PASSWORD}
    )
    assert response.status_code == 401
    assert response.json()["error"]["code"] == "INVALID_CREDENTIALS"
    async with application.state.database_sessions() as session:
        expected_sessions = 1 if mutation == "password_changed" else 0
        assert (
            len((await session.scalars(select(LoginSession))).all())
            == expected_sessions
        )


@pytest.mark.asyncio
async def test_login_releases_db_connection_while_password_work_runs(
    account_database, monkeypatch
):
    settings, schema, _, _ = account_database
    engine = create_async_engine(
        settings.url,
        connect_args={"options": f"-c search_path={schema}"},
        pool_size=2,
        max_overflow=0,
        pool_timeout=HEALTH_TIMEOUT_SECONDS,
        hide_parameters=True,
    )
    application = create_app(settings)
    waiting = 0
    all_waiting = asyncio.Event()
    release = threading.Event()
    original_work = auth.password_work

    async def tracked_work(request, function, *arguments):
        nonlocal waiting
        if function == auth.passwords.verify_and_update:
            waiting += 1
            if waiting == 3:
                all_waiting.set()
        return await original_work(request, function, *arguments)

    def blocking_verify(password, encoded):
        assert release.wait(5)
        return False, None

    monkeypatch.setattr(auth, "password_work", tracked_work)
    monkeypatch.setattr(auth.passwords, "verify_and_update", blocking_verify)
    try:
        async with application.router.lifespan_context(application):
            application.state.database_sessions = async_sessionmaker(
                engine, expire_on_commit=False
            )
            async with AsyncClient(
                transport=ASGITransport(app=application), base_url="https://test"
            ) as client:
                token = (await register(client)).json()["access_token"]
                # 启动 3 个并发登录超过 pool_size=2，若占连接会阻塞读列表与 /health。
                logins = [
                    asyncio.create_task(
                        client.post(
                            "/api/v1/auth/login",
                            headers={"X-Real-IP": f"198.51.100.{index}"},
                            json={"username": f"missing_{index}", "password": PASSWORD},
                        )
                    )
                    for index in range(1, 4)
                ]
                await asyncio.wait_for(all_waiting.wait(), timeout=2)
                assert engine.pool.checkedout() == 0
                workouts = await asyncio.wait_for(
                    client.get("/api/v1/workouts", headers=bearer(token)), timeout=1
                )
                health = await asyncio.wait_for(client.get("/health"), timeout=1)
                assert engine.pool.checkedout() == 0
                assert workouts.status_code == 200
                assert health.status_code == 200 and health.json() == {"status": "ok"}
                release.set()
                responses = await asyncio.gather(*logins)
                assert [item.status_code for item in responses] == [401, 401, 401]
    finally:
        release.set()
        await engine.dispose()


@pytest.mark.asyncio
async def test_sixty_concurrent_logins_do_not_starve_workouts_or_health(
    account_database,
):
    settings, schema, _, _ = account_database
    engine = create_async_engine(
        settings.url,
        connect_args={"options": f"-c search_path={schema}"},
        pool_size=2,
        max_overflow=0,
        pool_timeout=HEALTH_TIMEOUT_SECONDS,
        hide_parameters=True,
    )
    application = create_app(settings)
    try:
        async with application.router.lifespan_context(application):
            application.state.database_sessions = async_sessionmaker(
                engine, expire_on_commit=False
            )
            async with AsyncClient(
                transport=ASGITransport(app=application), base_url="https://test"
            ) as client:
                token = (await register(client)).json()["access_token"]
                batch_started = monotonic()
                logins = [
                    asyncio.create_task(
                        client.post(
                            "/api/v1/auth/login",
                            headers={"X-Real-IP": f"203.0.113.{index}"},
                            json={"username": f"unknown_{index}", "password": PASSWORD},
                        )
                    )
                    for index in range(1, 61)
                ]
                await asyncio.sleep(0.05)
                read_started = monotonic()
                workouts = await client.get("/api/v1/workouts", headers=bearer(token))
                read_elapsed = monotonic() - read_started
                health_started = monotonic()
                health = await client.get("/health")
                health_elapsed = monotonic() - health_started
                responses = await asyncio.gather(*logins)
                batch_elapsed = monotonic() - batch_started

                assert workouts.status_code == 200
                assert health.status_code == 200 and health.json() == {"status": "ok"}
                assert all(item.status_code == 401 for item in responses)
                assert read_elapsed < 0.5 and read_elapsed < batch_elapsed / 2
                assert health_elapsed < 0.5 and health_elapsed < batch_elapsed / 2
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_login_and_register_rate_limits_return_429_without_hashing(
    account_client, monkeypatch
):
    application, client = account_client
    now = [1000.0]
    application.state.auth_rate_limiter = auth.SlidingWindowLimiter(
        window_seconds=60.0, clock=lambda: now[0]
    )
    application.state.login_account_limit = 2
    application.state.login_ip_limit = 3
    application.state.register_ip_limit = 2

    hash_calls = []
    original_work = auth.password_work

    async def tracked_work(request, function, *arguments):
        hash_calls.append(function.__name__)
        return await original_work(request, function, *arguments)

    monkeypatch.setattr(auth, "password_work", tracked_work)

    # 注册按 IP 限流（上限 2），第 3 次直接 429 且不进入哈希计算。
    for index in range(2):
        res = await client.post(
            "/api/v1/auth/register",
            headers={"X-Real-IP": "198.51.100.10"},
            json={"username": f"reg_user_{index}", "password": PASSWORD},
        )
        assert res.status_code == 201
    before_limited_reg = len(hash_calls)
    limited_reg = await client.post(
        "/api/v1/auth/register",
        headers={"X-Real-IP": "198.51.100.10"},
        json={"username": "reg_user_2", "password": PASSWORD},
    )
    assert limited_reg.status_code == 429
    assert limited_reg.headers["cache-control"] == "no-store"
    assert int(limited_reg.headers["retry-after"]) == 60
    assert limited_reg.json()["error"]["code"] == "RATE_LIMITED"
    assert len(hash_calls) == before_limited_reg

    # 登录按账号限流（跨 IP 仍拦下同一账号）与按 IP 限流。
    for ip in ("198.51.100.11", "198.51.100.12"):
        res = await client.post(
            "/api/v1/auth/login",
            headers={"X-Real-IP": ip},
            json={"username": "reg_user_0", "password": "wrong password"},
        )
        assert res.status_code == 401
    before_limited_login = len(hash_calls)
    limited_account = await client.post(
        "/api/v1/auth/login",
        headers={"X-Real-IP": "198.51.100.13"},
        json={"username": "REG_USER_0", "password": PASSWORD},
    )
    assert limited_account.status_code == 429
    assert limited_account.headers["cache-control"] == "no-store"
    assert int(limited_account.headers["retry-after"]) == 60
    assert limited_account.json()["error"]["code"] == "RATE_LIMITED"
    assert len(hash_calls) == before_limited_login

    # 同 IP 访问不同账号触发 IP 限流（上限 3）。
    for index in range(3):
        res = await client.post(
            "/api/v1/auth/login",
            headers={"X-Real-IP": "198.51.100.20"},
            json={"username": f"other_{index}", "password": "wrong password"},
        )
        assert res.status_code == 401
    limited_ip = await client.post(
        "/api/v1/auth/login",
        headers={"X-Real-IP": "198.51.100.20"},
        json={"username": "other_3", "password": "wrong password"},
    )
    assert limited_ip.status_code == 429
    assert limited_ip.json()["error"]["code"] == "RATE_LIMITED"

    # 窗口过后恢复正常登录。
    now[0] += 60.0
    recovered = await client.post(
        "/api/v1/auth/login",
        headers={"X-Real-IP": "198.51.100.13"},
        json={"username": "reg_user_0", "password": PASSWORD},
    )
    assert recovered.status_code == 200
