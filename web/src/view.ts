import {
  exerciseFor,
  exerciseName,
  muscleLabels,
  type Muscle,
} from "./catalog.ts";
import {
  muscleCounts,
  summarize,
  weeklyCounts,
  type Filters,
  type Workout,
} from "./stats.ts";

const number = new Intl.NumberFormat("zh-CN", { maximumFractionDigits: 3 });
const dateTime = new Intl.DateTimeFormat("zh-CN", {
  year: "numeric",
  month: "2-digit",
  day: "2-digit",
  hour: "2-digit",
  minute: "2-digit",
  hourCycle: "h23",
});
const monthDay = new Intl.DateTimeFormat("zh-CN", {
  month: "numeric",
  day: "numeric",
});

export function escapeHtml(value: string) {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

export const brand =
  '<div class="brand"><span class="brand-mark" aria-hidden="true"></span>RepFlow</div>';

function formatDuration(workout: Workout) {
  const end = workout.ended_at && Date.parse(workout.ended_at);
  const seconds = end
    ? Math.floor((end - Date.parse(workout.started_at)) / 1000)
    : 0;
  if (seconds <= 0) return "—";
  const minutes = Math.floor(seconds / 60);
  return minutes === 0 ? seconds + " 秒" : minutes + " 分钟";
}

export function filterForm(filters: Filters, workouts: Workout[]) {
  const ids = new Set(
    workouts.flatMap((workout) => workout.sets.map((set) => set.exercise_id)),
  );
  if (filters.exercise) ids.add(filters.exercise);
  const options = [...ids]
    .sort((left, right) =>
      exerciseName(left).localeCompare(exerciseName(right), "zh-CN"),
    )
    .map(
      (id) =>
        '<option value="' +
        escapeHtml(id) +
        '"' +
        (id === filters.exercise ? " selected" : "") +
        ">" +
        escapeHtml(exerciseName(id)) +
        "</option>",
    );
  return (
    '<form id="filters" class="filters" aria-label="筛选训练记录">' +
    '<label>开始日期<input name="from" type="date" value="' +
    escapeHtml(filters.from) +
    '"></label>' +
    '<label>结束日期<input name="through" type="date" value="' +
    escapeHtml(filters.through) +
    '"></label>' +
    '<label><span id="exercise-label">动作</span><select name="exercise" aria-labelledby="exercise-label"><option value="">全部动作</option>' +
    options.join("") +
    '</select></label><div class="filter-actions"><button class="button primary">应用筛选</button>' +
    '<button class="button quiet" id="clear" type="button">清除</button></div>' +
    '<p class="field-error" id="filter-error" role="alert" hidden></p></form>'
  );
}

export function overview(workouts: Workout[], filters: Filters) {
  const totals = summarize(workouts);
  return (
    '<section class="overview" aria-labelledby="overview-title">' +
    '<h2 id="overview-title">训练汇总</h2>' +
    '<dl class="metrics">' +
    metric("训练次数", totals.workouts, "次") +
    metric("训练组数", totals.sets, "组") +
    metric("动作总次数", totals.reps, "次") +
    metric("总重量", totals.volumeGrams / 1000, "kg") +
    '</dl><p class="hint">总重量按各组重量 × 最终次数计算。</p></section>' +
    chartSection(workouts, filters)
  );
}

function metric(label: string, value: number, unit: string) {
  return (
    "<div><dt>" +
    label +
    "</dt><dd>" +
    number.format(value) +
    " <span>" +
    unit +
    "</span></dd></div>"
  );
}

function chartSection(workouts: Workout[], filters: Filters) {
  const weeks = weeklyCounts(workouts, filters.through, new Date());
  const max = Math.max(1, ...weeks.map((week) => week.count));
  const step = Math.max(1, Math.ceil(max / 3));
  const ceiling = step * 3;
  const weeklyBars = weeks
    .map((week, index) => {
      const label = monthDay.format(week.start);
      return (
        '<li title="' +
        label +
        " 起 · " +
        week.count +
        ' 次训练">' +
        '<span class="sr-only">' +
        label +
        " 起 · " +
        week.count +
        " 次训练</span>" +
        '<span aria-hidden="true" class="week-bar' +
        (week.count ? "" : " zero") +
        '" style="--share:' +
        (week.count / ceiling) * 100 +
        '%"></span>' +
        '<span aria-hidden="true" class="week-date' +
        (index % 3 === 2 ? " anchor-date" : "") +
        '">' +
        label +
        "</span></li>"
      );
    })
    .join("");
  const counts = muscleCounts(workouts);
  const muscleMax = Math.max(1, ...Object.values(counts));
  const muscleRows = (Object.keys(muscleLabels) as Muscle[])
    .map(
      (muscle) =>
        '<li><span class="muscle-name">' +
        muscleLabels[muscle] +
        "</span>" +
        '<span class="muscle-track" aria-hidden="true"><span style="--share:' +
        (counts[muscle] / muscleMax) * 100 +
        '%"></span></span>' +
        '<span class="muscle-value">' +
        number.format(counts[muscle]) +
        "</span></li>",
    )
    .join("");
  return (
    '<div class="charts"><section class="chart" aria-labelledby="weekly-title">' +
    '<div class="chart-heading"><h2 id="weekly-title">每周训练</h2><p>近 12 周 · 周一起算</p></div>' +
    '<div class="weekly-plot"><div class="axis" aria-hidden="true"><span>' +
    ceiling +
    "</span><span>" +
    step * 2 +
    "</span><span>" +
    step +
    '</span><span>0</span></div><ol class="weeks" aria-label="每周训练次数">' +
    weeklyBars +
    "</ol></div></section>" +
    '<section class="chart" aria-labelledby="muscle-title"><div class="chart-heading">' +
    '<h2 id="muscle-title">肌群分布</h2><p>按动作次数加权</p></div>' +
    '<ul class="muscles">' +
    muscleRows +
    '</ul><p class="hint">主肌群计全量，次肌群计一半。</p></section></div>'
  );
}

function workoutName(workout: Workout) {
  return [...new Set(workout.sets.map((set) => set.exercise_id))]
    .map(exerciseName)
    .join("、");
}

export function workoutList(workouts: Workout[]) {
  const rows = workouts
    .map((workout, index) => {
      const totals = summarize([workout]);
      return (
        '<li><button class="record" type="button" data-workout="' +
        index +
        '">' +
        '<strong class="record-name">' +
        escapeHtml(workoutName(workout)) +
        "</strong>" +
        '<time datetime="' +
        escapeHtml(workout.started_at) +
        '">' +
        dateTime.format(new Date(workout.started_at)) +
        "</time>" +
        '<span class="duration">' +
        formatDuration(workout) +
        "</span>" +
        '<span class="record-number">' +
        number.format(totals.sets) +
        " 组</span>" +
        '<span class="record-number">' +
        number.format(totals.reps) +
        " 次</span>" +
        '<span class="row-arrow" aria-hidden="true">›</span></button></li>'
      );
    })
    .join("");
  return (
    '<section class="log" aria-labelledby="log-title"><div class="log-heading">' +
    '<h2 id="log-title">已同步记录</h2><span>' +
    number.format(workouts.length) +
    " 次训练</span></div>" +
    '<div class="record-head" aria-hidden="true"><span>动作</span><span>开始时间</span>' +
    "<span>时长</span><span>组数</span><span>次数</span><span></span></div>" +
    '<ul class="records">' +
    rows +
    "</ul></section>"
  );
}

export function detail(workout: Workout, filtered: boolean) {
  const groups = workout.sets
    .map((set) => {
      const exercise = exerciseFor(set.exercise_id);
      const weight =
        set.weight_grams === null
          ? "重量未填写"
          : number.format(set.weight_grams / 1000) +
            " kg" +
            (exercise ? " · " + exercise.load : "");
      const source =
        set.record_source === "manual"
          ? "手动记录"
          : set.final_rep_count !== set.estimated_rep_count
            ? "自动计次 · 已修正"
            : "自动计次";
      return (
        "<li><div><strong>" +
        escapeHtml(exerciseName(set.exercise_id)) +
        "</strong>" +
        '<span class="hint">' +
        weight +
        " · " +
        source +
        "</span></div>" +
        '<span class="set-reps">' +
        number.format(set.final_rep_count) +
        " 次</span></li>"
      );
    })
    .join("");
  return (
    '<div class="detail-head"><div><h2 id="detail-title">训练明细</h2><p>' +
    dateTime.format(new Date(workout.started_at)) +
    " · 时长 " +
    formatDuration(workout) +
    '</p></div><form method="dialog"><button type="submit" class="button quiet" autofocus>关闭</button></form></div>' +
    (filtered ? '<p class="hint">仅显示所选动作的训练组。</p>' : "") +
    '<ol class="set-list">' +
    groups +
    "</ol>"
  );
}
