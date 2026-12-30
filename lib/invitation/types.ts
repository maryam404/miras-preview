export type Rsvp = "pending" | "confirmed" | "declined";

export interface GuestInvitation {
  full_name: string;
  phone_masked: string | null;
  rsvp_status: Rsvp;
  checked_in: boolean;
  qr_payload: string | null;
}

export interface GuestEvent {
  start_at: string;
  end_at: string;
  venue_name: string | null;
  venue_address: string | null;
  venue_map_url: string | null;
  rsvp_open: boolean;
  checkin_opens_at: string | null;
  checkin_closes_at: string | null;
}

export type GuestResponse =
  | { ok: true; invitation: GuestInvitation; event: GuestEvent }
  | { ok: false; code: string };

export interface AdminEvent {
  id: number;
  season_event_id: number | null;
  start_at: string;
  end_at: string;
  whatsapp_template: string | null;
  checkin_opens_at: string | null;
  checkin_closes_at: string | null;
}

export interface InvitationRow {
  id: number;
  full_name: string;
  phone_e164: string | null;
  email: string | null;
  rsvp_status: Rsvp;
  rsvp_at: string | null;
  rsvp_note: string | null;
  whatsapp_send_status: string;
  whatsapp_sent_at: string | null;
  email_send_status: string;
  email_sent_at: string | null;
  message_text: string | null;
  checked_in_at: string | null;
  created_at: string;
  /** اسم من أنشأ الدعوة كما يظهر في اللوحة. */
  created_by_name: string | null;
}
