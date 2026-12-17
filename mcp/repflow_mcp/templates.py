"""训练模板：入参模型、按 docs/api/templates.yaml 的本地校验、与后端格式互转。"""

import math
import re
from datetime import UTC, datetime
from typing import Annotated

from pydantic import BaseModel, ConfigDict, Field

from .analysis import grams_to_kg, kg_to_grams
from .catalog import BY_ID, exercise_name
from .client import ToolFailure

MAX_NAME_LENGTH = 100
MAX_TARGETS = 50
MAX_WEIGHT_GRAMS = 1_000_000


class TargetInput(BaseModel):
    # forbid：把 weight、kg 之类的笔误当场报出来，而不是静默丢字段
    model_config = ConfigDict(extra="forbid")

    exercise_id: Annotated[str, Field(description="动作 id，必须来自 list_exercises")]
    sets: Annotated[int, Field(description="计划组数，1–100")]
    reps: Annotated[int, Field(description="每组目标次数，1–9999")]
    weight_kg: Annotated[
        float | None,
        Field(
            description="每组目标重量，单位 kg（可小数，0–1000）；不填或 null 表示未设定"
        ),
    ] = None


def now_utc_millis() -> str:
    """当前 UTC 时刻，毫秒精度、Z 结尾，如 2026-12-10T08:30:00.123Z。"""
    return datetime.now(UTC).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def build_payload(name: str, targets: list[TargetInput], updated_at: str) -> dict:
    """校验并转成 PUT 请求体（重量换成整数克）；不合法时一次列出全部问题。"""
    problems: list[str] = []
    if not 1 <= len(name) <= MAX_NAME_LENGTH or not re.search(r"\S", name):
        problems.append(
            f"name 需为 1–{MAX_NAME_LENGTH} 个字符且不能全是空白（当前 {len(name)} 个字符）"
        )
    if not 1 <= len(targets) <= MAX_TARGETS:
        problems.append(f"targets 需为 1–{MAX_TARGETS} 项（当前 {len(targets)} 项）")

    body_targets = []
    for index, target in enumerate(targets):
        where = f"targets[{index}]"
        if target.exercise_id not in BY_ID:
            problems.append(
                f"{where}.exercise_id={target.exercise_id!r} 不在动作库中，"
                "请先调用 list_exercises 取得合法 id"
            )
        if not 1 <= target.sets <= 100:
            problems.append(f"{where}.sets={target.sets} 需在 1–100 之间")
        if not 1 <= target.reps <= 9999:
            problems.append(f"{where}.reps={target.reps} 需在 1–9999 之间")
        grams = None
        if target.weight_kg is not None:
            if not math.isfinite(target.weight_kg):
                problems.append(f"{where}.weight_kg 必须是有限数字")
            else:
                grams = kg_to_grams(target.weight_kg)
                if not 0 <= grams <= MAX_WEIGHT_GRAMS:
                    problems.append(
                        f"{where}.weight_kg={target.weight_kg} 需在 0–1000 kg 之间"
                    )
        body_targets.append(
            {
                "exercise_id": target.exercise_id,
                "sets": target.sets,
                "reps": target.reps,
                "weight_grams": grams,
            }
        )
    if problems:
        raise ToolFailure("参数不合法，未发送到后端：" + "；".join(problems))
    return {"name": name, "targets": body_targets, "updated_at": updated_at}


def describe_template(template: dict) -> dict:
    return {
        "template_id": template["template_id"],
        "name": template["name"],
        "updated_at": template["updated_at"],
        "targets": [
            {
                "exercise_id": t["exercise_id"],
                "exercise_name": exercise_name(t["exercise_id"]),
                "sets": t["sets"],
                "reps": t["reps"],
                "weight_kg": grams_to_kg(t["weight_grams"]),
            }
            for t in template["targets"]
        ],
    }
