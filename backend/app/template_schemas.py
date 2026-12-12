import re
from typing import Annotated

from pydantic import Field, field_validator

from app.exercise_catalog import EXERCISE_IDS
from app.workout_schemas import StrictInput, UtcTime


class TargetInput(StrictInput):
    exercise_id: str
    sets: int = Field(ge=1, le=100)
    reps: int = Field(ge=1, le=9999)
    weight_grams: Annotated[int, Field(ge=0, le=1000000)] | None

    @field_validator("exercise_id")
    @classmethod
    def known_exercise(cls, value):
        if value not in EXERCISE_IDS:
            raise ValueError("动作不在已确认的共享清单中")
        return value


class TemplateInput(StrictInput):
    name: str = Field(min_length=1, max_length=100)
    targets: list[TargetInput] = Field(min_length=1, max_length=50)
    updated_at: UtcTime

    @field_validator("name")
    @classmethod
    def not_blank(cls, value):
        # 与契约的 pattern \S 一致；只校验，不 strip，名称原样保存。
        if not re.search(r"\S", value):
            raise ValueError("名称不能全是空白")
        return value
