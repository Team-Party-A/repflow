from datetime import date
from zoneinfo import ZoneInfo

import pytest

from repflow_mcp import analysis
from repflow_mcp.client import ToolFailure

from .conftest import make_set, make_workout

SHANGHAI = ZoneInfo("Asia/Shanghai")


def test_utc_bounds_single_day_shanghai():
    assert analysis.utc_bounds(date(2026, 12, 10), date(2026, 12, 10), SHANGHAI) == (
        "2026-12-09T16:00:00Z",
        "2026-12-10T16:00:00Z",
    )


def test_utc_bounds_range_is_inclusive_of_last_day():
    assert analysis.utc_bounds(date(2026, 12, 1), date(2026, 12, 31), SHANGHAI) == (
        "2026-11-30T16:00:00Z",
        "2026-12-31T16:00:00Z",
    )


def test_utc_bounds_follow_dst():
    # 2026-03-08 美国夏令时开始：当天只有 23 小时
    new_york = ZoneInfo("America/New_York")
    assert analysis.utc_bounds(date(2026, 3, 8), date(2026, 3, 8), new_york) == (
        "2026-03-08T05:00:00Z",
        "2026-03-09T04:00:00Z",
    )


@pytest.mark.parametrize(
    "text", ["20261210", "2026-13-01", "2026-02-30", "2026-1-5", ""]
)
def test_parse_date_rejects_bad_format(text):
    with pytest.raises(ToolFailure):
        analysis.parse_date(text, "start_date")


def test_parse_date_range_rejects_reversed():
    with pytest.raises(ToolFailure, match="不能早于"):
        analysis.parse_date_range("2026-12-10", "2026-12-09")


@pytest.mark.parametrize(
    ("kg", "grams"),
    [(60, 60000), (62.5, 62500), (0.0005, 1), (0.0004, 0), (1000, 1_000_000)],
)
def test_kg_to_grams_rounds_half_up(kg, grams):
    assert analysis.kg_to_grams(kg) == grams


def sample_workouts():
    return [
        make_workout(
            "w1",
            "2026-12-01T10:00:00Z",
            [
                make_set("bench_press", 8, 60000),
                make_set("bench_press", 6, 62500),
                make_set("pull_up", 10, None),  # 重量为 null 记 0
            ],
        ),
        make_workout(
            "w2",
            "2026-12-03T10:00:00Z",
            [make_set("bench_press", 8, 60000), make_set("dumbbell_curl", 12, 10000)],
        ),
    ]


def test_stats_none():
    stats = analysis.workout_stats(sample_workouts(), "none")
    # 60*8 + 62.5*6 + 0 + 60*8 + 10*12 = 480 + 375 + 480 + 120
    assert stats["total"] == {"workouts": 2, "sets": 5, "reps": 44, "volume_kg": 1455}
    assert "groups" not in stats


def test_stats_by_exercise_sorted_by_sets_then_reps():
    groups = analysis.workout_stats(sample_workouts(), "exercise")["groups"]
    assert [g["exercise_id"] for g in groups] == [
        "bench_press",
        "dumbbell_curl",
        "pull_up",
    ]
    assert groups[0] == {
        "exercise_id": "bench_press",
        "name": "杠铃卧推",
        "workouts": 2,
        "sets": 3,
        "reps": 22,
        "volume_kg": 1335,
    }
    assert groups[2]["volume_kg"] == 0


def test_stats_by_muscle_primary_full_secondary_half():
    stats = analysis.workout_stats(sample_workouts(), "muscle")
    muscles = {g["muscle"]: g for g in stats["groups"]}
    assert list(muscles) == ["chest", "back", "shoulders", "arms", "legs", "core"]
    # 杠铃卧推 3 组：胸 3 组；肩、臂各计一半
    assert muscles["chest"]["sets"] == 3
    assert muscles["chest"]["reps"] == 22
    assert muscles["chest"]["volume_kg"] == 1335
    # 肩：杠铃卧推次肌群 1.5 组 + 引体向上次肌群 0.5 组
    assert muscles["shoulders"]["sets"] == 2
    assert muscles["shoulders"]["reps"] == 11 + 5
    # 臂：杠铃卧推 1.5 + 引体 0.5 + 哑铃弯举主肌群 1
    assert muscles["arms"]["sets"] == 3
    assert muscles["back"]["sets"] == 1 and muscles["back"]["volume_kg"] == 0
    assert muscles["legs"]["sets"] == 0 and muscles["legs"]["workouts"] == 0
    assert stats["total"]["sets"] == 5


def test_stats_by_muscle_counts_half_sets():
    workouts = [
        make_workout("w", "2026-12-01T10:00:00Z", [make_set("bench_press", 8, 60000)])
    ]
    muscles = {
        g["muscle"]: g for g in analysis.workout_stats(workouts, "muscle")["groups"]
    }
    assert muscles["arms"]["sets"] == 0.5
    assert muscles["arms"]["volume_kg"] == 240


def test_stats_unknown_exercise_counted_in_total_only():
    workouts = [
        make_workout("w", "2026-12-01T10:00:00Z", [make_set("new_move", 5, 1000)])
    ]
    stats = analysis.workout_stats(workouts, "muscle")
    assert stats["total"]["sets"] == 1
    assert stats["unknown_exercise_sets"] == 1
    assert all(g["sets"] == 0 for g in stats["groups"])


def test_stats_rejects_bad_group_by():
    with pytest.raises(ToolFailure):
        analysis.workout_stats([], "week")


def test_personal_records():
    workouts = sample_workouts() + [
        make_workout("w3", "2026-12-05T10:00:00Z", [make_set("bench_press", 8, 60000)]),
    ]
    records = {
        r["exercise_id"]: r for r in analysis.personal_records(workouts, SHANGHAI)
    }
    bench = records["bench_press"]
    assert bench["max_weight"] == {"weight_kg": 62.5, "reps": 6, "date": "2026-12-01"}
    # 同为 8 次时取重量更大的；同值取最早（12-01）
    assert bench["max_reps"] == {"reps": 8, "weight_kg": 60, "date": "2026-12-01"}
    assert bench["max_volume"] == {
        "volume_kg": 480,
        "weight_kg": 60,
        "reps": 8,
        "date": "2026-12-01",
    }
    pull_up = records["pull_up"]
    assert pull_up["max_weight"] is None and pull_up["max_volume"] is None
    assert pull_up["max_reps"] == {"reps": 10, "weight_kg": None, "date": "2026-12-01"}


def test_personal_records_filter_and_local_date():
    # UTC 16:30 在上海已是次日
    workouts = [make_workout("w", "2026-12-01T16:30:00Z", [make_set("dips", 5, 0)])]
    records = analysis.personal_records(workouts, SHANGHAI, "dips")
    assert records[0]["max_reps"]["date"] == "2026-12-02"
    assert analysis.personal_records(workouts, SHANGHAI, "deadlift") == []
