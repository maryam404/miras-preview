"use client";

import { useState } from "react";
import { adminCall, type ApiResult } from "@/lib/invitation/api";
import { shortLabel } from "@/lib/invitation/journey";
import type { InvitationRow, SessionKind } from "@/lib/invitation/types";

/**
 * «تجربة الرحلة»: تنقل مدعوًا واحدًا بين مراحل الرحلة في موقع التجربة فقط.
 * لا تدخل في بناء الموقع الرسمي (الشرط في AdminPage)، ويرفضها scripts/audit-official-output.mjs إن وُجدت.
 * دوال القاعدة في supabase/preview-only خارج الترحيلات.
 */
const CODES: Record<string, string> = {
  not_confirmed: "التجربة لمن حالته «تأكيد» فقط.",
  already_checked_in: "حضور القاعة مسجل من قبل.",
  not_checked_in: "سجّلي حضور القاعة أولًا.",
  not_registered: "لم يعد المدعو مسجلًا في هذه الجلسة.",
  already_attended: "حضور الجلسة مسجل من قبل، فلا انسحاب بعده.",
  workshop_ended: "انتهى وقت الجلسة. أعيدي الرحلة من البداية لتجربتها.",
  duplicate: "المدعو مسجل في هذه الجلسة من قبل.",
  time_conflict: "الجلسة متعارضة مع جلسة سجل فيها المدعو.",
  workshop_full: "اكتمل العدد في هذه الجلسة.",
  real_attendance: "لهذا المدعو حضور حقيقي، فلا تُعاد رحلته.",
  qr_unavailable: "لا يوجد باركود صالح لهذه الدعوة.",
};

interface Session {
  id: number;
  title: string;
  kind: SessionKind;
  starts_at: string;
}

type State = ApiResult & {
  checked_in: boolean;
  evaluation_open: boolean;
  workshops: (Session & { attended: boolean; missed: boolean })[];
  /** جلسات لم يسجل فيها، مع اسم الجلسة التي تتعارض معها. */
  available: (Session & { conflict: string | null })[];
};

interface Props {
  row: InvitationRow;
  onDone: () => Promise<unknown>;
  onNote: (text: string) => void;
  onError: (e: unknown) => void;
}

export default function TrialJourney({ row, onDone, onNote, onError }: Props) {
  const [state, setState] = useState<State | null>(null);
  const [busy, setBusy] = useState(false);
  const [sure, setSure] = useState(false);

  const refresh = async () => setState(await adminCall<State>("preview_only_journey_state", { p_invitation_id: row.id }));
  const work = async (f: () => Promise<void>) => {
    setBusy(true);
    setSure(false);
    try {
      await f();
    } catch (e) {
      onError(e);
    }
    setBusy(false);
  };
  const act = (name: string, done: string, args: object = {}) => work(async () => {
    const r = await adminCall(name, { p_invitation_id: row.id, ...args });
    onNote(r.ok ? `${done}: ${row.full_name}.` : CODES[r.code || ""] || "لم يُنفّذ الإجراء. حدّثي الصفحة وحاولي مرة أخرى.");
    if (name === "preview_only_trial_reset" && r.ok) setState(null);
    else await refresh();
    await onDone();
  });

  return (
    <>
      <button className="q ic" type="button" aria-expanded={Boolean(state)} disabled={busy}
        onClick={() => (state ? setState(null) : work(refresh))}>
        <svg viewBox="0 0 24 24" width={18} height={18} fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
          <path d="M6 19.5a2 2 0 1 0 0-4 2 2 0 0 0 0 4zM18 8.5a2 2 0 1 0 0-4 2 2 0 0 0 0 4zM8 17.5h7a3.5 3.5 0 0 0 0-7H9a3.5 3.5 0 0 1 0-7h7" />
        </svg>
        تجربة الرحلة
      </button>
      {state && (
        <div className="tj" role="group" aria-label={`تجربة رحلة ${row.full_name}`}>
          <button type="button" disabled={busy || state.checked_in} onClick={() => act("preview_only_trial_checkin", "سُجّل حضور القاعة")}>حضر القاعة</button>
          {state.workshops.filter((w) => !w.missed).map((w) => (
            <button key={w.id} type="button" disabled={busy || w.attended || !state.checked_in}
              onClick={() => act("preview_only_trial_workshop", `سُجّل حضور ${w.title}`, { p_workshop_id: w.id })}>حضر {shortLabel(w)}</button>
          ))}
          <button type="button" disabled={busy || state.evaluation_open || !state.checked_in} onClick={() => act("preview_only_trial_open_evaluation", "فُتح التقييم العام")}>افتح التقييم العام</button>
          <button className="q" type="button" disabled={busy}
            onClick={() => (sure ? act("preview_only_trial_reset", "عادت الرحلة إلى ما قبل التأكيد") : setSure(true))}>{sure ? "تأكيد الإعادة" : "أعد الرحلة من البداية"}</button>
          <label htmlFor={`ts${row.id}`}>تسجيل أو سحب جلسة</label>
          <select id={`ts${row.id}`} value="" disabled={busy} onChange={(e) => {
            const [kind, id] = e.target.value.split(":");
            const s = [...state.workshops, ...state.available].find((x) => x.id === Number(id));
            if (s) act("preview_only_trial_session", `${kind === "r" ? "سُجّل المدعو في" : "سُحب المدعو من"} ${s.title}`, { p_workshop_id: s.id, p_register: kind === "r" });
          }}>
            <option value="">اختاري الجلسة…</option>
            {state.workshops.map((w) => (
              <option key={w.id} value={`u:${w.id}`} disabled={w.attended || w.missed}>{w.attended ? "حضرها" : w.missed ? "انتهت" : "سحب"}: {shortLabel(w)}، {w.title}</option>
            ))}
            {state.available.map((w) => (
              <option key={w.id} value={`r:${w.id}`} disabled={Boolean(w.conflict)}>{w.conflict ? "متعارضة" : "تسجيل"}: {shortLabel(w)}، {w.title}</option>
            ))}
          </select>
          {state.available.filter((w) => w.conflict).map((w) => <small key={w.id}>{shortLabel(w)}، {w.title}: تتعارض مع «{w.conflict}».</small>)}
        </div>
      )}
    </>
  );
}
