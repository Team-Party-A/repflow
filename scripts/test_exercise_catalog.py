"""从实际的 Apple 动作清单检查后端白名单；两端任意一侧变化都执行。"""

import re
import unittest
from pathlib import Path

from backend.app.exercise_catalog import EXERCISE_IDS

ROOT = Path(__file__).resolve().parents[1]


class ExerciseCatalogTests(unittest.TestCase):
    def test_backend_accepts_exactly_the_apple_catalog(self):
        source = (ROOT / "apps/apple/Shared/Exercise.swift").read_text(encoding="utf-8")
        entries = re.findall(r"(?:\bExercise|\.init)\s*\(\s*id\s*:", source)
        apple_ids = re.findall(
            r'(?:\bExercise|\.init)\s*\(\s*id\s*:\s*"([^"]+)"', source
        )
        self.assertEqual(len(apple_ids), len(entries), "每个动作需要可识别的稳定 ID")
        self.assertIn("barbell_overhead_press", apple_ids)
        self.assertEqual(len(apple_ids), len(set(apple_ids)), "动作 ID 必须唯一")
        self.assertSetEqual(set(apple_ids), EXERCISE_IDS)
