"use client";

import { useState } from "react";
import { adminCall } from "@/lib/invitation/api";
import { stampLabel } from "@/lib/invitation/content";
import type { InvitationRow } from "@/lib/invitation/types";

/**
 * «حضور تجريبي»: يحاكي مسح الباركود في موقع التجربة فقط.
 * لا يدخل في بناء الموقع الرسمي (الشرط في AdminPage)، ويرفضه scripts/audit-official-output.mjs إن وُجد.
 * دوال القاعدة في supabase/preview-only خارج الترحيلات.
 */
const CODES: Record<string, string> = {
  not_confirmed: "الحضور التجريبي لمن حالته «تأكيد» فقط.",
  already_checked_in: "الحضور مسجل من قبل.",
  no_trial_checkin: "لا يوجد حضور تجريبي لإلغائه.",
  qr_unavailable: "لا يوجد باركود صالح لهذه الدعوة.",
};

interface Props {
  row: InvitationRow;
  onChange: (id: number, checkedInAt: string | null) => void;
  onNote: (text: string) => void;
  onError: (e: unknown) => void;
}

export default function TrialCheckin({ row, onChange, onNote, onError }: Props) {
  const [busy, setBusy] = useState(false);
  const present = Boolean(row.checked_in_at);
  const run = async () => {
    setBusy(true);
    try {
      const r = await adminCall(present ? "preview_only_cancel_trial_checkin" : "preview_only_trial_checkin", { p_invitation_id: row.id });
      if (r.ok) {
        const at = present ? null : String(r.checked_in_at);
        onChange(row.id, at);
        onNote(at ? `سُجّل حضور تجريبي: ${row.full_name}، ${stampLabel(at)}.` : `أُلغي الحضور التجريبي: ${row.full_name}.`);
      } else onNote(CODES[r.code || ""] || "لم يُنفّذ الإجراء. حدّثي الصفحة وحاولي مرة أخرى.");
    } catch (e) {
      onError(e);
    }
    setBusy(false);
  };
  return (
    <button className="q ic" type="button" onClick={run} disabled={busy}>
      <svg viewBox="0 0 24 24" width={18} height={18} fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
        <path d={present ? "M4 9h11a5 5 0 0 1 0 10H9M4 9l4-4M4 9l4 4" : "M4 8V5a1 1 0 0 1 1-1h3M16 4h3a1 1 0 0 1 1 1v3M20 16v3a1 1 0 0 1-1 1h-3M8 20H5a1 1 0 0 1-1-1v-3M8 8h3v3H8zM13 13h3v3h-3zM13 8h3M8 16h3"} />
      </svg>
      {present ? "إلغاء الحضور" : "حضور تجريبي"}
    </button>
  );
}
