"use client";

import { type FormEvent, useCallback, useEffect, useState } from "react";
import { adminCall, type ApiResult } from "@/lib/invitation/api";
import { englishDigits, exactRange } from "@/lib/invitation/content";
import { kindLabel } from "@/lib/invitation/journey";
import type { AdminSession } from "@/lib/invitation/types";

type Report = (e: unknown, show: (t: string) => void) => void;
type Sessions = ApiResult & { registration_open: boolean; sessions: AdminSession[] };

function SessionRow({ session, onSaved, report }: { session: AdminSession; onSaved: () => Promise<void>; report: Report }) {
  const [seats, setSeats] = useState(session.capacity === null ? "" : String(session.capacity));
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  const save = async (e: FormEvent) => {
    e.preventDefault();
    if (seats && (Number(seats) < 1 || Number(seats) > 5000)) return setNote("اكتبي عددًا من 1 إلى 5000، أو اتركي الخانة فارغة.");
    setBusy(true);
    try {
      const r = await adminCall("admin_set_session_capacity", { p_session_id: session.id, p_capacity: seats ? Number(seats) : null });
      if (r.ok) await onSaved();
      setNote(r.ok ? (seats ? "حُفظ عدد المقاعد." : "حُفظ. العدد غير محدد.")
        : r.code === "capacity_below_registered" ? `سجّل ${r.registered} في هذه الجلسة، فلا يقل العدد عن ذلك.`
          : "لم يُحفظ العدد. حدّثي الصفحة وحاولي مرة أخرى.");
    } catch (err) {
      report(err, setNote);
    }
    setBusy(false);
  };
  return (
    <form className="ss" onSubmit={save} noValidate>
      <div>
        <b>{session.title}</b>
        <small>{[kindLabel(session.kind), session.presenter].filter(Boolean).join("، ")}</small>
        <small>{exactRange(session.starts_at, session.ends_at)}، {session.room}. المسجلون: {session.registered}</small>
      </div>
      <div>
        <label htmlFor={`sc${session.id}`}>المقاعد</label>
        <input id={`sc${session.id}`} inputMode="numeric" autoComplete="off" placeholder="لم تُحدد" value={seats}
          onChange={(e) => { setSeats(englishDigits(e.target.value).replace(/\D/g, "").slice(0, 4)); setNote(""); }} />
      </div>
      <button className="q" type="submit" disabled={busy} aria-label={`حفظ مقاعد ${session.title}`}>حفظ</button>
      <p className="n" aria-live="polite">{note}</p>
    </form>
  );
}

/** تبويب «الجلسات»: فتح التسجيل وإغلاقه، ومقاعد كل جلسة. الخادم يطبّق الإعدادين. */
export default function SessionsTab({ eventId, report }: { eventId: number; report: Report }) {
  const [data, setData] = useState<Sessions | null>(null);
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);

  const load = useCallback(async () => {
    setData(await adminCall<Sessions>("admin_list_sessions", { p_event_id: eventId }));
  }, [eventId]);
  useEffect(() => { load().catch((e) => report(e, setNote)); }, [load, report]);

  const toggle = async () => {
    if (!data) return;
    setBusy(true);
    try {
      const r = await adminCall("admin_set_sessions_registration", { p_event_id: eventId, p_open: !data.registration_open });
      await load();
      setNote(!r.ok ? "لم يُحفظ الإعداد. حاولي مرة أخرى." : data.registration_open ? "أُغلق التسجيل. التسجيلات السابقة باقية." : "فُتح التسجيل في الخادم.");
    } catch (e) {
      report(e, setNote);
    }
    setBusy(false);
  };

  return (
    <main>
      <h1>الجلسات</h1>
      {data && (
        <>
          <p style={{ marginTop: 8 }}><b>تسجيل المدعوين: {data.registration_open ? "مفتوح" : "مغلق"}</b></p>
          <p className="n">صفحة تسجيل المدعو لم تُبنَ بعد، ويظهر له «التسجيل قريبًا». أبقيه مغلقًا حتى تجهز.</p>
          <button className={data.registration_open ? "" : "q"} type="button" disabled={busy} style={{ marginTop: 10 }} onClick={toggle}>
            {data.registration_open ? "إغلاق التسجيل" : "فتح التسجيل"}
          </button>
        </>
      )}
      <p className="n" aria-live="polite" style={{ marginTop: 10 }}>{note}</p>
      {data && (
        <>
          <h2 style={{ marginTop: 22 }}>المقاعد</h2>
          <p className="n">اتركي الخانة فارغة ما دام العدد لم يُحدد. لا يظهر العدد للمدعو.</p>
          {data.sessions.map((s) => <SessionRow key={s.id} session={s} onSaved={load} report={report} />)}
          {!data.sessions.length && <p className="n">لم تُضف أي جلسة بعد.</p>}
        </>
      )}
    </main>
  );
}
