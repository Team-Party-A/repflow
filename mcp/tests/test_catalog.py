import ast
from pathlib import Path

from repflow_mcp.catalog import BY_ID, EXERCISES, MUSCLE_NAMES

BACKEND_CATALOG = Path(__file__).parents[2] / "backend" / "app" / "exercise_catalog.py"


def backend_exercise_ids() -> set[str]:
    tree = ast.parse(BACKEND_CATALOG.read_text(encoding="utf-8"))
    for node in tree.body:
        if isinstance(node, ast.Assign) and node.targets[0].id == "EXERCISE_IDS":
            return set(ast.literal_eval(node.value))
    raise AssertionError("backend/app/exercise_catalog.py 里找不到 EXERCISE_IDS")


def test_exercise_ids_match_backend():
    assert set(BY_ID) == backend_exercise_ids()
    assert len(EXERCISES) == len(BY_ID) == 34


def test_every_exercise_has_valid_muscles():
    for exercise in EXERCISES:
        assert 1 <= len(exercise.primary) <= 2
        assert set(exercise.primary + exercise.secondary) <= set(MUSCLE_NAMES)
