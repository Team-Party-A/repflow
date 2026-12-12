"""日期换算、单位换算与统计：纯函数，不碰网络。"""

import re
from collections import defaultdict
from collections.abc import Iterable
from datetime import UTC, date, datetime, timedelta, tzinfo
from decimal import ROUND_HALF_UP, Decimal

from .catalog import BY_ID, MUSCLE_NAMES, exercise_name
from .client import ToolFailure

MAX_MEAL_DAYS = 31
_DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def parse_date(text: str, label: str) -> date:
    # date.fromisoformat 会放过 20261210 这类写法，这里要求严格的 YYYY-MM-DD
    if not isinstance(text, str) or not _DATE_PATTERN.match(text):
        raise ToolFailure(f"{label} 必须是 YYYY-MM-DD 格式的日期，收到：{text!r}")
    try:
        return date.fromisoformat(text)
    except ValueError:
        raise ToolFailure(f"{label} 不是有效日期：{text}") from None


def parse_date_range(start_date: str, end_date: str) -> tuple[date, date]:
    start = parse_date(start_date, "start_date")
    end = parse_date(end_date, "end_date")
    if end < start:
        raise ToolFailure(f"end_date（{end_date}）不能早于 start_date（{start_date}）")
    return start, end


def format_utc(moment: datetime) -> str:
    return moment.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def utc_bounds(start: date, end: date, tz: tzinfo) -> tuple[str, str]:
    """本地 [start 00:00, end 次日 00:00) 对应的 UTC 边界，即 started_from（含）/ started_before（不含）。"""
    first = datetime(start.year, start.month, start.day, tzinfo=tz)
    after_last = end + timedelta(days=1)
    last = datetime(after_last.year, after_last.month, after_last.day, tzinfo=tz)
    return format_utc(first), format_utc(last)


def iter_days(start: date, end: date) -> Iterable[date]:
    for offset in range((end - start).days + 1):
        yield start + timedelta(days=offset)


def parse_utc(text: str) -> datetime:
    return datetime.fromisoformat(text)


def to_local(text: str | None, tz: tzinfo) -> str | None:
    """后端时间 -> 带偏移的本地 ISO 字符串，如 2026-12-10T19:30:00+08:00。"""
    if text is None:
        return None
    return parse_utc(text).astimezone(tz).isoformat(timespec="seconds")


def kg_to_grams(kg: float) -> int:
    # 经 str 转 Decimal，避免 0.0005 之类的二进制误差影响四舍五入
    return int((Decimal(str(kg)) * 1000).quantize(Decimal(1), rounding=ROUND_HALF_UP))


def grams_to_kg(grams: int | None) -> float | None:
    return None if grams is None else round(grams / 1000, 3)


def _whole(value: float) -> int | float:
    return int(value) if value == int(value) else value


def set_volume_grams(workout_set: dict) -> int:
    """重量 × 次数；重量为 null（未填写）记 0。"""
    return (workout_set["weight_grams"] or 0) * workout_set["final_rep_count"]


def summarize_workout(workout: dict, tz: tzinfo) -> dict:
    sets = workout["sets"]
    names = list(dict.fromkeys(exercise_name(s["exercise_id"]) for s in sets))
    return {
        "workout_id": workout["workout_id"],
        "started_at": to_local(workout["started_at"], tz),
        "ended_at": to_local(workout["ended_at"], tz),
        "set_count": len(sets),
        "total_reps": sum(s["final_rep_count"] for s in sets),
        "total_volume_kg": grams_to_kg(sum(set_volume_grams(s) for s in sets)),
        "exercises": names,
    }


def describe_set(workout_set: dict) -> dict:
    return {
        "exercise_id": workout_set["exercise_id"],
        "exercise_name": exercise_name(workout_set["exercise_id"]),
        "reps": workout_set["final_rep_count"],
        "weight_kg": grams_to_kg(workout_set["weight_grams"]),
        "source": workout_set["record_source"],
    }


def describe_workout(workout: dict, tz: tzinfo) -> dict:
    return {
        **summarize_workout(workout, tz),
        "sets": [
            {"index": index, **describe_set(s)}
            for index, s in enumerate(workout["sets"], 1)
        ],
    }


class _Totals:
    def __init__(self) -> None:
        self.workout_ids: set[str] = set()
        self.sets = 0.0
        self.reps = 0.0
        self.volume_grams = 0.0

    def add(self, workout_id: str, workout_set: dict, weight: float = 1.0) -> None:
        self.workout_ids.add(workout_id)
        self.sets += weight
        self.reps += weight * workout_set["final_rep_count"]
        self.volume_grams += weight * set_volume_grams(workout_set)

    def as_dict(self) -> dict:
        return {
            "workouts": len(self.workout_ids),
            "sets": _whole(self.sets),
            "reps": _whole(self.reps),
            "volume_kg": round(self.volume_grams / 1000, 3),
        }


def workout_stats(workouts: list[dict], group_by: str) -> dict:
    if group_by not in ("none", "exercise", "muscle"):
        raise ToolFailure(f"group_by 只能是 none、exercise、muscle，收到：{group_by!r}")
    total = _Totals()
    by_exercise: dict[str, _Totals] = defaultdict(_Totals)
    by_muscle = {muscle: _Totals() for muscle in MUSCLE_NAMES}
    unknown_sets = 0
    for workout in workouts:
        workout_id = workout["workout_id"]
        for workout_set in workout["sets"]:
            exercise_id = workout_set["exercise_id"]
            total.add(workout_id, workout_set)
            by_exercise[exercise_id].add(workout_id, workout_set)
            exercise = BY_ID.get(exercise_id)
            if exercise is None:
                unknown_sets += 1
                continue
            # 规则同 iOS TrainingStats.muscleLoad：主肌群计全量，次肌群计一半
            for muscle in exercise.primary:
                by_muscle[muscle].add(workout_id, workout_set)
            for muscle in exercise.secondary:
                by_muscle[muscle].add(workout_id, workout_set, 0.5)

    result: dict = {"group_by": group_by, "total": total.as_dict()}
    if group_by == "exercise":
        ranked = sorted(
            by_exercise.items(), key=lambda kv: (-kv[1].sets, -kv[1].reps, kv[0])
        )
        result["groups"] = [
            {"exercise_id": key, "name": exercise_name(key), **value.as_dict()}
            for key, value in ranked
        ]
    elif group_by == "muscle":
        result["groups"] = [
            {"muscle": key, "name": MUSCLE_NAMES[key], **value.as_dict()}
            for key, value in by_muscle.items()
        ]
        result["note"] = (
            "肌群数据中，主要肌群计全量，次要肌群计一半（组数、次数、总重量同样折半）。"
        )
        if unknown_sets:
            result["unknown_exercise_sets"] = unknown_sets
    return result


def _chronological(workouts: list[dict]) -> list[dict]:
    return sorted(workouts, key=lambda w: (parse_utc(w["started_at"]), w["workout_id"]))


def personal_records(
    workouts: list[dict], tz: tzinfo, exercise_id: str | None = None
) -> list[dict]:
    """逐动作的纪录。同值时保留最早达成的一次。"""
    best: dict[str, dict] = {}
    for workout in _chronological(workouts):
        day = parse_utc(workout["started_at"]).astimezone(tz).date().isoformat()
        for workout_set in workout["sets"]:
            key = workout_set["exercise_id"]
            if exercise_id and key != exercise_id:
                continue
            reps = workout_set["final_rep_count"]
            grams = workout_set["weight_grams"]
            volume = set_volume_grams(workout_set)
            entry = best.setdefault(key, {})
            if grams and (grams, reps) > entry.get("w", (0, 0)):
                entry["w"] = (grams, reps)
                entry["w_date"] = day
            if (reps, grams or 0) > entry.get("r", (0, 0, None))[:2]:
                entry["r"] = (reps, grams or 0, grams)
                entry["r_date"] = day
            if volume > entry.get("v", (0, 0, 0))[0]:
                entry["v"] = (volume, grams, reps)
                entry["v_date"] = day

    records = []
    for key, entry in sorted(best.items()):
        record: dict = {"exercise_id": key, "exercise_name": exercise_name(key)}
        weight = entry.get("w")
        record["max_weight"] = (
            {
                "weight_kg": grams_to_kg(weight[0]),
                "reps": weight[1],
                "date": entry["w_date"],
            }
            if weight
            else None
        )
        reps, _, grams = entry["r"]
        record["max_reps"] = {
            "reps": reps,
            "weight_kg": grams_to_kg(grams),
            "date": entry["r_date"],
        }
        volume = entry.get("v")
        record["max_volume"] = (
            {
                "volume_kg": grams_to_kg(volume[0]),
                "weight_kg": grams_to_kg(volume[1]),
                "reps": volume[2],
                "date": entry["v_date"],
            }
            if volume
            else None
        )
        records.append(record)
    return records


def describe_meal(meal: dict, tz: tzinfo) -> dict:
    return {
        "meal_id": meal["id"],
        "eaten_at": to_local(meal["eaten_at"], tz),
        "items": [
            {
                "food": item["food"]["name"],
                "preparation": item["food"]["preparation"],
                "grams": item["grams"],
                "source": item["food"]["source"],
                "nutrients": item["nutrients"],
            }
            for item in meal["items"]
        ],
        "totals": meal["totals"],
    }
