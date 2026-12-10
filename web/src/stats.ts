import { exerciseFor, muscleLabels, type Muscle } from "./catalog.ts";

export interface WorkoutSet {
  set_id: string;
  exercise_id: string;
  final_rep_count: number;
  estimated_rep_count: number | null;
  weight_grams: number | null;
  record_source: "automatic" | "manual";
}

export interface Workout {
  workout_id: string;
  revision: number;
  record_kind: "actual";
  started_at: string;
  ended_at: string | null;
  sets: WorkoutSet[];
}

export interface Filters {
  from: string;
  through: string;
  exercise: string;
}

function localMidnight(day: string) {
  return new Date(day + "T00:00:00");
}

function shiftDays(date: Date, days: number) {
  const shifted = new Date(date);
  shifted.setDate(shifted.getDate() + days);
  return shifted;
}

function weekStart(date: Date) {
  const midnight = new Date(date);
  midnight.setHours(0, 0, 0, 0);
  return shiftDays(midnight, -((midnight.getDay() + 6) % 7));
}

export function selectWorkouts(workouts: Workout[], filters: Filters) {
  const from = filters.from ? +localMidnight(filters.from) : -Infinity;
  // 日期控件的结束日包含全天；用次日的本地午夜做右开边界，兼容夏令时。
  const before = filters.through
    ? +shiftDays(localMidnight(filters.through), 1)
    : Infinity;
  return workouts
    .filter((workout) => {
      const started = Date.parse(workout.started_at);
      return (
        workout.record_kind === "actual" && started >= from && started < before
      );
    })
    .map((workout) =>
      filters.exercise
        ? {
            ...workout,
            sets: workout.sets.filter(
              (set) => set.exercise_id === filters.exercise,
            ),
          }
        : workout,
    )
    .filter((workout) => workout.sets.length > 0)
    .sort(
      (left, right) =>
        Date.parse(right.started_at) - Date.parse(left.started_at),
    );
}

export function summarize(workouts: Workout[]) {
  const sets = workouts.flatMap((workout) => workout.sets);
  return {
    workouts: workouts.length,
    sets: sets.length,
    reps: sets.reduce((total, set) => total + set.final_rep_count, 0),
    volumeGrams: sets.reduce(
      (total, set) => total + (set.weight_grams ?? 0) * set.final_rep_count,
      0,
    ),
  };
}

export function weeklyCounts(workouts: Workout[], through: string, now: Date) {
  const last = weekStart(through ? localMidnight(through) : now);
  const weeks = Array.from({ length: 12 }, (_, index) => ({
    start: shiftDays(last, 7 * (index - 11)),
    count: 0,
  }));
  const byWeek = new Map(weeks.map((week) => [+week.start, week]));
  for (const workout of workouts) {
    const week = byWeek.get(+weekStart(new Date(workout.started_at)));
    if (week) week.count += 1;
  }
  return weeks;
}

export function muscleCounts(workouts: Workout[]) {
  const counts = Object.fromEntries(
    Object.keys(muscleLabels).map((muscle) => [muscle, 0]),
  ) as Record<Muscle, number>;
  for (const set of workouts.flatMap((workout) => workout.sets)) {
    const exercise = exerciseFor(set.exercise_id);
    if (!exercise) continue;
    for (const muscle of exercise.primary)
      counts[muscle] += set.final_rep_count;
    for (const muscle of exercise.secondary)
      counts[muscle] += set.final_rep_count / 2;
  }
  return counts;
}
