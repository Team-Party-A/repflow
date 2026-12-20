"""动作库。抄自 apps/apple/Shared/Exercise.swift，id 必须与 backend/app/exercise_catalog.py 一致
（tests/test_catalog.py 会比对）。"""

from dataclasses import dataclass

MUSCLE_NAMES = {
    "chest": "胸",
    "back": "背",
    "shoulders": "肩",
    "arms": "手臂",
    "legs": "腿",
    "core": "核心",
}

# weight_kg 在不同动作里记的是不同部分的重量，Agent 解读数字前必须知道
LOAD_MEANINGS = {
    "per_dumbbell": "单只哑铃的重量（两手各一只时不翻倍）",
    "barbell_total": "杠铃含杠总重",
    "added_to_bodyweight": "自重之外的额外负重，徒手记 0",
    "stack_weight": "器械或拉索上标记的配重",
}


@dataclass(frozen=True)
class Exercise:
    id: str
    name: str
    load: str
    primary: tuple[str, ...]
    secondary: tuple[str, ...] = ()


EXERCISES = (
    Exercise("dumbbell_curl", "哑铃弯举", "per_dumbbell", ("arms",)),
    Exercise(
        "dumbbell_shoulder_press", "哑铃肩推", "per_dumbbell", ("shoulders",), ("arms",)
    ),
    Exercise("dumbbell_squat", "持哑铃深蹲", "per_dumbbell", ("legs",), ("core",)),
    Exercise(
        "bench_press", "杠铃卧推", "barbell_total", ("chest",), ("shoulders", "arms")
    ),
    Exercise("deadlift", "硬拉", "barbell_total", ("back", "legs"), ("core", "arms")),
    Exercise(
        "pull_up", "引体向上", "added_to_bodyweight", ("back",), ("arms", "shoulders")
    ),
    Exercise(
        "push_up",
        "俯卧撑",
        "added_to_bodyweight",
        ("chest",),
        ("shoulders", "arms", "core"),
    ),
    Exercise(
        "dumbbell_bench_press",
        "哑铃卧推",
        "per_dumbbell",
        ("chest",),
        ("shoulders", "arms"),
    ),
    Exercise("dumbbell_fly", "哑铃飞鸟", "per_dumbbell", ("chest",), ("shoulders",)),
    Exercise(
        "barbell_row", "杠铃俯身划船", "barbell_total", ("back",), ("arms", "shoulders")
    ),
    Exercise("dumbbell_row", "哑铃单臂划船", "per_dumbbell", ("back",), ("arms",)),
    Exercise(
        "barbell_overhead_press",
        "杠铃推举",
        "barbell_total",
        ("shoulders",),
        ("arms", "core"),
    ),
    Exercise("dumbbell_lateral_raise", "哑铃侧平举", "per_dumbbell", ("shoulders",)),
    Exercise("barbell_curl", "杠铃弯举", "barbell_total", ("arms",)),
    Exercise("dumbbell_hammer_curl", "哑铃锤式弯举", "per_dumbbell", ("arms",)),
    Exercise(
        "dumbbell_overhead_triceps_extension",
        "哑铃颈后臂屈伸",
        "per_dumbbell",
        ("arms",),
        ("shoulders",),
    ),
    Exercise(
        "dips", "双杠臂屈伸", "added_to_bodyweight", ("arms", "chest"), ("shoulders",)
    ),
    Exercise("barbell_squat", "杠铃深蹲", "barbell_total", ("legs",), ("core", "back")),
    Exercise(
        "romanian_deadlift",
        "罗马尼亚硬拉",
        "barbell_total",
        ("legs",),
        ("back", "core"),
    ),
    Exercise("dumbbell_lunge", "哑铃箭步蹲", "per_dumbbell", ("legs",), ("core",)),
    Exercise(
        "hanging_leg_raise", "悬垂举腿", "added_to_bodyweight", ("core",), ("arms",)
    ),
    Exercise(
        "ab_rollout", "腹轮滚出", "added_to_bodyweight", ("core",), ("shoulders",)
    ),
    Exercise(
        "dumbbell_reverse_fly",
        "俯身哑铃飞鸟",
        "per_dumbbell",
        ("shoulders",),
        ("back",),
    ),
    Exercise(
        "dumbbell_y_raise", "哑铃 Y 字举", "per_dumbbell", ("shoulders",), ("back",)
    ),
    Exercise(
        "cable_face_pull", "绳索面拉", "stack_weight", ("shoulders",), ("back", "arms")
    ),
    Exercise("machine_crunch", "器械卷腹", "stack_weight", ("core",)),
    Exercise("lat_pulldown", "高位下拉", "stack_weight", ("back",), ("arms",)),
    Exercise("reverse_lat_pulldown", "反手下拉", "stack_weight", ("back",), ("arms",)),
    Exercise(
        "seated_machine_row",
        "坐姿器械拉背",
        "stack_weight",
        ("back",),
        ("arms", "shoulders"),
    ),
    Exercise(
        "seated_cable_row", "坐姿划船", "stack_weight", ("back",), ("arms", "shoulders")
    ),
    Exercise(
        "incline_barbell_bench_press",
        "上斜杠铃卧推",
        "barbell_total",
        ("chest",),
        ("shoulders", "arms"),
    ),
    Exercise("pec_deck_fly", "坐姿夹胸", "stack_weight", ("chest",), ("shoulders",)),
    Exercise("cable_triceps_pushdown", "三头下压", "stack_weight", ("arms",)),
    Exercise("lying_leg_raise_crunch", "抬腿卷腹", "added_to_bodyweight", ("core",)),
)

BY_ID = {exercise.id: exercise for exercise in EXERCISES}


def exercise_name(exercise_id: str) -> str:
    """未知 id（后端比本地动作库新）不猜名称，原样返回 id。"""
    exercise = BY_ID.get(exercise_id)
    return exercise.name if exercise else exercise_id
