"use client";

import { IS_PREVIEW, storageKey } from "@/lib/preview";
import { demoCall } from "./demo";

/**
 * الاتصال بقاعدة الدعوات عبر دوال RPC فقط.
 * - العنوان والمفتاح العام (publishable/anon) يُحقنان وقت البناء. لا يوضع هنا أي مفتاح سري.
 * - دون إعداد: نسخة المعاينة تعمل ببيانات وهمية داخل المتصفح، والموقع الرسمي يعرض أن الخدمة غير متاحة.
 */
const URL_BASE = (process.env.NEXT_PUBLIC_SUPABASE_URL || "").replace(/\/+$/, "");
const PUBLIC_KEY = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY || "";

export const IS_CONFIGURED = Boolean(URL_BASE && PUBLIC_KEY);
export const IS_DEMO = !IS_CONFIGURED && IS_PREVIEW;

/** جلسة الإدارة في sessionStorage بمفتاح مستقل لكل موقع، وتنتهي بإغلاق التبويب. */
const SESSION_KEY = storageKey("MIRAS_ADMIN_SESSION");

interface Session {
  access_token: string;
  refresh_token: string;
  expires_at: number;
}

export type ApiResult = Record<string, unknown> & { ok?: boolean; code?: string };

export class ApiError extends Error {
  constructor(public code: "network" | "auth" | "denied" | "server" | "unconfigured" | "credentials") {
    super(code);
  }
}

function readSession(): Session | null {
  try {
    const s = JSON.parse(window.sessionStorage.getItem(SESSION_KEY) || "null");
    return s && s.access_token && s.refresh_token ? s : null;
  } catch {
    return null;
  }
}

function writeSession(s: Session | null) {
  if (s) window.sessionStorage.setItem(SESSION_KEY, JSON.stringify(s));
  else window.sessionStorage.removeItem(SESSION_KEY);
}

async function post(path: string, body: unknown, bearer?: string): Promise<Response> {
  if (!IS_CONFIGURED) throw new ApiError("unconfigured");
  try {
    return await fetch(`${URL_BASE}${path}`, {
      method: "POST",
      headers: {
        apikey: PUBLIC_KEY,
        "Content-Type": "application/json",
        ...(bearer ? { Authorization: `Bearer ${bearer}` } : {}),
      },
      body: JSON.stringify(body),
      cache: "no-store",
      referrerPolicy: "no-referrer",
    });
  } catch {
    throw new ApiError("network");
  }
}

async function storeTokens(res: Response): Promise<Session> {
  const t = await res.json();
  const session: Session = {
    access_token: t.access_token,
    refresh_token: t.refresh_token,
    expires_at: Date.now() + Number(t.expires_in || 3600) * 1000,
  };
  writeSession(session);
  return session;
}

let refreshing: Promise<Session> | null = null;

/** تجديد واحد مشترك: رمز التجديد يُستخدم مرة واحدة، فلا يصح إرساله مرتين معًا. */
function refresh(session: Session): Promise<Session> {
  refreshing ??= (async () => {
    const res = await post("/auth/v1/token?grant_type=refresh_token", { refresh_token: session.refresh_token });
    if (res.status >= 500) throw new ApiError("server");
    if (!res.ok) {
      writeSession(null);
      throw new ApiError("auth");
    }
    return storeTokens(res);
  })().finally(() => {
    refreshing = null;
  });
  return refreshing;
}

export const hasSession = () => IS_DEMO || Boolean(readSession());

export async function signIn(email: string, password: string): Promise<void> {
  const res = await post("/auth/v1/token?grant_type=password", { email, password });
  if (res.status >= 500 || res.status === 429) throw new ApiError("server");
  if (!res.ok) throw new ApiError("credentials");
  await storeTokens(res);
}

export async function signOut(): Promise<void> {
  const session = readSession();
  writeSession(null);
  if (session) await post("/auth/v1/logout?scope=local", {}, session.access_token).catch(() => undefined);
}

async function rpc(name: string, args: object, bearer?: string): Promise<Response> {
  return post(`/rest/v1/rpc/${name}`, args, bearer);
}

/** دالة عامة لصفحة المدعو. */
export async function guestCall<T = ApiResult>(name: string, args: object): Promise<T> {
  if (IS_DEMO) return demoCall(name, args) as T;
  const res = await rpc(name, args);
  if (!res.ok) throw new ApiError("server");
  return res.json();
}

/** دالة إدارية: تُرسل جلسة المستخدم، والخادم وحده يقرر الصلاحية. */
export async function adminCall<T = ApiResult>(name: string, args: object = {}): Promise<T> {
  if (IS_DEMO) return demoCall(name, args) as T;
  let session = readSession();
  if (!session) throw new ApiError("auth");
  if (session.expires_at - Date.now() < 60_000) session = await refresh(session);
  let res = await rpc(name, args, session.access_token);
  if (res.status === 401) {
    session = await refresh(session);
    res = await rpc(name, args, session.access_token);
  }
  if (res.status === 401) throw new ApiError("auth");
  if (res.status === 403) throw new ApiError("denied");
  if (!res.ok) throw new ApiError("server");
  return res.json();
}

export function errorText(e: unknown): string {
  switch (e instanceof ApiError ? e.code : "server") {
    case "network":
      return "تعذر الاتصال. تحققي من الإنترنت وحاولي مرة أخرى.";
    case "auth":
      return "انتهت الجلسة. سجلي الدخول من جديد.";
    case "denied":
      return "حسابك لا يملك صلاحية هذا الإجراء.";
    case "credentials":
      return "البريد أو كلمة المرور غير صحيحة.";
    case "unconfigured":
      return "الخدمة غير متاحة الآن.";
    default:
      return "حدث خطأ غير متوقع. حاولي مرة أخرى.";
  }
}
