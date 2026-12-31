"use client";

import "./invitation.css";
import { type FormEvent, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { adminCall, ApiError, type ApiResult, errorText, hasSession, IS_DEMO, signIn, signOut } from "@/lib/invitation/api";
import { INVITE_IMAGE } from "@/lib/invitation/cards";
import {
  cleanPhone, DEFAULT_TEMPLATE, fillTemplate, guestLink, hideLink, NAME_MAX, normalizePhone, phoneProblem,
  SEASON_EVENT_ID, stampLabel, toTemplate,
} from "@/lib/invitation/content";
import type { AdminEvent, InvitationRow } from "@/lib/invitation/types";
import { IS_PREVIEW } from "@/lib/preview";
import { APP_VERSION } from "@/lib/version";
import Icon from "./Icon";
import SessionsTab from "./SessionsTab";
import TimeField, { fromParts, toParts } from "./TimeField";

/** قائمة «تجربة الرحلة» تدخل في بناء موقع التجربة وحده. الشرط مكتوب هنا مباشرة ليحذفه البناء الرسمي مع ملفه. */
const TrialJourney: typeof import("./TrialJourney").default | null =
  process.env.NEXT_PUBLIC_MIRAS_PREVIEW === "1" ? require("./TrialJourney").default : null;

const NAME_HINT = "[اسم المدعو]";
const LINK_HINT = "[رابط الدعوة]";
const PAGE = 200;

const CODES: Record<string, string> = {
  invalid_name: `اكتبي اسمًا من حرفين إلى ${NAME_MAX} حرفًا.`,
  invalid_phone: "رقم الجوال غير صحيح.",
  duplicate_active_phone: "الرقم مسجل لمدعو آخر.",
  cannot_cancel_checked_in_invitation: "لا يمكن حذف دعوة سُجّل حضور صاحبها.",
  invalid_checkin_window: "يجب أن يكون الانتهاء بعد التفعيل.",
  invalid_evaluation_window: "وقت الإغلاق يجب أن يكون بعد وقت الفتح.",
  message_contains_link: "احذفي الرابط المكتوب يدويًا من النص، فرابط كل مدعو يُضاف تلقائيًا.",
  message_too_long: "النص أطول من المسموح.",
  invitation_cancelled: "هذه الدعوة محذوفة.",
  not_found: "الدعوة غير موجودة.",
  confirm_replace_required: "لم تتغير البيانات المسجلة. أكدي الاستبدال أولًا.",
};

type Status = "لم ترسل" | "بانتظار الرد" | "تأكيد" | "حضر" | "اعتذار";
const STATUSES: Status[] = ["لم ترسل", "بانتظار الرد", "تأكيد", "حضر", "اعتذار"];
const statusOf = (r: InvitationRow): Status =>
  r.checked_in_at ? "حضر"
    : r.rsvp_status === "confirmed" ? "تأكيد"
      : r.rsvp_status === "declined" ? "اعتذار"
        : r.whatsapp_send_status === "sent" || r.email_send_status === "sent" ? "بانتظار الرد" : "لم ترسل";
const updatedAt = (r: InvitationRow) =>
  [r.created_at, r.rsvp_at, r.whatsapp_sent_at, r.email_sent_at, r.checked_in_at]
    .filter((v): v is string => Boolean(v))
    .sort((a, b) => Date.parse(b) - Date.parse(a))[0];

/** يستدعي دالة إدارية ويحوّل رد الرفض إلى خطأ برسالة مفهومة. */
class Refused extends Error {}
async function call(name: string, args: object): Promise<ApiResult> {
  const r = await adminCall(name, args);
  if (r.ok === false) throw new Refused(CODES[r.code || ""] || "لم يُنفّذ الإجراء. حدّثي الصفحة وحاولي مرة أخرى.");
  return r;
}
const explain = (e: unknown) => (e instanceof Refused ? e.message : errorText(e));

async function copyText(text: string) {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    return false;
  }
}

function SignIn({ onDone, notice }: { onDone: () => void; notice: string }) {
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState(notice);
  const [busy, setBusy] = useState(false);
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (!email.trim() || !password) return setError("اكتبي البريد وكلمة المرور.");
    setBusy(true);
    setError("");
    try {
      await signIn(email.trim(), password);
      onDone();
    } catch (err) {
      setPassword("");
      setError(errorText(err));
      setBusy(false);
    }
  };
  return (
    <main className="gate">
      <h1>إدارة الدعوات</h1>
      <p className="n">الدخول لفريق الإدارة فقط.</p>
      <form onSubmit={submit} noValidate>
        <label htmlFor="ae">البريد الإلكتروني</label>
        <input id="ae" type="email" dir="ltr" autoComplete="username" style={{ textAlign: "right" }} value={email} onChange={(e) => setEmail(e.target.value)} />
        <label htmlFor="ap">كلمة المرور</label>
        <input id="ap" type="password" dir="ltr" autoComplete="current-password" style={{ textAlign: "right" }} value={password} onChange={(e) => setPassword(e.target.value)} />
        <button type="submit" disabled={busy}>{busy ? "جارٍ الدخول…" : "دخول"}</button>
        <p className="er" aria-live="polite" style={{ marginTop: 10 }}>{error}</p>
      </form>
    </main>
  );
}

interface Target {
  id: number;
  name: string;
  phone: string;
  email: string;
  link: string;
}

/** رقم مسجل من قبل: ما كُتب الآن لا يُحفظ إلا بضغط زر الاستبدال. */
interface Duplicate {
  row: InvitationRow;
  /** الاسم والبريد الجديدان، أو null لما لم يتغير. */
  name: string | null;
  email: string | null;
  draft: string | null;
}


function QrWindow({ event, onSaved }: { event: AdminEvent; onSaved: () => Promise<void> }) {
  const [opens, setOpens] = useState(() => toParts(event.checkin_opens_at));
  const [closes, setCloses] = useState(() => toParts(event.checkin_closes_at));
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  const save = async (e: FormEvent) => {
    e.preventDefault();
    const from = fromParts(opens), to = fromParts(closes);
    if (from.error) return setNote(`وقت التفعيل: ${from.error}`);
    if (to.error) return setNote(`وقت الانتهاء: ${to.error}`);
    if (!from.value || !to.value) return setNote("اختاري الوقتين.");
    if (to.value <= from.value) return setNote(CODES.invalid_checkin_window);
    setBusy(true);
    try {
      await call("admin_update_event_details", {
        p_event_id: event.id,
        p_checkin_opens_at: from.value,
        p_checkin_closes_at: to.value,
      });
      await onSaved();
      setNote("حُفظ الوقت، وتحدّث في بطاقات جميع المدعوين.");
    } catch (err) {
      setNote(explain(err));
    }
    setBusy(false);
  };
  return (
    <>
      <h1>وقت الباركود</h1>
      <p className="n">يُقبل باركود الدخول بين هذين الوقتين بتوقيت الرياض. رابط الدعوة لا يتأثر.</p>
      <form onSubmit={save}>
        <TimeField id="qo" label="يتفعّل" value={opens} onChange={setOpens} />
        <TimeField id="qc" label="ينتهي" value={closes} onChange={setCloses} />
        <button type="submit" disabled={busy}>حفظ الوقت</button>
        <p className="n" aria-live="polite" style={{ marginTop: 10 }}>{note}</p>
      </form>
    </>
  );
}

function EvaluationWindow({ event, onSaved }: { event: AdminEvent; onSaved: () => Promise<void> }) {
  const [opens, setOpens] = useState(() => toParts(event.evaluation_opens_at));
  const [closes, setCloses] = useState(() => toParts(event.evaluation_closes_at));
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  const save = async (e: FormEvent) => {
    e.preventDefault();
    const from = fromParts(opens), to = fromParts(closes);
    if (from.error) return setNote(`وقت الفتح: ${from.error}`);
    if (to.error) return setNote(`وقت الإغلاق: ${to.error}`);
    if (!from.value) return setNote("اختاري وقت الفتح.");
    if (to.value && to.value <= from.value) return setNote(CODES.invalid_evaluation_window);
    setBusy(true);
    try {
      await call("admin_set_evaluation_window", {
        p_event_id: event.id,
        p_opens_at: from.value,
        p_closes_at: to.value || null,
      });
      await onSaved();
      setNote("حُفظ الوقت، وتحدّث في رحلة جميع المدعوين.");
    } catch (err) {
      setNote(explain(err));
    }
    setBusy(false);
  };
  return (
    <>
      <h1 style={{ marginTop: 34 }}>وقت التقييم العام</h1>
      <p className="n">بتوقيت الرياض. اتركي الإغلاق فارغًا ليبقى التقييم مفتوحًا بعد اللقاء.</p>
      <form onSubmit={save}>
        <TimeField id="eo" label="يفتح" value={opens} onChange={setOpens} />
        <TimeField id="ec" label="يغلق" optional value={closes} onChange={setCloses} />
        <button type="submit" disabled={busy}>حفظ وقت التقييم</button>
        <p className="n" aria-live="polite" style={{ marginTop: 10 }}>{note}</p>
      </form>
    </>
  );
}

const TABS = ["إرسال دعوة", "المدعوون والردود", "الأوقات", "الجلسات"];

export default function AdminPage() {
  const [stage, setStage] = useState<"loading" | "login" | "ready" | "error">("loading");
  const [notice, setNotice] = useState("");
  const [event, setEvent] = useState<AdminEvent | null>(null);
  const [rows, setRows] = useState<InvitationRow[]>([]);
  const [tab, setTab] = useState(0);
  const [role, setRole] = useState("");
  /** المرسلة لا ترى ما يرفضه الخادم لها: الحذف ووقت الباركود والنص العام. */
  const canManage = role === "super_admin" || role === "event_manager";

  // نموذج الإرسال
  const [name, setName] = useState("");
  const [phone, setPhone] = useState("");
  const [email, setEmail] = useState("");
  const [errors, setErrors] = useState({ name: "", phone: "", email: "" });
  const [target, setTarget] = useState<Target | null>(null);
  const [text, setText] = useState("");
  const [status, setStatus] = useState("");
  const [busy, setBusy] = useState(false);
  const [editing, setEditing] = useState(false);
  const [duplicate, setDuplicate] = useState<Duplicate | null>(null);
  const textRef = useRef<HTMLTextAreaElement>(null);
  const messageRef = useRef<HTMLDivElement>(null);
  const wasEditing = useRef(false);
  /** آخر نص محفوظ للمدعو الحالي (بخانة الرابط)، لتجنب حفظ متكرر. */
  const savedMessage = useRef<string | null>(null);
  /** آخر دعوة فُتحت: مسح بريدها عمدًا يختلف عن ترك الخانة فارغة لرقم كُتب من جديد. */
  const lastOpened = useRef(0);

  // القائمة
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState("");
  const [listNote, setListNote] = useState("");
  const [confirming, setConfirming] = useState(0);

  const template = event?.whatsapp_template || DEFAULT_TEMPLATE;
  const shownName = target?.name || NAME_HINT;
  const shownLink = target?.link || LINK_HINT;
  const standard = fillTemplate(template, shownName, shownLink);
  const customised = text !== standard;

  /** خطأ الجلسة يعيد إلى شاشة الدخول، وغيره يظهر في مكانه. */
  const report = useCallback((e: unknown, show: (t: string) => void) => {
    if (e instanceof ApiError && e.code === "auth") {
      setNotice(errorText(e));
      setRows([]);
      setTarget(null);
      setDuplicate(null);
      setStage("login");
    } else show(explain(e));
  }, []);

  const loadRows = useCallback(async (eventId: number) => {
    const all: InvitationRow[] = [];
    for (let offset = 0; ; offset += PAGE) {
      const page = await adminCall<{ total: number; rows: InvitationRow[] }>("admin_list_invitations", {
        p_event_id: eventId, p_invitation_status: "active", p_limit: PAGE, p_offset: offset,
      });
      all.push(...page.rows);
      if (!page.rows.length || all.length >= page.total) break;
    }
    setRows(all);
    return all;
  }, []);

  const loadEvent = useCallback(async () => {
    const events = await adminCall<AdminEvent[]>("admin_list_events");
    const e = events.find((x) => x.season_event_id === SEASON_EVENT_ID) || null;
    setEvent(e);
    return e;
  }, []);

  const start = useCallback(async () => {
    if (!hasSession()) return setStage("login");
    setStage("loading");
    try {
      const me = await adminCall("admin_get_my_profile");
      const e = me.ok ? await loadEvent() : null;
      if (!e) {
        await signOut();
        setNotice("هذا الحساب غير مضاف إلى إدارة لقاء الخبرات.");
        return setStage("login");
      }
      await loadRows(e.id);
      setRole(String((me.admin as { role?: string } | undefined)?.role || ""));
      setTab(0);
      setText(fillTemplate(e.whatsapp_template || DEFAULT_TEMPLATE, NAME_HINT, LINK_HINT));
      setStage("ready");
    } catch (e) {
      report(e, (t) => { setNotice(t); setStage("error"); });
    }
  }, [loadEvent, loadRows, report]);

  useEffect(() => { start(); }, [start]);

  // الردود تصل من أجهزة المدعوين: نحدّث القائمة عند فتحها وكل نصف دقيقة أثناء عرضها
  useEffect(() => {
    if (stage !== "ready" || tab !== 1 || !event) return;
    const run = () => {
      if (document.visibilityState === "visible") loadRows(event.id).catch((e) => report(e, setListNote));
    };
    run();
    const id = window.setInterval(run, 30_000);
    document.addEventListener("visibilitychange", run);
    return () => {
      window.clearInterval(id);
      document.removeEventListener("visibilitychange", run);
    };
  }, [stage, tab, event, loadRows, report]);

  // إخفاء لوحة المفاتيح عند الضغط خارج الخانات
  useEffect(() => {
    const drop = (e: Event) => {
      const el = document.activeElement;
      if (!(e.target as Element).closest?.("input,textarea,select,label") && el instanceof HTMLElement && el.matches("input,textarea,select")) el.blur();
    };
    document.addEventListener("click", drop, true);
    return () => document.removeEventListener("click", drop, true);
  }, []);

  const openTarget = (t: Target, message: string | null) => {
    setTarget(t);
    lastOpened.current = t.id;
    savedMessage.current = message;
    setText(fillTemplate(message || template, t.name, t.link));
  };

  const reveal = async (id: number) => {
    const r = await call("admin_reveal_invitation_link", { p_invitation_id: id });
    return guestLink(String(r.invite_token));
  };

  /** يحفظ نص هذا المدعو إن تغيّر. يُخزّن بخانة الرابط لا بالرابط نفسه. */
  const saveMessage = async () => {
    if (!target) return;
    const next = customised ? hideLink(text, target.link) : null;
    if (next === savedMessage.current) return;
    const previous = savedMessage.current;
    savedMessage.current = next;
    try {
      await call("admin_save_invitation_message", { p_invitation_id: target.id, p_message: next });
      setRows((all) => all.map((r) => (r.id === target.id ? { ...r, message_text: next } : r)));
    } catch (e) {
      savedMessage.current = previous;
      report(e, setStatus);
    }
  };

  const fieldChanged = () => {
    setDuplicate(null);
    if (!target) return;
    setTarget(null);
    savedMessage.current = null;
    setText(fillTemplate(template, NAME_HINT, LINK_HINT));
    setStatus("تغيرت البيانات. اضغطي «تجهيز الدعوة» لتحديث الرسالة.");
  };

  const prepare = async (e: FormEvent) => {
    e.preventDefault();
    if (!event || busy) return;
    const n = name.trim();
    const p = normalizePhone(phone);
    const m = email.trim();
    const next = {
      name: n.length < 2 ? "اكتبي اسم المدعو." : "",
      phone: phoneProblem(phone),
      email: m && !/^\S+@\S+\.\S+$/.test(m) ? "البريد غير صحيح." : "",
    };
    setErrors(next);
    if (next.name || next.phone || next.email) return;
    setBusy(true);
    setStatus("");
    // نص كُتب قبل تجهيز الدعوة يصبح نص هذا المدعو
    const draft = !target && customised && text.trim() ? toTemplate(text, NAME_HINT, LINK_HINT) : null;
    try {
      const registered = async () => (await loadRows(event.id)).find((r) => r.phone_e164 === p);
      let old = rows.some((r) => r.phone_e164 === p) ? await registered() : undefined;
      let created: ApiResult = {};
      if (!old) {
        created = await adminCall("admin_create_invitation", {
          p_event_id: event.id, p_full_name: n, p_guest_category: "vip", p_phone: p, p_email: m || null,
        });
        if (created.code === "duplicate_active_phone") old = await registered();
        if (!old && !created?.ok) throw new Refused(CODES[created?.code || ""] || "لم تُجهز الدعوة. حاولي مرة أخرى.");
      }
      if (old) {
        if (target?.id === old.id) setStatus("الدعوة جاهزة. راجعي الرسالة ثم أرسليها.");
        else {
          const emailChanged = m !== (old.email || "") && (m !== "" || lastOpened.current === old.id);
          setDuplicate({ row: old, name: n === old.full_name ? null : n, email: emailChanged ? m : null, draft });
        }
        setBusy(false);
        return;
      } else {
        openTarget(
          { id: Number(created.invitation_id), name: n, phone: p, email: m, link: guestLink(String(created.invite_token)) },
          draft && fillTemplate(draft, n, "{الرابط}"),
        );
        savedMessage.current = null;
        setStatus("الدعوة جاهزة. راجعي الرسالة ثم أرسليها.");
      }
      if (window.innerWidth <= 760) messageRef.current?.scrollIntoView({ block: "start" });
      await loadRows(event.id);
    } catch (err) {
      report(err, setStatus);
    }
    setBusy(false);
  };

  /** يفتح دعوة الرقم المسجل: كما هي، أو بالبيانات الجديدة بعد تأكيد المرسلة. */
  const openDuplicate = async (replace: boolean) => {
    if (!duplicate || !event) return;
    const { row, draft } = duplicate;
    const n = (replace && duplicate.name) || row.full_name;
    const m = replace && duplicate.email !== null ? duplicate.email : row.email || "";
    setBusy(true);
    try {
      if (replace) await call("admin_update_invitation", { p_invitation_id: row.id, p_full_name: n, p_email: m, p_confirm_replace: true });
      const kept = row.message_text ? row.message_text.split(row.full_name).join(n) : draft && fillTemplate(draft, n, "{الرابط}");
      const link = await reveal(row.id);
      setName(n);
      setPhone(`+${row.phone_e164}`);
      setEmail(m);
      openTarget({ id: row.id, name: n, phone: row.phone_e164 || "", email: m, link }, kept);
      savedMessage.current = row.message_text;
      setDuplicate(null);
      setStatus(replace ? "حُدّثت البيانات، ورابط الدعوة لم يتغير." : "فُتحت الدعوة المسجلة كما هي.");
      if (window.innerWidth <= 760) messageRef.current?.scrollIntoView({ block: "start" });
      await loadRows(event.id);
    } catch (err) {
      report(err, setStatus);
    }
    setBusy(false);
  };

  const ready = () => {
    if (!target) setStatus("اكتبي البيانات ثم اضغطي «تجهيز الدعوة» أولًا.");
    else if (!text.trim()) textRef.current?.focus();
    else return true;
    return false;
  };

  const markSent = async (channel: "whatsapp" | "email") => {
    if (!target) return;
    const { id } = target;
    try {
      await call(channel === "whatsapp" ? "admin_mark_whatsapp_status" : "admin_mark_email_status", { p_invitation_id: id, p_status: "sent" });
      setRows((all) => all.map((r) => (r.id === id ? { ...r, [`${channel}_send_status`]: "sent", [`${channel}_sent_at`]: new Date().toISOString() } : r)));
    } catch (e) {
      report(e, setStatus);
    }
  };

  const saveTemplate = async (value: string, done: string) => {
    if (!event) return;
    setBusy(true);
    try {
      await call("admin_update_event_details", { p_event_id: event.id, p_whatsapp_template: value });
      if (target && savedMessage.current !== null) {
        await call("admin_save_invitation_message", { p_invitation_id: target.id, p_message: null });
        setRows((all) => all.map((r) => (r.id === target.id ? { ...r, message_text: null } : r)));
      }
      savedMessage.current = null;
      setEvent({ ...event, whatsapp_template: value || null });
      setText(fillTemplate(value || DEFAULT_TEMPLATE, shownName, shownLink));
      setStatus(done);
    } catch (e) {
      report(e, setStatus);
    }
    setBusy(false);
  };

  const openRow = async (r: InvitationRow) => {
    setListNote("");
    try {
      const link = await reveal(r.id);
      setName(r.full_name);
      setPhone(`+${r.phone_e164}`);
      setEmail(r.email || "");
      setErrors({ name: "", phone: "", email: "" });
      setDuplicate(null);
      openTarget({ id: r.id, name: r.full_name, phone: r.phone_e164 || "", email: r.email || "", link }, r.message_text);
      setStatus("");
      setTab(0);
      window.scrollTo(0, 0);
    } catch (e) {
      report(e, setListNote);
    }
  };

  /** النافذة تُفتح مع الضغطة نفسها حتى لا يمنعها المتصفح، ثم يوضع فيها الرابط. */
  const openGuestPage = async (link: () => Promise<string>, show: (t: string) => void) => {
    const w = window.open("", "_blank");
    if (w) w.opener = null;
    try {
      const url = await link();
      if (w) w.location.replace(url);
      else show("منع المتصفح فتح الصفحة. اسمحي بالنوافذ المنبثقة ثم حاولي مرة أخرى.");
    } catch (e) {
      w?.close();
      report(e, show);
    }
  };

  const remove = async (r: InvitationRow) => {
    if (confirming !== r.id) return setConfirming(r.id);
    setConfirming(0);
    try {
      await call("admin_cancel_invitation", { p_invitation_id: r.id, p_reason: "حذف من لوحة الإدارة" });
      setRows((all) => all.filter((x) => x.id !== r.id));
      if (target?.id === r.id) {
        setTarget(null);
        savedMessage.current = null;
        setName(""); setPhone(""); setEmail("");
        setText(fillTemplate(template, NAME_HINT, LINK_HINT));
        setStatus("");
      }
      setListNote("حُذفت الدعوة، ولم يعد رابطها يعمل.");
    } catch (e) {
      report(e, setListNote);
    }
  };

  const shown = useMemo(() => {
    const q = query.trim();
    const digits = cleanPhone(q).replace(/^(?:\+|00)?(?:966)?0?/, "");
    return rows.filter((r) =>
      (!filter || statusOf(r) === filter) &&
      (!q || r.full_name.includes(q) || (digits.length > 0 && (r.phone_e164 || "").slice(3).includes(digits))));
  }, [rows, query, filter]);

  const copyTable = async () => {
    const cell = (v: string) => {
      const c = v.replace(/[\t\r\n]+/g, " ");
      return /^[=+\-@]/.test(c) ? `'${c}` : c;
    };
    const table = [
      ["الاسم", "الجوال", "الحالة", "آخر تحديث", "ملاحظة", "بواسطة"],
      ...shown.map((r) => [r.full_name, r.phone_e164 || "", statusOf(r), stampLabel(updatedAt(r)), r.rsvp_note || "", r.created_by_name || ""]),
    ].map((r) => r.map(cell).join("\t")).join("\n");
    setListNote((await copyText(table)) ? "نُسخ الجدول. الصقيه في إكسل." : "تعذر النسخ التلقائي.");
  };

  const root = `mz${IS_PREVIEW ? " preview" : ""}`;
  const version = <p className="ver">مراس أثر الموسم | نون متحد، الإصدار {APP_VERSION}</p>;

  if (stage !== "ready" || !event) {
    return (
      <div className={root}>
        {stage === "login" ? (
          <SignIn notice={notice} onDone={() => { setNotice(""); start(); }} />
        ) : (
          <main className="gate">
            <div className="state" aria-live="polite">
              <h2>{stage === "error" ? "تعذر فتح اللوحة" : "نفتح اللوحة…"}</h2>
              {stage === "error" && <><p>{notice}</p><button type="button" onClick={start}>إعادة المحاولة</button></>}
            </div>
          </main>
        )}
        {version}
      </div>
    );
  }

  const phoneHint = phone ? phoneProblem(phone) : "";
  const phoneNote = errors.phone || phoneHint;
  const count = (s: Status) => rows.filter((r) => statusOf(r) === s).length;

  return (
    <div className={root}>
      <nav aria-label="أقسام اللوحة">
        {TABS.map((t, i) => ((i > 1 && !canManage) || (i === 3 && IS_DEMO) ? null :
          <button key={t} type="button" aria-pressed={tab === i} onClick={() => { setTab(i); setConfirming(0); setListNote(""); window.scrollTo(0, 0); }}>{t}</button>
        ))}
        {!IS_DEMO && <button className="out" type="button" onClick={async () => { await signOut(); setRows([]); setTarget(null); setDuplicate(null); setRole(""); setName(""); setPhone(""); setEmail(""); setNotice(""); setStage("login"); }}>خروج</button>}
      </nav>

      {tab === 0 && (
        <main id="send">
          {IS_DEMO && <p className="note">بيانات وهمية محفوظة في هذا المتصفح فقط. لا تكتبي بيانات ضيوف حقيقيين.</p>}
          <h1>دعوة خاصة جديدة</h1>
          <p className="n">اكتبي الاسم والجوال، فتجهز الرسالة ورابط المدعو تلقائيًا.</p>
          <div className="c">
            <form onSubmit={prepare} noValidate>
              <label htmlFor="nm">اسم المدعو مع اللقب</label>
              <input id="nm" enterKeyHint="done" autoComplete="off" maxLength={NAME_MAX} placeholder="كما سيظهر على الدعوة" aria-describedby="e1" value={name}
                onChange={(e) => { setName(e.target.value); setErrors({ ...errors, name: "" }); fieldChanged(); }} />
              <div className="er" id="e1" aria-live="polite">{errors.name}</div>
              <label htmlFor="ph" style={{ marginTop: 4 }}>رقم الجوال</label>
              <input id="ph" inputMode="tel" dir="ltr" autoComplete="off" placeholder="05xxxxxxxx" style={{ textAlign: "right" }} aria-describedby="e2" value={phone}
                onChange={(e) => {
                  let v = cleanPhone(e.target.value);
                  const typed = e.nativeEvent as InputEvent;
                  // رقم زائد أثناء الكتابة لا يُضاف، أما الرقم الملصوق فلا يُقص بل يظهر التنبيه
                  if (typed.inputType === "insertText" && typed.data?.length === 1 && phoneProblem(v).startsWith("الرقم أطول")) v = phone;
                  setPhone(v);
                  setErrors({ ...errors, phone: "" });
                  if (v !== phone) fieldChanged();
                }} />
              <div className={/^(المتبقي|أكملي)/.test(phoneNote) && !errors.phone ? "n er" : "er"} id="e2" aria-live="polite">{phoneNote}</div>
              <label htmlFor="em" style={{ marginTop: 4 }}>البريد الإلكتروني <small>اختياري، للإرسال بالبريد</small></label>
              <input id="em" type="email" dir="ltr" autoComplete="off" style={{ textAlign: "right" }} aria-describedby="e3" value={email}
                onChange={(e) => { setEmail(e.target.value); setErrors({ ...errors, email: "" }); fieldChanged(); }} />
              <div className="er" id="e3" aria-live="polite">{errors.email}</div>
              <button type="submit" style={{ width: "100%" }} disabled={busy}>تجهيز الدعوة</button>
              {duplicate && (
                <div className="dup" role="alert">
                  <p><b>هذا الرقم مسجل باسم {duplicate.row.full_name}</b></p>
                  <button type="button" disabled={busy} onClick={() => openDuplicate(false)}>فتح الدعوة الموجودة</button>
                  {(duplicate.name !== null || duplicate.email !== null) && (
                    <>
                      <p className="n">
                        لم نغيّر البيانات المسجلة. ما كتبته الآن:
                        {duplicate.name !== null && <><br />الاسم: {duplicate.name}</>}
                        {duplicate.email !== null && <><br />البريد: {duplicate.email ? <bdi dir="ltr">{duplicate.email}</bdi> : "حذف البريد المسجل"}</>}
                      </p>
                      <button className="q" type="button" disabled={busy} onClick={() => openDuplicate(true)}>
                        {duplicate.email === null ? "استبدال الاسم" : duplicate.name === null ? "استبدال البريد" : "استبدال الاسم والبريد"}
                      </button>
                    </>
                  )}
                </div>
              )}
            </form>
            <div>
              <div className={`mh${editing ? " on" : ""}`} ref={messageRef}>
                <label htmlFor="txt">نص الرسالة <small>{target && customised ? "معدّل لهذه الدعوة" : event.whatsapp_template ? "نص معتمد لكل الدعوات" : "يمكنك التعديل عليه"}</small></label>
                <button className="q" type="button"
                  onPointerDown={() => { wasEditing.current = editing; }}
                  onClick={() => {
                    const t = textRef.current;
                    if (!t || wasEditing.current) { wasEditing.current = false; return; }
                    t.focus();
                    t.setSelectionRange(t.value.length, t.value.length);
                  }}><Icon name="edit" size={18} />{editing ? "تم" : "تحرير"}</button>
              </div>
              <div className="msg">
                <div className="bub">
                  <div className="pv"><img src={INVITE_IMAGE} alt="" /><div><b>لقاء الخبرات</b><br />دعوة خاصة، السبت 16 يناير 2027</div></div>
                  <textarea id="txt" ref={textRef} value={text} onChange={(e) => setText(e.target.value)} onFocus={() => setEditing(true)} onBlur={() => { setEditing(false); saveMessage(); }} />
                </div>
              </div>
              {canManage && (customised || event.whatsapp_template) && (
                <div className="me">
                  {customised && <button className="q" type="button" disabled={busy || !text.trim()} onClick={() => saveTemplate(toTemplate(text, shownName, shownLink), "اعتُمد النص. سيظهر في كل الدعوات باسم كل مدعو ورابطه.")}>اعتماد النص لكل الدعوات</button>}
                  <button className="q" type="button" disabled={busy} onClick={() => saveTemplate("", "عاد النص الأصلي.")}>استعادة النص الأصلي</button>
                </div>
              )}
              <p className="er" id="tw" aria-live="polite">{!text.trim() ? "الرسالة فارغة." : text.includes(shownLink) ? "" : "تنبيه: رابط الدعوة غير موجود في النص، ولن يتمكن المدعو من فتح دعوته."}</p>
              <div className="ac" style={{ opacity: target ? 1 : 0.5 }}>
                <a className="b w" target="_blank" rel="noopener noreferrer" role="button" tabIndex={0}
                  href={target ? `https://wa.me/${target.phone}?text=${encodeURIComponent(text)}` : undefined}
                  onClick={(e) => {
                    if (!ready()) return e.preventDefault();
                    saveMessage();
                    markSent("whatsapp");
                    setStatus("فُتح واتساب على رقم المدعو. اضغطي إرسال هناك.");
                  }}>إرسال عبر واتساب</a>
                <button className="q" type="button" onClick={async () => {
                  if (!ready()) return;
                  saveMessage();
                  setStatus((await copyText(text)) ? "نُسخت الرسالة." : "تعذر النسخ التلقائي. حددي النص وانسخيه يدويًا.");
                }}>نسخ الرسالة</button>
                <a className="b q" role="button" tabIndex={0}
                  href={target?.email ? `mailto:${encodeURIComponent(target.email)}?subject=${encodeURIComponent("دعوة خاصة: لقاء الخبرات")}&body=${encodeURIComponent(text)}` : undefined}
                  onClick={(e) => {
                    if (!ready()) return e.preventDefault();
                    if (!target?.email) { e.preventDefault(); return setStatus("أضيفي البريد الإلكتروني أولًا."); }
                    saveMessage();
                    markSent("email");
                    setStatus("إن لم يفتح برنامج البريد، انسخي الرسالة وأرسليها يدويًا.");
                  }}>إرسال بالبريد</a>
                <button className="q" type="button" onClick={() => { if (ready() && target) openGuestPage(async () => target.link, setStatus); }}>معاينة صفحته</button>
              </div>
              <p className="n" aria-live="polite" style={{ marginTop: 10 }}>{status}</p>
            </div>
          </div>
        </main>
      )}

      {tab === 1 && (
        <main id="list">
          <h1>المدعوون والردود</h1>
          <div className="su">
            <div><b>{rows.length}</b>الكل</div>
            <div><b>{count("تأكيد")}</b>تأكيد</div>
            <div><b>{count("حضر")}</b>حضر</div>
            <div><b>{count("بانتظار الرد")}</b>بانتظار الرد</div>
            <div><b>{count("اعتذار")}</b>اعتذار</div>
            <div><b>{count("لم ترسل")}</b>لم ترسل</div>
          </div>
          <div className="fl">
            <input type="search" placeholder="بحث بالاسم أو الجوال" aria-label="بحث" value={query} onChange={(e) => setQuery(e.target.value)} />
            <select aria-label="تصفية بالحالة" value={filter} onChange={(e) => setFilter(e.target.value)}>
              <option value="">كل الحالات</option>
              {STATUSES.map((s) => <option key={s}>{s}</option>)}
            </select>
            <button className="q" type="button" onClick={copyTable}>نسخ الجدول لإكسل</button>
          </div>
          <table>
            <thead><tr><th>المدعو</th><th>الحالة</th><th>آخر تحديث</th><th>إجراء</th></tr></thead>
            <tbody>
              {shown.map((r) => {
                const s = statusOf(r);
                return (
                  <tr key={r.id}>
                    <td>
                      <b>{r.full_name}</b>
                      {r.phone_e164 && <small dir="ltr" style={{ textAlign: "right" }}>+{r.phone_e164}</small>}
                      {r.rsvp_status === "declined" && r.rsvp_note && <small>{r.rsvp_note}</small>}
                      {r.created_by_name && <small>بواسطة: {r.created_by_name}</small>}
                    </td>
                    <td><span className={`s${s === "تأكيد" ? " y1" : s === "حضر" ? " v1" : s === "اعتذار" ? " n1" : ""}`}>{s}</span>{r.checked_in_at && <small className="done">{stampLabel(r.checked_in_at)}</small>}</td>
                    <td className="n">{stampLabel(updatedAt(r))}</td>
                    <td>
                      <button className="q" type="button" onClick={() => openGuestPage(() => reveal(r.id), setListNote)}>صفحته</button>
                      <button className="q" type="button" onClick={() => openRow(r)}>الرسالة</button>
                      {canManage && <button className="q" type="button" onClick={() => remove(r)}>{confirming === r.id ? "تأكيد الحذف" : "حذف"}</button>}
                      {TrialJourney && !IS_DEMO && role === "super_admin" && r.rsvp_status === "confirmed" && (
                        <TrialJourney row={r} onNote={setListNote} onError={(e) => report(e, setListNote)} onDone={() => loadRows(event.id)} />
                      )}
                    </td>
                  </tr>
                );
              })}
              {!shown.length && <tr><td colSpan={4}>{rows.length ? "لا نتائج مطابقة." : "لم تُضف أي دعوة بعد."}</td></tr>}
            </tbody>
          </table>
          <p className="n" aria-live="polite" style={{ marginTop: 12 }}>{listNote}</p>
        </main>
      )}

      {tab === 2 && canManage && (
        <main className="win">
          <QrWindow event={event} onSaved={async () => { await loadEvent(); }} />
          {!IS_DEMO && <EvaluationWindow event={event} onSaved={async () => { await loadEvent(); }} />}
        </main>
      )}
      {tab === 3 && canManage && <SessionsTab eventId={event.id} report={report} />}
      {version}
    </div>
  );
}
