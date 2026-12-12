from copy import deepcopy
from uuid import uuid4

import pytest
from alembic import command
from sqlalchemy import inspect, select, text
from sqlalchemy.exc import IntegrityError
from test_accounts import bearer, register
from test_workout_migration import NOW, seed_user

from app.models import TrainingTemplate

T1 = "2026-12-10T08:30:00.123Z"
T2 = "2026-12-10T08:31:00Z"
T0 = "2026-12-10T08:00:00Z"
PUSH = {
    "name": "推日",
    "updated_at": T1,
    "targets": [
        {"exercise_id": "bench_press", "sets": 4, "reps": 8, "weight_grams": 60000},
        {
            "exercise_id": "dumbbell_lateral_raise",
            "sets": 3,
            "reps": 12,
            "weight_grams": None,
        },
    ],
}


def url(template_id):
    return "/api/v1/templates/" + str(template_id)


async def login(client, username="Account_One"):
    return bearer((await register(client, username)).json()["access_token"])


def with_changes(**changes):
    return deepcopy(PUSH) | changes


@pytest.mark.asyncio
async def test_create_read_list_and_idempotent_put(account_client):
    _, client = account_client
    headers = await login(client)
    first, second = uuid4(), uuid4()
    created = await client.put(url(first), json=PUSH, headers=headers)
    assert created.status_code == 201, created.text
    expected = PUSH | {
        "template_id": str(first),
        "updated_at": "2026-12-10T08:30:00.123000Z",
    }
    assert created.json() == expected
    for _ in range(2):
        again = await client.put(url(first), json=PUSH, headers=headers)
        assert again.status_code == 200
        assert again.json() == expected
    assert (await client.get(url(first), headers=headers)).json() == expected
    assert (await client.get("/api/v1/templates", headers=headers)).json() == {
        "items": [expected]
    }
    await client.put(url(second), json=with_changes(name="拉日"), headers=headers)
    listed = (await client.get("/api/v1/templates", headers=headers)).json()["items"]
    assert [item["name"] for item in listed] == ["拉日", "推日"]


@pytest.mark.asyncio
async def test_latest_write_wins_and_stale_write_returns_stored(account_client):
    _, client = account_client
    headers = await login(client)
    template_id = uuid4()
    await client.put(url(template_id), json=PUSH, headers=headers)
    newer = with_changes(name="新名字", updated_at=T2, targets=PUSH["targets"][:1])
    replaced = await client.put(url(template_id), json=newer, headers=headers)
    assert replaced.status_code == 200
    assert replaced.json()["name"] == "新名字"
    assert len(replaced.json()["targets"]) == 1
    stale = await client.put(
        url(template_id), json=with_changes(updated_at=T0), headers=headers
    )
    assert stale.status_code == 200
    assert stale.json() == replaced.json()
    assert (await client.get(url(template_id), headers=headers)).json() == (
        replaced.json()
    )


@pytest.mark.asyncio
async def test_delete_marker_blocks_older_put_and_newer_put_revives(account_client):
    _, client = account_client
    headers = await login(client)
    template_id = uuid4()
    await client.put(url(template_id), json=PUSH, headers=headers)
    for _ in range(2):
        deleted = await client.delete(
            url(template_id), params={"deleted_at": T2}, headers=headers
        )
        assert deleted.status_code == 204
    assert (await client.get(url(template_id), headers=headers)).status_code == 404
    assert (await client.get("/api/v1/templates", headers=headers)).json() == {
        "items": []
    }
    for stamp in (T1, T2):
        blocked = await client.put(
            url(template_id), json=with_changes(updated_at=stamp), headers=headers
        )
        assert blocked.status_code == 409
        assert blocked.json()["error"]["code"] == "TEMPLATE_DELETED"
    # 更早的删除不能把标记时刻往回拨。
    await client.delete(url(template_id), params={"deleted_at": T0}, headers=headers)
    assert (
        await client.put(
            url(template_id), json=with_changes(updated_at=T1), headers=headers
        )
    ).status_code == 409
    revived = await client.put(
        url(template_id),
        json=with_changes(updated_at="2026-12-10T09:00:00Z"),
        headers=headers,
    )
    assert revived.status_code == 200
    assert (await client.get(url(template_id), headers=headers)).status_code == 200


@pytest.mark.asyncio
async def test_delete_before_create_blocks_earlier_put(account_client):
    _, client = account_client
    headers = await login(client)
    template_id = uuid4()
    deleted = await client.delete(
        url(template_id), params={"deleted_at": T2}, headers=headers
    )
    assert deleted.status_code == 204
    early = await client.put(url(template_id), json=PUSH, headers=headers)
    assert early.status_code == 409
    assert early.json()["error"]["code"] == "TEMPLATE_DELETED"


@pytest.mark.asyncio
async def test_delete_ignored_when_not_newer_than_stored(account_client):
    _, client = account_client
    headers = await login(client)
    template_id = uuid4()
    await client.put(url(template_id), json=PUSH, headers=headers)
    for stamp in (T1, T0):
        response = await client.delete(
            url(template_id), params={"deleted_at": stamp}, headers=headers
        )
        assert response.status_code == 204
    assert (await client.get(url(template_id), headers=headers)).status_code == 200


@pytest.mark.asyncio
async def test_invalid_bodies_return_validation_error(account_client):
    _, client = account_client
    headers = await login(client)
    template_id = uuid4()
    bad_target = PUSH["targets"][0]
    # 路径为 None 的用例只检查状态码：长度、类型等错误同样落在 422，但路径不是本测试关心的点。
    cases = [
        (
            "/targets/0/exercise_id",
            with_changes(targets=[bad_target | {"exercise_id": "not_a_move"}]),
        ),
        ("/name", with_changes(name="  \u3000\n")),
        ("/name", with_changes(name="a" * 101)),
        ("/targets", with_changes(targets=[])),
        ("/targets/0/reps", with_changes(targets=[bad_target | {"reps": 0}])),
        ("/targets/0/reps", with_changes(targets=[bad_target | {"reps": 8.0}])),
        ("/targets/0/sets", with_changes(targets=[bad_target | {"sets": True}])),
        (
            "/targets/0/weight_grams",
            with_changes(targets=[bad_target | {"weight_grams": 1000001}]),
        ),
        (None, with_changes(targets=[{**bad_target, "weight_grams": "1"}])),
        (
            None,
            with_changes(
                targets=[{k: v for k, v in bad_target.items() if k != "weight_grams"}]
            ),
        ),
        ("/updated_at", with_changes(updated_at="2026-12-10 08:30:00")),
        (None, PUSH | {"extra": 1}),
    ]
    for path, body in cases:
        response = await client.put(url(template_id), json=body, headers=headers)
        assert response.status_code == 422, body
        error = response.json()["error"]
        assert error["code"] == "VALIDATION_ERROR"
        if path is not None:
            assert {"path": path, "message": "字段不符合接口要求"} in error["fields"]
    assert (await client.get(url(template_id), headers=headers)).status_code == 404
    long_name = with_changes(name="长" * 100)
    assert (
        await client.put(url(template_id), json=long_name, headers=headers)
    ).status_code == 201
    padded = with_changes(name=" 推日 ", updated_at=T2)
    stored = await client.put(url(template_id), json=padded, headers=headers)
    assert stored.json()["name"] == " 推日 "
    missing = await client.delete(url(template_id), headers=headers)
    assert missing.status_code == 422
    assert missing.json()["error"]["fields"] == [
        {"path": "", "message": "字段不符合接口要求"}
    ]


@pytest.mark.asyncio
async def test_other_accounts_get_not_found_and_cannot_change_template(
    account_client,
):
    application, client = account_client
    owner = await login(client, "Owner_One")
    other = await login(client, "Other_One")
    template_id = uuid4()
    await client.put(url(template_id), json=PUSH, headers=owner)
    before = (await client.get(url(template_id), headers=owner)).json()
    attempts = [
        client.get(url(template_id), headers=other),
        client.put(
            url(template_id),
            json=with_changes(name="篡改", updated_at=T2),
            headers=other,
        ),
        client.put(url(template_id), json=PUSH, headers=other),
        client.delete(url(template_id), params={"deleted_at": T2}, headers=other),
    ]
    for attempt in attempts:
        response = await attempt
        assert response.status_code == 404
        assert response.json()["error"]["code"] == "NOT_FOUND"
    assert (await client.get(url(template_id), headers=owner)).json() == before
    assert (await client.get("/api/v1/templates", headers=other)).json() == {
        "items": []
    }
    # 他人对不存在的 ID 先占位，也不会改变原账号的归属。
    async with application.state.database_sessions() as session:
        owners = (await session.scalars(select(TrainingTemplate.user_id))).all()
    assert len(owners) == 1


@pytest.mark.asyncio
async def test_requires_authentication(account_client):
    _, client = account_client
    template_id = uuid4()
    responses = [
        await client.get("/api/v1/templates"),
        await client.get(url(template_id)),
        await client.put(url(template_id), json=PUSH),
        await client.delete(url(template_id), params={"deleted_at": T2}),
    ]
    for response in responses:
        assert response.status_code == 401
        assert response.json()["error"]["code"] == "AUTH_REQUIRED"


def test_migration_downgrade_and_shape_constraints(account_database):
    _, _, engine, config = account_database
    with engine.begin() as connection:
        user_id = seed_user(connection)
    row = dict(
        template_id=uuid4(),
        user_id=user_id,
        is_deleted=False,
        name="x",
        targets=[],
        updated_at=NOW,
    )
    for changes in (
        {"name": None},
        {"targets": None},
        {"is_deleted": True},
        {"is_deleted": True, "name": None},
    ):
        with pytest.raises(IntegrityError), engine.begin() as connection:
            connection.execute(
                TrainingTemplate.__table__.insert().values(row | changes)
            )
    with engine.begin() as connection:
        connection.execute(
            TrainingTemplate.__table__.insert().values(
                row | {"is_deleted": True, "name": None, "targets": None}
            )
        )
        assert connection.scalar(text("SELECT count(*) FROM training_templates")) == 1
        config.attributes["connection"] = connection
        command.downgrade(config, "0003_nutrition")
        assert "training_templates" not in inspect(connection).get_table_names()
        command.upgrade(config, "head")
        assert "training_templates" in inspect(connection).get_table_names()
