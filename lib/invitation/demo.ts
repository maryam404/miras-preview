"use client";

import { storageKey } from "@/lib/preview";
import { NAME_MAX, normalizePhone, SEASON_EVENT_ID } from "./content";
import type { InvitationRow } from "./types";

/**
 * بديل محلي ببيانات وهمية لنسخة المعاينة قبل ربط قاعدة التجربة.
 * يحاكي ردود دوال قاعدة البيانات فقط، ولا يتصل بأي خادم. الحماية الفعلية في القاعدة وليست هنا.
 */
const KEY = storageKey("MIRAS_DEMO_INVITATIONS");

type DemoRow = InvitationRow & { token: string; active: boolean };
interface DemoState {
  next: number;
  opens: string;
  closes: string;
  template: string | null;
  rows: DemoRow[];
}

const START = "2027-01-16T09:00:00+03:00";
const END = "2027-01-16T17:00:00+03:00";

function row(id: number, name: string, extra: Partial<DemoRow> = {}): DemoRow {
  return {
    id,
    full_name: name,
    phone_e164: `96650000000${id}`,
    email: null,
    rsvp_status: "pending",
    rsvp_at: null,
    rsvp_note: null,
    whatsapp_send_status: "sent",
    whatsapp_sent_at: "2026-12-30T10:00:00+03:00",
    email_send_status: "not_sent",
    email_sent_at: null,
    message_text: null,
    checked_in_at: null,
    created_by_name: "حساب تجريبي",
    created_at: `2026-12-30T0${id}:00:00+03:00`,
    token: `inv_demo-guest-number-000${id}`,
    active: true,
    ...extra,
  };
}

const seed = (): DemoState => ({
  next: 5,
  opens: "2027-01-16T08:00:00+03:00",
  closes: END,
  template: null,
  rows: [
    row(4, "أ. ريم سالم", { whatsapp_send_status: "not_sent", whatsapp_sent_at: null }),
    row(3, "أ. هند خالد", { rsvp_status: "declined", rsvp_at: "2026-12-30T11:20:00+03:00", rsvp_note: "ارتباط سابق في اليوم نفسه" }),
    row(2, "د. سارة محمد", { rsvp_status: "confirmed", rsvp_at: "2026-12-30T11:05:00+03:00" }),
    row(1, "أ. نورة عبدالله"),
  ],
});

function load(): DemoState {
  try {
    const s = JSON.parse(window.localStorage.getItem(KEY) || "null");
    if (s?.rows) return s;
  } catch {
    // بيانات تالفة: نبدأ من الأمثلة
  }
  return seed();
}

export function demoCall(name: string, a: any): unknown {
  const s = load();
  const now = new Date().toISOString();
  const done = (v: unknown) => {
    window.localStorage.setItem(KEY, JSON.stringify(s));
    return v;
  };
  const fail = (code: string) => ({ ok: false, code });
  const r = s.rows.find((x) => x.id === a.p_invitation_id);
  const g = s.rows.find((x) => x.token === a.p_invite_token);
  const ended = Date.now() >= Date.parse(END);
  const pass = (x: DemoRow) => (x.rsvp_status === "confirmed" && Date.now() < Date.parse(s.closes) ? `qr_demo-pass-number-000${x.id}` : null);

  switch (name) {
    // الرحلة تحتاج قاعدة البيانات، فلا تظهر أزرارها في البيانات الوهمية
    case "get_public_journey":
      if (!g) return fail("invalid_token");
      if (!g.active) return fail("invitation_cancelled");
      return {
        ok: true,
        invitation: {
          full_name: g.full_name,
          phone_masked: g.phone_e164 ? `05xxxxx${g.phone_e164.slice(-3)}` : null,
          rsvp_status: g.rsvp_status,
          checked_in: Boolean(g.checked_in_at),
          qr_payload: pass(g),
        },
        event: {
          start_at: START,
          end_at: END,
          venue_name: "مركز الأمل المنشود",
          venue_address: "مكة المكرمة",
          venue_map_url: "https://share.google/mC40BEHheWVPmMaGQ",
          rsvp_open: !ended,
          checkin_opens_at: s.opens,
          checkin_closes_at: s.closes,
        },
      };
    case "submit_public_rsvp":
      if (!g) return fail("invalid_token");
      if (!g.active) return fail("invitation_cancelled");
      if (ended) return fail("event_ended");
      g.rsvp_status = a.p_rsvp_status;
      g.rsvp_at = now;
      g.rsvp_note = a.p_note || null;
      return done({ ok: true, rsvp_status: g.rsvp_status, qr_payload: pass(g) });
    case "admin_get_my_profile":
      return { ok: true, admin: { full_name: "حساب تجريبي", role: "super_admin" } };
    case "admin_list_events":
      return [
        {
          id: 1,
          season_event_id: SEASON_EVENT_ID,
          start_at: START,
          end_at: END,
          whatsapp_template: s.template,
          checkin_opens_at: s.opens,
          checkin_closes_at: s.closes,
          evaluation_opens_at: null,
          evaluation_closes_at: null,
        },
      ];
    case "admin_list_invitations": {
      const rows = s.rows.filter((x) => x.active);
      return { total: rows.length, rows: rows.map(({ token, active, ...rest }) => rest) };
    }
    case "admin_create_invitation": {
      const full = String(a.p_full_name || "").trim();
      const phone = normalizePhone(a.p_phone || "");
      if (full.length < 2 || full.length > NAME_MAX) return fail("invalid_name");
      if (!phone) return fail("invalid_phone");
      if (s.rows.some((x) => x.active && x.phone_e164 === phone)) return fail("duplicate_active_phone");
      const id = s.next++;
      const token = `inv_demo-${Array.from(crypto.getRandomValues(new Uint8Array(12)), (b) => b.toString(16).padStart(2, "0")).join("")}`;
      s.rows.unshift(
        row(id, full, { phone_e164: phone, email: a.p_email || null, whatsapp_send_status: "not_sent", whatsapp_sent_at: null, created_at: now, token }),
      );
      return done({ ok: true, invitation_id: id, invite_token: token });
    }
    case "admin_update_event_details":
      if (a.p_whatsapp_template !== undefined) s.template = a.p_whatsapp_template || null;
      if (a.p_checkin_opens_at) s.opens = a.p_checkin_opens_at;
      if (a.p_checkin_closes_at) s.closes = a.p_checkin_closes_at;
      return done({ ok: true });
  }

  if (!r || !r.active) return fail("not_found");
  switch (name) {
    case "admin_update_invitation":
      if (!a.p_confirm_replace && (a.p_full_name !== r.full_name || (a.p_email || null) !== r.email)) return fail("confirm_replace_required");
      r.full_name = a.p_full_name;
      r.email = a.p_email || null;
      return done({ ok: true });
    case "admin_reveal_invitation_link":
      return { ok: true, invite_token: r.token };
    case "admin_save_invitation_message":
      r.message_text = a.p_message || null;
      return done({ ok: true });
    case "admin_mark_whatsapp_status":
      r.whatsapp_send_status = a.p_status;
      r.whatsapp_sent_at = now;
      return done({ ok: true });
    case "admin_mark_email_status":
      r.email_send_status = a.p_status;
      r.email_sent_at = now;
      return done({ ok: true });
    case "admin_cancel_invitation":
      if (r.checked_in_at) return fail("cannot_cancel_checked_in_invitation");
      r.active = false;
      return done({ ok: true });
    default:
      return fail("unknown");
  }
}
