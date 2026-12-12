import assert from "node:assert/strict";
import test from "node:test";
import { exerciseFor, exerciseName } from "./catalog.ts";
import {
  muscleCounts,
  selectWorkouts,
  summarize,
  weeklyCounts,
  type Workout,
  type WorkoutSet,
} from "./stats.ts";

function group(
  id: string,
  reps: number,
  exercise: string,
  weight: number | null,
): WorkoutSet {
  return {
    set_id: id,
    exercise_id: exercise,
    final_rep_count: reps,
    estimated_rep_count: null,
    weight_grams: weight,
    record_source: "manual",
  };
}

function training(id: string, startedAt: string, sets: WorkoutSet[]): Workout {
  return {
    workout_id: id,
    revision: 1,
    record_kind: "actual",
    started_at: startedAt,
    ended_at: null,
    sets,
  };
}

const curl = "dumbbell_curl";
const shoulder = "dumbbell_shoulder_press";
const first = training("older", "2026-12-05T16:00:00Z", [
  group("a", 8, curl, 10_000),
  group("b", 10, curl, null),
]);
const second = training("newer", "2026-12-06T16:00:00Z", [
  group("c", 12, shoulder, 5_000),
]);
const noFilters = { from: "", through: "", exercise: "" };

test("REQ-WEB-002 例 2：两次训练、三组、30 次", () => {
  const selected = selectWorkouts([first, second], noFilters);
  assert.deepEqual(
    selected.map((record) => record.workout_id),
    ["newer", "older"],
  );
  assert.deepEqual(summarize(selected), {
    workouts: 2,
    sets: 3,
    reps: 30,
    volumeGrams: 140_000,
  });
});

test("REQ-WEB-002 例 3：同步修正为 29 次，删除一组后重算为 20 次", () => {
  const corrected = {
    ...first,
    revision: 2,
    sets: [first.sets[0], { ...first.sets[1], final_rep_count: 9 }],
  };
  const afterDeletion = { ...corrected, revision: 3, sets: [first.sets[0]] };
  assert.equal(summarize([corrected, second]).reps, 29);
  assert.deepEqual(summarize([afterDeletion, second]), {
    workouts: 2,
    sets: 2,
    reps: 20,
    volumeGrams: 140_000,
  });
});

test("Asia/Shanghai：日期区间保留起始午夜，排除终止日次日午夜", () => {
  process.env.TZ = "Asia/Shanghai";
  const mixed = { ...first, sets: [...first.sets, second.sets[0]] };
  const selected = selectWorkouts([mixed, second], {
    from: "2026-12-06",
    through: "2026-12-06",
    exercise: curl,
  });
  assert.deepEqual(
    selected.map((record) => record.workout_id),
    ["older"],
  );
  assert.deepEqual(
    selected[0].sets.map((set) => set.set_id),
    ["a", "b"],
  );
  assert.equal(summarize(selected).reps, 18);
  assert.equal(mixed.sets.length, 3);
});

test("跨 23 小时夏令时日仍用下一天午夜作为右边界", () => {
  process.env.TZ = "America/Los_Angeles";
  const set = first.sets;
  const start = training("included", "2026-03-08T08:00:00Z", set);
  const end = training("excluded", "2026-03-09T07:00:00Z", set);
  const selected = selectWorkouts([start, end], {
    from: "2026-03-08",
    through: "2026-03-08",
    exercise: "",
  });
  assert.deepEqual(
    selected.map((record) => record.workout_id),
    ["included"],
  );
});

test("周一开始，连续 12 周中缺少训练的周为 0", () => {
  process.env.TZ = "Asia/Shanghai";
  const weeks = weeklyCounts([first, second], "2026-12-08", new Date(0));
  assert.equal(weeks.length, 12);
  assert.equal(weeks[11].start.toISOString(), "2026-12-06T16:00:00.000Z");
  assert.deepEqual(
    weeks.slice(-3).map((week) => week.count),
    [0, 1, 1],
  );
});

test("肌群与 App 一致：主肌群全计、次肌群半计，未知动作不猜测", () => {
  const unknown = training("future", second.started_at, [
    group("d", 12, "constructor", 0),
  ]);
  assert.deepEqual(muscleCounts([first, second, unknown]), {
    chest: 0,
    back: 0,
    shoulders: 12,
    arms: 24,
    legs: 0,
    core: 0,
  });
  assert.match(exerciseName("constructor"), /未知动作/);
});

test("空筛选结果与徒手组重量按实际值计算", () => {
  const bodyweight = training("free", first.started_at, [
    group("e", 9, "push_up", 0),
  ]);
  const selected = selectWorkouts([first, bodyweight], {
    ...noFilters,
    exercise: "push_up",
  });
  assert.deepEqual(summarize(selected), {
    workouts: 1,
    sets: 1,
    reps: 9,
    volumeGrams: 0,
  });
  assert.deepEqual(
    selectWorkouts([first], { ...noFilters, exercise: "push_up" }),
    [],
  );
});

test("上半身器械动作保留不同标识和配重口径", () => {
  assert.equal(exerciseName("seated_machine_row"), "坐姿器械拉背");
  assert.equal(exerciseName("seated_cable_row"), "坐姿划船");
  assert.equal(exerciseFor("cable_triceps_pushdown")?.load, "器械标示配重");
  assert.equal(exerciseFor("incline_barbell_bench_press")?.load, "含杠总重");
});
