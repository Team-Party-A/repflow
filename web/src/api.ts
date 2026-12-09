import type { Workout } from "./stats.ts";

export interface Session {
  username: string;
  access_token: string;
  expires_at: string;
}

interface WorkoutPage {
  items: Workout[];
  next_cursor: string | null;
}

export class RequestError extends Error {
  constructor(readonly status: number) {
    super("RepFlow API request failed");
  }
}

async function request(
  path: string,
  options: RequestInit = {},
  session?: Session,
) {
  const headers = new Headers(options.headers);
  if (session) headers.set("Authorization", "Bearer " + session.access_token);
  const deadline = AbortSignal.timeout(12000);
  const response = await fetch("/api/v1" + path, {
    ...options,
    headers,
    signal: options.signal
      ? AbortSignal.any([options.signal, deadline])
      : deadline,
    cache: "no-store",
    redirect: "error",
    credentials: "omit",
  });
  if (!response.ok) throw new RequestError(response.status);
  return response;
}

export async function logIn(
  username: string,
  password: string,
): Promise<Session> {
  const response = await request("/auth/login", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ username, password }),
  });
  return response.json();
}

export async function logOut(session: Session) {
  await request("/auth/logout", { method: "POST" }, session);
}

export async function loadWorkouts(session: Session, signal: AbortSignal) {
  const workouts = new Map<string, Workout>();
  const seenCursors = new Set<string>();
  let cursor: string | null = null;
  do {
    const query = new URLSearchParams();
    if (cursor) query.set("cursor", cursor);
    const response = await request("/workouts?" + query, { signal }, session);
    const page: WorkoutPage = await response.json();
    if (
      !Array.isArray(page.items) ||
      (page.next_cursor !== null && typeof page.next_cursor !== "string")
    ) {
      throw new Error("Invalid workout page");
    }
    for (const workout of page.items) {
      const previous = workouts.get(workout.workout_id);
      if (!previous || previous.revision < workout.revision) {
        workouts.set(workout.workout_id, workout);
      }
    }
    cursor = page.next_cursor;
    if (cursor !== null) {
      if (!cursor || seenCursors.has(cursor))
        throw new Error("Invalid workout cursor");
      seenCursors.add(cursor);
    }
  } while (cursor !== null);
  return Array.from(workouts.values());
}
