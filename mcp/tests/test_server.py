import asyncio
import json
import re
import uuid

import pytest
from mcp.server.fastmcp.exceptions import ToolError

from repflow_mcp import server
from repflow_mcp.client import ApiError, ToolFailure
from repflow_mcp.templates import TargetInput

from .conftest import PASSWORD, error_body, make_set, make_workout

UTC_MILLIS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")

EXPECTED_TOOLS = {
    "list_workouts",
    "get_workout",
    "workout_stats",
    "exercise_history",
    "personal_records",
    "list_exercises",
    "list_meals",
    "list_templates",
    "get_template",
    "create_template",
    "replace_template",
}


def target(exercise_id="bench_press", sets=4, reps=8, weight_kg=None):
    return TargetInput(
        exercise_id=exercise_id, sets=sets, reps=reps, weight_kg=weight_kg
    )


def put_requests(backend):
    return backend.calls("PUT", "/templates")


def test_all_tools_registered():
    tools = asyncio.run(server.mcp.list_tools())
    assert {t.name for t in tools} == EXPECTED_TOOLS
    assert all(t.description for t in tools)


def test_missing_env_returns_chinese_error_instead_of_crashing(monkeypatch):
    server._client = None
    for name in ("REPFLOW_API_BASE_URL", "REPFLOW_USERNAME", "REPFLOW_PASSWORD"):
        monkeypatch.delenv(name, raising=False)
    with pytest.raises(ToolError, match="缺少环境变量"):
        asyncio.run(server.mcp.call_tool("list_templates", {}))


def test_list_exercises():
    result = server.list_exercises()
    assert len(result["exercises"]) == 34
    bench = next(e for e in result["exercises"] if e["exercise_id"] == "bench_press")
    assert bench["name"] == "杠铃卧推" and bench["primary_muscles"] == ["chest"]
    pulldown = next(
        e for e in result["exercises"] if e["exercise_id"] == "lat_pulldown"
    )
    assert pulldown["weight_kg_means"] == "器械或拉索上标记的配重"


# ---- 训练 ----


@pytest.fixture
def workouts(backend):
    backend.workouts = [
        make_workout(
            "11111111-1111-4111-8111-111111111111",
            "2026-12-01T01:00:00Z",
            [
                make_set("bench_press", 8, 60000),
                make_set("pull_up", 10, None, "manual"),
            ],
            ended_at="2026-12-01T02:00:00Z",
        ),
        make_workout(
            "22222222-2222-4222-8222-222222222222",
            "2026-12-02T01:00:00Z",
            [make_set("bench_press", 6, 62500)],
        ),
        make_workout(
            "33333333-3333-4333-8333-333333333333",
            "2026-12-03T01:00:00Z",
            [make_set("dumbbell_curl", 12, 10000)],
        ),
    ]
    return backend


def test_list_workouts_pages_through_and_converts_bounds(workouts):
    workouts.page_size = 1
    result = server.list_workouts("2026-12-01", "2026-12-02")
    assert result["count"] == 2
    first = result["workouts"][0]  # 最新的在前
    assert first["workout_id"].startswith("2222")
    assert first["started_at"] == "2026-12-02T09:00:00+08:00"
    assert first["ended_at"] is None
    older = result["workouts"][1]
    assert older["set_count"] == 2
    assert older["total_reps"] == 18
    assert older["total_volume_kg"] == 480
    assert older["exercises"] == ["杠铃卧推", "引体向上"]
    requests = workouts.calls("GET", "/workouts")
    assert len(requests) == 2
    assert requests[0].url.params["started_from"] == "2026-11-30T16:00:00Z"
    assert requests[0].url.params["started_before"] == "2026-12-02T16:00:00Z"


def test_list_workouts_bad_date_is_rejected_before_any_request(workouts):
    with pytest.raises(ToolFailure, match="YYYY-MM-DD"):
        server.list_workouts("12/01/2026", "2026-12-02")
    assert workouts.requests == []


def test_get_workout_finds_workout_on_later_page(workouts):
    workouts.page_size = 1
    result = server.get_workout("11111111-1111-4111-8111-111111111111")
    assert result["sets"] == [
        {
            "index": 1,
            "exercise_id": "bench_press",
            "exercise_name": "杠铃卧推",
            "reps": 8,
            "weight_kg": 60,
            "source": "automatic",
        },
        {
            "index": 2,
            "exercise_id": "pull_up",
            "exercise_name": "引体向上",
            "reps": 10,
            "weight_kg": None,
            "source": "manual",
        },
    ]
    assert result["ended_at"] == "2026-12-01T10:00:00+08:00"


def test_get_workout_not_found(workouts):
    with pytest.raises(ToolFailure, match="没有找到训练"):
        server.get_workout("99999999-9999-4999-8999-999999999999")
    with pytest.raises(ToolFailure, match="UUID"):
        server.get_workout("not-a-uuid")


def test_workout_stats_tool(workouts):
    result = server.workout_stats("2026-12-01", "2026-12-03", "exercise")
    assert result["total"] == {"workouts": 3, "sets": 4, "reps": 36, "volume_kg": 975}
    assert result["groups"][0]["exercise_id"] == "bench_press"
    assert result["time_zone"] == "Asia/Shanghai"


def test_exercise_history_stops_after_limit_workouts(workouts):
    workouts.page_size = 1
    result = server.exercise_history("bench_press", limit=1)
    assert len(result["workouts"]) == 1
    assert result["workouts"][0]["sets"][0]["weight_kg"] == 62.5
    # 命中后不再翻页：dumbbell_curl 那条（最新）+ 命中的这条 = 2 页
    assert len(workouts.calls("GET", "/workouts")) == 2


def test_exercise_history_rejects_unknown_exercise_and_bad_limit(workouts):
    with pytest.raises(ToolFailure, match="list_exercises"):
        server.exercise_history("squat_rack")
    with pytest.raises(ToolFailure, match="limit"):
        server.exercise_history("bench_press", limit=0)


def test_personal_records_tool(workouts):
    result = server.personal_records()
    by_id = {r["exercise_id"]: r for r in result["records"]}
    assert by_id["bench_press"]["max_weight"]["weight_kg"] == 62.5
    assert set(by_id) == {"bench_press", "pull_up", "dumbbell_curl"}
    only = server.personal_records("pull_up")
    assert [r["exercise_id"] for r in only["records"]] == ["pull_up"]


# ---- 饮食 ----


def test_list_meals_calls_each_day_with_timezone(backend):
    nutrients = {"carbs_g": 30, "protein_g": 3.6, "fat_g": 1.2, "energy_kcal": 145.2}
    backend.meals["2026-12-02"] = {
        "meals": [
            {
                "id": "m1",
                "revision": 1,
                "eaten_at": "2026-12-02T12:00:00+08:00",
                "items": [
                    {
                        "grams": 120,
                        "food": {
                            "name": "米饭",
                            "preparation": "熟",
                            "source": "verified",
                        },
                        "nutrients": nutrients,
                    }
                ],
                "totals": nutrients,
            }
        ],
        "totals": nutrients,
    }
    result = server.list_meals("2026-12-01", "2026-12-03")
    assert [d["date"] for d in result["days"]] == [
        "2026-12-01",
        "2026-12-02",
        "2026-12-03",
    ]
    assert result["days"][0]["meals"] == []
    meal = result["days"][1]["meals"][0]
    assert meal["eaten_at"] == "2026-12-02T12:00:00+08:00"
    assert meal["items"][0] == {
        "food": "米饭",
        "preparation": "熟",
        "grams": 120,
        "source": "verified",
        "nutrients": nutrients,
    }
    assert result["days"][1]["totals"] == nutrients
    requests = backend.calls("GET", "/nutrition/meals")
    assert [r.url.params["timezone"] for r in requests] == ["Asia/Shanghai"] * 3


def test_list_meals_limits_range_to_31_days(backend):
    server.list_meals("2026-12-01", "2026-12-31")  # 恰好 31 天
    assert len(backend.calls("GET", "/nutrition/meals")) == 31
    backend.requests.clear()
    with pytest.raises(ToolFailure, match="31"):
        server.list_meals("2026-12-01", "2027-01-01")
    assert backend.requests == []


# ---- 模板 ----


def test_create_get_list_roundtrip_sends_integer_grams(backend):
    created = server.create_template(
        "推日",
        [
            target(weight_kg=62.5),
            target("dumbbell_lateral_raise", 3, 12),
            target("dips", 3, 10, 0),
        ],
    )["template"]
    template_id = created["template_id"]
    assert str(uuid.UUID(template_id, version=4)) == template_id

    [request] = put_requests(backend)
    assert request.url.path.endswith(f"/templates/{template_id}")
    body = json.loads(request.content)
    assert UTC_MILLIS.match(body["updated_at"])
    assert body["targets"] == [
        {"exercise_id": "bench_press", "sets": 4, "reps": 8, "weight_grams": 62500},
        {
            "exercise_id": "dumbbell_lateral_raise",
            "sets": 3,
            "reps": 12,
            "weight_grams": None,
        },
        {"exercise_id": "dips", "sets": 3, "reps": 10, "weight_grams": 0},
    ]
    assert all(isinstance(t["weight_grams"], int | None) for t in body["targets"])

    assert created["targets"][0] == {
        "exercise_id": "bench_press",
        "exercise_name": "杠铃卧推",
        "sets": 4,
        "reps": 8,
        "weight_kg": 62.5,
    }
    assert created["targets"][1]["weight_kg"] is None
    assert server.get_template(template_id) == created
    assert server.list_templates()["templates"] == [created]


def test_replace_applied(backend):
    template_id = server.create_template("推日", [target()])["template"]["template_id"]
    # 避免创建与替换落在同一毫秒（相同时刻后端不会采用）
    backend.templates[template_id]["updated_at"] = "2020-01-01T00:00:00.000Z"
    result = server.replace_template(template_id, "推日 v2", [target("dips", 2, 6, 5)])
    assert result["applied"] is True
    assert result["template"]["name"] == "推日 v2"
    assert [t["exercise_id"] for t in result["template"]["targets"]] == ["dips"]
    assert backend.templates[template_id]["name"] == "推日 v2"


def test_replace_reports_newer_backend_version(backend):
    template_id = server.create_template("推日", [target()])["template"]["template_id"]
    # 手机刚改过，updated_at 比我们即将提交的更晚
    backend.templates[template_id]["updated_at"] = "2999-01-01T00:00:00.000Z"
    backend.templates[template_id]["name"] = "手机上的版本"
    result = server.replace_template(template_id, "Agent 的版本", [target()])
    assert result["applied"] is False
    assert "后端已有更新的版本，未覆盖" in result["message"]
    assert result["template"]["name"] == "手机上的版本"


def test_replace_missing_template_does_not_put(backend):
    with pytest.raises(ToolFailure, match="不存在"):
        server.replace_template(str(uuid.uuid4()), "x", [target()])
    assert put_requests(backend) == []


def test_replace_deleted_on_phone_explains(backend):
    template_id = server.create_template("推日", [target()])["template"]["template_id"]
    backend.deleted_at[template_id] = "2999-01-01T00:00:00.000Z"
    with pytest.raises(ToolFailure, match="已在手机上删除"):
        server.replace_template(template_id, "推日", [target()])


@pytest.mark.parametrize(
    ("name", "targets", "fragment"),
    [
        ("", [target()], "name"),
        ("   　", [target()], "name"),
        ("x" * 101, [target()], "name"),
        ("ok", [], "targets"),
        ("ok", [target()] * 51, "targets"),
        ("ok", [target("squat_rack")], "targets[0].exercise_id"),
        ("ok", [target(sets=0)], "sets"),
        ("ok", [target(sets=101)], "sets"),
        ("ok", [target(reps=0)], "reps"),
        ("ok", [target(reps=10000)], "reps"),
        ("ok", [target(weight_kg=-1)], "weight_kg"),
        ("ok", [target(weight_kg=1000.5)], "weight_kg"),
        ("ok", [target(weight_kg=float("nan"))], "weight_kg"),
    ],
)
def test_local_validation_rejects_without_calling_backend(
    backend, name, targets, fragment
):
    with pytest.raises(ToolFailure, match=re.escape(fragment)):
        server.create_template(name, targets)
    assert backend.requests == []


def test_local_validation_accepts_boundaries(backend):
    server.create_template(
        "x" * 100, [target(sets=100, reps=9999, weight_kg=1000)] * 50
    )
    body = json.loads(put_requests(backend)[0].content)
    assert body["targets"][0]["weight_grams"] == 1_000_000


def test_local_validation_lists_all_problems(backend):
    with pytest.raises(ToolFailure) as info:
        server.create_template("", [target(sets=0), target("nope")])
    message = str(info.value)
    assert (
        "name" in message
        and "targets[0].sets" in message
        and "targets[1].exercise_id" in message
    )


def test_extra_target_keys_are_rejected_by_schema():
    with pytest.raises(ToolError):
        asyncio.run(
            server.mcp.call_tool(
                "create_template",
                {
                    "name": "x",
                    "targets": [
                        {"exercise_id": "dips", "sets": 1, "reps": 1, "weight": 5}
                    ],
                },
            )
        )


def test_backend_validation_error_passed_through_verbatim(backend):
    # 后端比本地校验更严时，错误体原样交给 Agent
    fields = [{"path": "/targets/0/exercise_id", "message": "字段不符合接口要求"}]
    backend.template_put_error = (
        422,
        error_body("VALIDATION_ERROR", "请求字段不合法", fields),
    )
    with pytest.raises(ApiError) as info:
        server.create_template("推日", [target()])
    assert info.value.status == 422
    assert info.value.code == "VALIDATION_ERROR"
    assert info.value.message == "请求字段不合法"
    assert info.value.fields == fields
    text = str(info.value)
    assert "VALIDATION_ERROR" in text and "/targets/0/exercise_id" in text


def test_credentials_never_appear_in_tool_output(backend, workouts):
    outputs = [
        server.list_workouts("2026-12-01", "2026-12-03"),
        server.create_template("推日", [target()]),
        server.list_templates(),
    ]
    blob = json.dumps(outputs, ensure_ascii=False)
    assert PASSWORD not in blob and "token-" not in blob
