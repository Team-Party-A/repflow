import "./style.css";
import {
  loadWorkouts,
  logIn,
  logOut,
  RequestError,
  type Session,
} from "./api.ts";
import { selectWorkouts, type Filters, type Workout } from "./stats.ts";
import {
  brand,
  detail,
  escapeHtml,
  filterForm,
  overview,
  workoutList,
} from "./view.ts";

type History =
  | { state: "loading" }
  | { state: "error" }
  | { state: "ready"; workouts: Workout[] };

const root = document.querySelector<HTMLDivElement>("#app")!;
const sessionKey = "repflow.web.session";
const emptyFilters: Filters = { from: "", through: "", exercise: "" };
let session: Session | null = restoreSession();
let filters = emptyFilters;
let history: History = { state: "loading" };
let load: AbortController | undefined;
let expirationTimer: number;

function restoreSession(): Session | null {
  try {
    const value = sessionStorage.getItem(sessionKey);
    if (value === null) return null;
    const saved: Session = JSON.parse(value);
    if (
      typeof saved.access_token === "string" &&
      saved.access_token &&
      typeof saved.username === "string" &&
      Date.parse(saved.expires_at) > Date.now()
    ) {
      return saved;
    }
    sessionStorage.removeItem(sessionKey);
  } catch {
    // 某些浏览器禁用存储，会话仍可在当前页面使用。
  }
  return null;
}

function persistSession(value: Session | null) {
  try {
    if (value) sessionStorage.setItem(sessionKey, JSON.stringify(value));
    else sessionStorage.removeItem(sessionKey);
  } catch {
    // 存储不可用时保留当前页的内存会话。
  }
}

function scheduleExpiration() {
  window.clearTimeout(expirationTimer);
  if (!session) return;
  const remaining = Date.parse(session.expires_at) - Date.now();
  if (remaining > 0) {
    expirationTimer = window.setTimeout(
      scheduleExpiration,
      Math.min(remaining, 2_147_483_647),
    );
  } else {
    clearSession("登录已失效，请重新登录。");
  }
}

function showLogin(message = "") {
  root.innerHTML =
    '<div class="login-shell"><header>' +
    brand +
    "</header>" +
    '<main class="login-content"><h1>登录训练看板</h1><p>查看已同步的训练记录与趋势。</p>' +
    '<form id="login"><label>用户名<input name="username" required autocomplete="username" autocapitalize="none" spellcheck="false"></label>' +
    '<label>密码<input name="password" type="password" required autocomplete="current-password"></label>' +
    '<p class="field-error" id="login-error" role="alert"' +
    (message ? "" : " hidden") +
    ">" +
    escapeHtml(message) +
    '</p><button class="button primary" type="submit">登录</button></form>' +
    '<p class="hint">首次使用，请先在 iPhone App 注册。</p></main></div>';
  const form = root.querySelector<HTMLFormElement>("#login")!;
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    const fields = new FormData(form);
    const action = form.querySelector<HTMLButtonElement>("button")!;
    const errorLabel =
      form.querySelector<HTMLParagraphElement>("#login-error")!;
    errorLabel.hidden = true;
    action.textContent = "登录中…";
    action.disabled = true;
    try {
      const result = await logIn(
        String(fields.get("username")),
        String(fields.get("password")),
      );
      if (
        !result.access_token ||
        !(Date.parse(result.expires_at) > Date.now())
      ) {
        throw new Error("Invalid login response");
      }
      session = result;
      persistSession(result);
      scheduleExpiration();
      void refresh();
    } catch (error) {
      errorLabel.textContent =
        error instanceof RequestError &&
        (error.status === 401 || error.status === 422)
          ? "用户名或密码有误，请检查后重试。"
          : "暂时无法登录，请检查网络连接后重试。";
      errorLabel.hidden = false;
      action.textContent = "登录";
      action.disabled = false;
    }
  });
}

function clearSession(message = "") {
  load?.abort();
  load = undefined;
  window.clearTimeout(expirationTimer);
  session = null;
  persistSession(null);
  filters = emptyFilters;
  history = { state: "loading" };
  showLogin(message);
}

async function refresh(restoreFocus = false) {
  if (!session) return;
  const current = session;
  load?.abort();
  const controller = new AbortController();
  load = controller;
  history = { state: "loading" };
  showDashboard();
  try {
    const workouts = await loadWorkouts(current, controller.signal);
    if (load !== controller || session !== current) return;
    history = { state: "ready", workouts };
  } catch (error) {
    if (load !== controller || session !== current) return;
    if (error instanceof RequestError && error.status === 401) {
      clearSession("登录已失效，请重新登录。");
      return;
    }
    history = { state: "error" };
  }
  showDashboard();
  // 当键盘用户的刷新按钮被加载状态替换时，把焦点送回同一位置。
  if (restoreFocus)
    root
      .querySelector<HTMLButtonElement>("#refresh")
      ?.focus({ preventScroll: true });
}

function dashboardContent(matched: Workout[], filtered: boolean) {
  switch (history.state) {
    case "loading":
      return '<section class="notice" role="status"><h2>正在加载训练记录…</h2></section>';
    case "error":
      return (
        '<section class="notice error"><h2>训练记录暂时无法加载</h2>' +
        '<p role="alert">请检查网络连接后重试。</p>' +
        '<button id="retry" class="button primary" type="button">重试</button></section>'
      );
    case "ready":
      if (matched.length > 0)
        return overview(matched, filters) + workoutList(matched);
      return (
        '<section class="notice"><h2>' +
        (filtered ? "没有符合筛选的训练" : "还没有已同步记录") +
        "</h2><p>" +
        (filtered
          ? "可以调整日期或动作筛选。"
          : "在 iPhone 同步训练后，点击刷新查看。") +
        "</p></section>"
      );
  }
}

function showDashboard() {
  if (!session) return;
  const all = history.state === "ready" ? history.workouts : [];
  const matched = selectWorkouts(all, filters);
  const filtered = Boolean(filters.from || filters.through || filters.exercise);
  // 即使请求失败，当前筛选也仍可调整；失败时不会渲染之前的训练。
  root.innerHTML =
    '<div class="shell"><aside class="sidebar">' +
    brand +
    '<nav aria-label="主导航"><a href="#dashboard" aria-current="page">训练看板</a></nav>' +
    '<div class="account"><span title="' +
    escapeHtml(session.username) +
    '">' +
    escapeHtml(session.username) +
    '</span><button id="logout" class="button quiet">退出登录</button></div></aside>' +
    '<main id="dashboard" tabindex="-1"><header class="heading"><div><h1>训练看板</h1>' +
    "<p>已同步记录 · " +
    escapeHtml(Intl.DateTimeFormat().resolvedOptions().timeZone) +
    "</p></div>" +
    '<button id="refresh" class="button outline" type="button"' +
    (history.state === "loading" ? " disabled" : "") +
    ">刷新</button></header>" +
    filterForm(filters, all) +
    dashboardContent(matched, filtered) +
    '<dialog id="detail" aria-labelledby="detail-title"></dialog></main></div>';

  root
    .querySelector("#refresh")
    ?.addEventListener("click", () => void refresh(true));
  root
    .querySelector("#retry")
    ?.addEventListener("click", () => void refresh(true));
  root.querySelector("#logout")?.addEventListener("click", () => {
    const previous = session;
    clearSession();
    if (previous) {
      // 按 API 契约，本地退出无需等待服务端撤销，也不保留凭据用于补发。
      void logOut(previous).catch((error) => {
        if (!(error instanceof RequestError && error.status === 401)) {
          console.warn("RepFlow: 本地已退出，未收到服务端注销确认。");
        }
      });
    }
  });
  const form = root.querySelector<HTMLFormElement>("#filters")!;
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    const fields = new FormData(form);
    const next = {
      from: String(fields.get("from")),
      through: String(fields.get("through")),
      exercise: String(fields.get("exercise")),
    };
    if (next.from && next.through && next.from > next.through) {
      const message =
        form.querySelector<HTMLParagraphElement>("#filter-error")!;
      message.textContent = "结束日期不能早于开始日期。";
      message.hidden = false;
      return;
    }
    filters = next;
    showDashboard();
    root.querySelector<HTMLButtonElement>("#filters .primary")?.focus();
  });
  root.querySelector("#clear")?.addEventListener("click", () => {
    filters = emptyFilters;
    showDashboard();
    root
      .querySelector<HTMLInputElement>('#filters input[name="from"]')
      ?.focus();
  });
  root.querySelectorAll<HTMLButtonElement>("[data-workout]").forEach((row) => {
    row.addEventListener("click", () => {
      const workout = matched[Number(row.dataset.workout)];
      const dialog = root.querySelector<HTMLDialogElement>("#detail")!;
      dialog.innerHTML = detail(workout, Boolean(filters.exercise));
      dialog.showModal();
    });
  });
}

if (session) {
  scheduleExpiration();
  void refresh();
} else {
  showLogin();
}

window.addEventListener("pageshow", scheduleExpiration);
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) scheduleExpiration();
});
