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

export interface WorkshopRegistration {
  attended: boolean;
  /** انتهت الجلسة دون حضور، فخرجت من الاحتساب. */
  missed: boolean;
  pre: boolean;
  post: boolean;
  post_score: number | null;
  post_total: number | null;
  evaluated: boolean;
  points: number;
  /** تقدّم الجلسة من 100. */
  percent: number;
  certificate: boolean;
  qr_payload: string | null;
}

/** نوع الجلسة: ورشة عمل أو ورقة علمية. النظام واحد للنوعين. */
export type SessionKind = "workshop" | "paper";

export interface JourneyWorkshop {
  id: number;
  title: string;
  kind: SessionKind;
  presenter: string | null;
  room: string;
  starts_at: string;
  ends_at: string;
  is_sample: boolean;
  registration: WorkshopRegistration | null;
}

/** رحلة المدعو كما يحسبها الخادم. */
export interface Journey {
  points: number;
  total: number;
  percent: number;
  remaining: number;
  evaluation: {
    state: "before" | "open" | "closed";
    opens_at: string | null;
    closes_at: string | null;
    done: boolean;
    waits_for_workshop: boolean;
    available: boolean;
  };
  certificate: boolean;
  workshops: JourneyWorkshop[];
  /** إنجازات لم تظهر نافذتها بعد. */
  notices: string[];
}

export interface Certificate {
  full_name: string;
  /** اسم الجلسة، أو null لشهادة اللقاء. */
  session: string | null;
  heading: string;
  intro: string;
  statement: string;
  subtitle: string;
  date_line: string;
  is_sample: boolean;
}

export type GuestResponse =
  | { ok: true; invitation: GuestInvitation; event: GuestEvent; journey?: Journey | null }
  | { ok: false; code: string };

export interface AdminEvent {
  id: number;
  season_event_id: number | null;
  start_at: string;
  end_at: string;
  whatsapp_template: string | null;
  checkin_opens_at: string | null;
  checkin_closes_at: string | null;
  evaluation_opens_at: string | null;
  evaluation_closes_at: string | null;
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

/** جلسة كما تراها المديرة في تبويب «الجلسات». */
export interface AdminSession {
  id: number;
  title: string;
  kind: SessionKind;
  presenter: string | null;
  room: string;
  starts_at: string;
  ends_at: string;
  /** null: لم يُحدد العدد، فلا حد له. */
  capacity: number | null;
  registered: number;
}
