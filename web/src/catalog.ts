// 动作名称、重量和肌群映射与 apps/apple/Shared/Exercise.swift 同步。
export const muscleLabels = {
  chest: "胸",
  back: "背",
  shoulders: "肩",
  arms: "手臂",
  legs: "腿",
  core: "核心",
} as const;

export type Muscle = keyof typeof muscleLabels;
type Exercise = {
  name: string;
  load: string;
  primary: Muscle[];
  secondary: Muscle[];
};
const catalog: Partial<Record<string, Exercise>> = {
  dumbbell_curl: {
    name: "哑铃弯举",
    load: "单只哑铃",
    primary: ["arms"],
    secondary: [],
  },
  dumbbell_shoulder_press: {
    name: "哑铃肩推",
    load: "单只哑铃",
    primary: ["shoulders"],
    secondary: ["arms"],
  },
  dumbbell_squat: {
    name: "持哑铃深蹲",
    load: "单只哑铃",
    primary: ["legs"],
    secondary: ["core"],
  },
  bench_press: {
    name: "杠铃卧推",
    load: "含杠总重",
    primary: ["chest"],
    secondary: ["shoulders", "arms"],
  },
  deadlift: {
    name: "硬拉",
    load: "含杠总重",
    primary: ["back", "legs"],
    secondary: ["core", "arms"],
  },
  pull_up: {
    name: "引体向上",
    load: "额外重量",
    primary: ["back"],
    secondary: ["arms", "shoulders"],
  },
  push_up: {
    name: "俯卧撑",
    load: "额外重量",
    primary: ["chest"],
    secondary: ["shoulders", "arms", "core"],
  },
  dumbbell_bench_press: {
    name: "哑铃卧推",
    load: "单只哑铃",
    primary: ["chest"],
    secondary: ["shoulders", "arms"],
  },
  dumbbell_fly: {
    name: "哑铃飞鸟",
    load: "单只哑铃",
    primary: ["chest"],
    secondary: ["shoulders"],
  },
  barbell_row: {
    name: "杠铃俯身划船",
    load: "含杠总重",
    primary: ["back"],
    secondary: ["arms", "shoulders"],
  },
  dumbbell_row: {
    name: "哑铃单臂划船",
    load: "单只哑铃",
    primary: ["back"],
    secondary: ["arms"],
  },
  barbell_overhead_press: {
    name: "杠铃推举",
    load: "含杠总重",
    primary: ["shoulders"],
    secondary: ["arms", "core"],
  },
  dumbbell_lateral_raise: {
    name: "哑铃侧平举",
    load: "单只哑铃",
    primary: ["shoulders"],
    secondary: [],
  },
  barbell_curl: {
    name: "杠铃弯举",
    load: "含杠总重",
    primary: ["arms"],
    secondary: [],
  },
  dumbbell_hammer_curl: {
    name: "哑铃锤式弯举",
    load: "单只哑铃",
    primary: ["arms"],
    secondary: [],
  },
  dumbbell_overhead_triceps_extension: {
    name: "哑铃颈后臂屈伸",
    load: "单只哑铃",
    primary: ["arms"],
    secondary: ["shoulders"],
  },
  dips: {
    name: "双杠臂屈伸",
    load: "额外重量",
    primary: ["arms", "chest"],
    secondary: ["shoulders"],
  },
  barbell_squat: {
    name: "杠铃深蹲",
    load: "含杠总重",
    primary: ["legs"],
    secondary: ["core", "back"],
  },
  romanian_deadlift: {
    name: "罗马尼亚硬拉",
    load: "含杠总重",
    primary: ["legs"],
    secondary: ["back", "core"],
  },
  dumbbell_lunge: {
    name: "哑铃箭步蹲",
    load: "单只哑铃",
    primary: ["legs"],
    secondary: ["core"],
  },
  hanging_leg_raise: {
    name: "悬垂举腿",
    load: "额外重量",
    primary: ["core"],
    secondary: ["arms"],
  },
  ab_rollout: {
    name: "腹轮滚出",
    load: "额外重量",
    primary: ["core"],
    secondary: ["shoulders"],
  },
  dumbbell_reverse_fly: {
    name: "俯身哑铃飞鸟",
    load: "单只哑铃",
    primary: ["shoulders"],
    secondary: ["back"],
  },
  dumbbell_y_raise: {
    name: "哑铃 Y 字举",
    load: "单只哑铃",
    primary: ["shoulders"],
    secondary: ["back"],
  },
  cable_face_pull: {
    name: "绳索面拉",
    load: "器械标示配重",
    primary: ["shoulders"],
    secondary: ["back", "arms"],
  },
  machine_crunch: {
    name: "器械卷腹",
    load: "器械标示配重",
    primary: ["core"],
    secondary: [],
  },
  lat_pulldown: {
    name: "高位下拉",
    load: "器械标示配重",
    primary: ["back"],
    secondary: ["arms"],
  },
  reverse_lat_pulldown: {
    name: "反手下拉",
    load: "器械标示配重",
    primary: ["back"],
    secondary: ["arms"],
  },
  seated_machine_row: {
    name: "坐姿器械拉背",
    load: "器械标示配重",
    primary: ["back"],
    secondary: ["arms", "shoulders"],
  },
  seated_cable_row: {
    name: "坐姿划船",
    load: "器械标示配重",
    primary: ["back"],
    secondary: ["arms", "shoulders"],
  },
  incline_barbell_bench_press: {
    name: "上斜杠铃卧推",
    load: "含杠总重",
    primary: ["chest"],
    secondary: ["shoulders", "arms"],
  },
  pec_deck_fly: {
    name: "坐姿夹胸",
    load: "器械标示配重",
    primary: ["chest"],
    secondary: ["shoulders"],
  },
  cable_triceps_pushdown: {
    name: "三头下压",
    load: "器械标示配重",
    primary: ["arms"],
    secondary: [],
  },
  lying_leg_raise_crunch: {
    name: "抬腿卷腹",
    load: "额外重量",
    primary: ["core"],
    secondary: [],
  },
};

export function exerciseFor(id: string) {
  return Object.hasOwn(catalog, id) ? catalog[id] : undefined;
}

export function exerciseName(id: string) {
  return exerciseFor(id)?.name ?? "未知动作 · " + id;
}
