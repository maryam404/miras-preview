"use client";

import "./invitation.css";
import { useCallback, useEffect, useRef, useState } from "react";
import { guestCall } from "@/lib/invitation/api";
import { cardFileName, drawEntryCard, drawInvitation, INVITE_IMAGE, qrDataUrl, TOP_IMAGE, VIP_SHAPE } from "@/lib/invitation/cards";
import { dayLabel, EVENT_NAME, EVENT_SUBTITLE, fullDateLabel, timeRange, TIMELINE_START, TIMELINE_START_LABEL, weekdayLabel } from "@/lib/invitation/content";
import type { GuestEvent, GuestInvitation, GuestResponse } from "@/lib/invitation/types";
import { IS_PREVIEW } from "@/lib/preview";
import { APP_VERSION } from "@/lib/version";
import GuestName from "./GuestName";
import Icon from "./Icon";

const PROBLEMS: Record<string, [string, string]> = {
  invalid_token: ["الرابط غير صحيح", "تأكد من فتح الرابط كاملًا كما وصلك في الرسالة."],
  token_revoked: ["تم تحديث رابط دعوتك", "هذا الرابط لم يعد صالحًا. افتح آخر رابط وصلك منّا."],
  token_expired: ["انتهت صلاحية الرابط", "شكرًا لاهتمامك، ونتطلع إلى لقائك في برامج مراس القادمة."],
  invitation_cancelled: ["هذه الدعوة غير متاحة", "للاستفسار تواصل مع من أرسل لك الدعوة."],
  event_unavailable: ["الدعوة غير متاحة الآن", "حاول مرة أخرى لاحقًا."],
  network: ["تعذر فتح الدعوة", "تحقق من اتصالك بالإنترنت ثم حاول مرة أخرى."],
};

const readToken = () => {
  const t = window.location.hash.slice(1);
  return /^inv_[A-Za-z0-9_-]{16,}$/.test(t) ? t : "";
};

/** الوقت الحالي، يتجدد كل ثانية. */
function useNow() {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const id = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(id);
  }, []);
  return now;
}

function Countdown({ to, now }: { to: number; now: number }) {
  const s = Math.max(0, Math.floor((to - now) / 1000));
  const parts: [number, string][] = [
    [Math.floor(s / 86400), "يوم"],
    [Math.floor(s / 3600) % 24, "ساعة"],
    [Math.floor(s / 60) % 60, "دقيقة"],
    [s % 60, "ثانية"],
  ];
  return (
    <div className="cd">
      {parts.map(([n, label]) => (
        <div key={label}>
          <b>{n}</b>
          {label}
        </div>
      ))}
    </div>
  );
}

function Timeline({ start, now }: { start: string; now: number }) {
  const p = Math.min(100, Math.max(0, ((now - TIMELINE_START) / (Date.parse(start) - TIMELINE_START)) * 100));
  return (
    <div className="tl">
      <div className="tr" role="img" aria-label={`مضى ${Math.round(p)}% من المدة حتى يوم اللقاء`}>
        <i style={{ width: `${p}%` }} />
        <s style={{ right: `${Math.min(94, Math.max(5, p))}%` }}>{p < 100 ? "اليوم" : "بدأ اللقاء"}</s>
        <u style={{ right: `${p}%` }} />
      </div>
      <div className="te">
        <span>{TIMELINE_START_LABEL}</span>
        <b>{dayLabel(start)}، يوم اللقاء</b>
      </div>
    </div>
  );
}

/** زر يجهز البطاقة كصورة ويحفظها، ويعرضها أيضًا للأجهزة التي تمنع الحفظ المباشر. */
function CardDownload({ label, id, className, make, fileName }: { label: string; id?: string; className?: string; make: () => Promise<Blob>; fileName: string }) {
  const [busy, setBusy] = useState(false);
  const [note, setNote] = useState("");
  const [url, setUrl] = useState("");
  useEffect(() => () => { if (url) URL.revokeObjectURL(url); }, [url]);

  const run = async () => {
    setBusy(true);
    setNote("نجهز البطاقة…");
    try {
      const next = URL.createObjectURL(await make());
      setUrl(next);
      const a = document.createElement("a");
      a.href = next;
      a.download = fileName;
      a.click();
      setNote("إن لم تُحفظ الصورة، اضغط عليها مطولًا ثم اختر حفظ.");
    } catch {
      setNote("تعذر تجهيز البطاقة. تحقق من الاتصال وحاول مرة أخرى.");
    }
    setBusy(false);
  };

  return (
    <>
      <button id={id} className={className} type="button" onClick={run} disabled={busy}>
        <Icon name="download" size={21} />
        {label}
      </button>
      <p aria-live="polite" style={{ fontSize: 14, marginTop: note ? 8 : 0 }}>{note}</p>
      {url && <img src={url} alt={label} style={{ width: "100%", height: "auto", borderRadius: 16, marginTop: 10 }} />}
    </>
  );
}

function EntryCard({ guest, event, now, onBack, onEdit }: { guest: GuestInvitation; event: GuestEvent; now: number; onBack: () => void; onEdit?: () => void }) {
  const opens = event.checkin_opens_at ? Date.parse(event.checkin_opens_at) : 0;
  const closes = Date.parse(event.checkin_closes_at || event.end_at);
  const status = guest.checked_in
    ? "تم تسجيل حضورك في القاعة"
    : now >= closes || !guest.qr_payload
      ? "انتهت صلاحية الباركود"
      : now >= opens
        ? "الباركود مفعّل، أبرزه عند الاستقبال"
        : "يتفعّل الباركود يوم اللقاء بعد";

  return (
    <div className="tkp">
      <div className="tkt">
        <div className="ta">
          <div className="tp">
            <img src={TOP_IMAGE} width={800} height={300} alt="دعوة خاصة" />
            <b className="vip">
              <svg viewBox="0 0 180 79" preserveAspectRatio="none" aria-hidden="true">
                <path fill="#fecb67" d={VIP_SHAPE} />
              </svg>
              VIP
            </b>
            <GuestName name={guest.full_name} max={5.4} min={3.4} />
          </div>
          <h2>{EVENT_NAME}</h2>
          <p>{EVENT_SUBTITLE}</p>
        </div>
        <div className="tb">
          {guest.qr_payload && <img src={qrDataUrl(guest.qr_payload)} width={186} height={186} alt="باركود الدخول الخاص بك" />}
          <div className="av" style={{ marginTop: 12 }}>
            <p>{status}</p>
            {!guest.checked_in && now < opens && <Countdown to={opens} now={now} />}
          </div>
        </div>
        <div className="tc">
          <dl>
            <div className="f"><dt>الاسم</dt><dd>{guest.full_name}</dd></div>
            {guest.phone_masked && <div><dt>رقم الجوال</dt><dd dir="ltr" style={{ textAlign: "right" }}>{guest.phone_masked}</dd></div>}
            <div><dt>الموعد</dt><dd>{fullDateLabel(event.start_at)}</dd></div>
            <div><dt>الوقت</dt><dd>{timeRange(event.start_at, event.end_at)}</dd></div>
            {event.venue_name && <div><dt>المكان</dt><dd>{event.venue_name}</dd></div>}
          </dl>
        </div>
      </div>
      <div style={{ marginTop: 22 }}>
        <CardDownload label="تحميل البطاقة" className="y" make={() => drawEntryCard(guest, event)} fileName={cardFileName("بطاقة دخول لقاء الخبرات", guest.full_name)} />
      </div>
      <div className="tw">
        <button className="o" type="button" onClick={onBack}>العودة إلى صفحة الدعوة</button>
        {onEdit && <button className="o" type="button" onClick={onEdit}>تعديل الرد</button>}
      </div>
    </div>
  );
}

function calendarLink(event: GuestEvent) {
  const stamp = (iso: string) => new Date(iso).toISOString().replace(/[-:]|\.\d{3}/g, "");
  return `https://calendar.google.com/calendar/render?action=TEMPLATE&text=${encodeURIComponent(EVENT_NAME)}&dates=${stamp(event.start_at)}/${stamp(event.end_at)}&location=${encodeURIComponent(place(event))}`;
}
const place = (event: GuestEvent) => [event.venue_name, event.venue_address].filter(Boolean).join("، ");

/** في موقع التجربة فقط: تحديث الصفحة المفتوحة بعد «حضور تجريبي». */
const LIVE_REFRESH_MS = 5000;

type Reply = "ask" | "apology" | "done";

export default function GuestPage() {
  const now = useNow();
  const token = useRef("");
  const [problem, setProblem] = useState("");
  const [guest, setGuest] = useState<GuestInvitation | null>(null);
  const [event, setEvent] = useState<GuestEvent | null>(null);
  const [view, setView] = useState<"invite" | "card">("invite");
  const [reply, setReply] = useState<Reply>("done");
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");
  const askRef = useRef<HTMLDivElement>(null);

  const load = useCallback(async (quiet = false) => {
    if (!token.current) return setProblem("invalid_token");
    try {
      const r = await guestCall<GuestResponse>("get_public_invitation", { p_invite_token: token.current });
      if (!r.ok) {
        setGuest(null);
        return setProblem(PROBLEMS[r.code] ? r.code : "event_unavailable");
      }
      setProblem("");
      setGuest(r.invitation);
      setEvent(r.event);
    } catch {
      if (!quiet) setProblem("network");
    }
  }, []);

  useEffect(() => {
    const open = () => {
      token.current = readToken();
      setGuest(null);
      setProblem("");
      setView("invite");
      setReply("done");
      load();
    };
    const wake = () => {
      if (document.visibilityState === "visible" && token.current) load(true);
    };
    open();
    window.addEventListener("hashchange", open);
    document.addEventListener("visibilitychange", wake);
    return () => {
      window.removeEventListener("hashchange", open);
      document.removeEventListener("visibilitychange", wake);
    };
  }, [load]);

  const confirmed = guest?.rsvp_status === "confirmed";
  useEffect(() => {
    if (!IS_PREVIEW || !confirmed || busy) return;
    const id = window.setInterval(() => {
      if (document.visibilityState === "visible") load(true);
    }, LIVE_REFRESH_MS);
    return () => window.clearInterval(id);
  }, [confirmed, busy, load]);

  const show = (next: "invite" | "card") => {
    setView(next);
    setReply("done");
    setMessage("");
    window.scrollTo(0, 0);
  };

  const send = async (status: "confirmed" | "declined") => {
    setBusy(true);
    setMessage("");
    try {
      const r = await guestCall<{ ok: boolean; code?: string; qr_payload?: string | null }>("submit_public_rsvp", {
        p_invite_token: token.current,
        p_rsvp_status: status,
        p_note: status === "declined" ? note.trim() : null,
        p_companions_count: 0,
      });
      if (r.ok) {
        setGuest((g) => g && { ...g, rsvp_status: status, qr_payload: r.qr_payload ?? null });
        setNote("");
        if (status === "confirmed") show("card");
        else setReply("done");
      } else {
        setMessage(r.code === "event_ended" ? "انتهى اللقاء، ولم يعد بالإمكان تعديل الرد." : "لم يُحفظ ردك. نحدّث الدعوة الآن.");
        await load(true);
      }
    } catch {
      setMessage("لم يصل ردك. تحقق من الاتصال وحاول مرة أخرى.");
    }
    setBusy(false);
  };

  const root = `mz${IS_PREVIEW ? " preview" : ""}`;
  const footer = (
    <footer className="fw" id="ft">
      <small>مراس أثر الموسم | نون متحد</small>
      <small>الإصدار {APP_VERSION}</small>
    </footer>
  );

  if (!guest || !event) {
    const [title, text] = PROBLEMS[problem] || ["نفتح دعوتك…", ""];
    return (
      <main className={root}>
        <section id="guest" style={{ minHeight: "100vh" }}>
          <div className="pn">
            <div className="state" aria-live="polite">
              <h2>{title}</h2>
              <p>{text}</p>
              {(problem === "network" || problem === "event_unavailable") && (
                <button className="y" type="button" onClick={() => { setProblem(""); load(); }}>إعادة المحاولة</button>
              )}
            </div>
            {footer}
          </div>
        </section>
      </main>
    );
  }

  const started = now >= Date.parse(event.start_at);
  const open = event.rsvp_open && now < Date.parse(event.end_at);
  const canEdit = open && !guest.checked_in;
  const pending = guest.rsvp_status === "pending";
  const mode: Reply = !canEdit ? "done" : pending && reply === "done" ? "ask" : reply;
  const edit = () => {
    setView("invite");
    setMessage("");
    setReply("ask");
    window.setTimeout(() => askRef.current?.scrollIntoView({ block: "center" }), 0);
  };

  return (
    <main className={root}>
      <section id="guest">
        {view === "card" && guest.rsvp_status === "confirmed" ? (
          <>
            <EntryCard guest={guest} event={event} now={now} onBack={() => show("invite")} onEdit={canEdit ? edit : undefined} />
            {footer}
          </>
        ) : (
          <div className="pn">
            <div className="in">
              <div className="card">
                <img src={INVITE_IMAGE} width={1080} height={1920} alt={`دعوة خاصة إلى ${EVENT_NAME} ${EVENT_SUBTITLE}، ${fullDateLabel(event.start_at)}، ${timeRange(event.start_at, event.end_at)}، ${place(event)}`} />
                <GuestName name={guest.full_name} max={4} min={2.5} />
              </div>
              <div className="dl">
                <CardDownload id="dl" label="تحميل بطاقة الدعوة" make={() => drawInvitation(guest)} fileName={cardFileName("دعوة لقاء الخبرات", guest.full_name)} />
              </div>
              <div className="bd">
                <h2>يتبقى على لقائنا</h2>
                <div className="tm">
                  {started ? <div className="cd"><div style={{ margin: "auto" }}><b>{open ? "أهلًا بك في لقاء الخبرات" : "شكرًا لك، انتهى اللقاء"}</b></div></div> : <Countdown to={Date.parse(event.start_at)} now={now} />}
                  <Timeline start={event.start_at} now={now} />
                </div>
              </div>
              <div className="two">
                <div className="pl">
                  <svg viewBox="0 0 24 24" width="38" height="38" fill="none" stroke="#dc94a0" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
                    <path d="M12 21.5s7-6.4 7-11.7A7 7 0 0 0 5 9.8c0 5.3 7 11.7 7 11.7z" />
                    <circle cx="12" cy="9.8" r="2.6" />
                  </svg>
                  <h2>موقع القاعة</h2>
                  <p>{place(event)}</p>
                  {event.venue_map_url && <a className="b o" href={event.venue_map_url} target="_blank" rel="noopener noreferrer" aria-label="فتح الموقع في خرائط Google">فتح الخريطة</a>}
                </div>
                <div className="pl">
                  <svg viewBox="0 0 24 24" width="38" height="38" fill="none" stroke="#dc94a0" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
                    <rect x="3.5" y="5" width="17" height="15.5" rx="2.5" />
                    <path d="M3.5 10h17M8 2.8V7M16 2.8V7" />
                    <path d="m9 15 2.1 2.1 4-4" />
                  </svg>
                  <h2>موعد اللقاء</h2>
                  <p>{weekdayLabel(event.start_at)} {dayLabel(event.start_at)}، {timeRange(event.start_at, event.end_at)}</p>
                  <a className="b o" href={calendarLink(event)} target="_blank" rel="noopener noreferrer">إضافة للتقويم</a>
                </div>
              </div>
              {guest.rsvp_status !== "declined" && (
                <div className="fw">
                  <p>أهلًا بك ضيفًا كريمًا، بحضورك يكتمل أثر اللقاء.</p>
                  <span>نتشارك الخبرات.. لنصنع أثرًا مستدامًا</span>
                </div>
              )}

              {mode === "ask" && (
                <div ref={askRef} role="group" aria-label="الرد على الدعوة" className="tw">
                  <button className="y" type="button" disabled={busy} onClick={() => send("confirmed")}><Icon name="check" stroke={2.4} />تأكيد الحضور</button>
                  <button className="o" type="button" disabled={busy} onClick={() => setReply("apology")}><Icon name="close" stroke={2.4} />أعتذر عن الحضور</button>
                  {!pending && <button className="q" type="button" onClick={() => setReply("done")}>الإبقاء على ردي الحالي</button>}
                </div>
              )}

              {mode === "apology" && (
                <form onSubmit={(e) => { e.preventDefault(); send("declined"); }}>
                  <h2>نأسف لعدم تمكنك من الحضور</h2>
                  <label htmlFor="nt">كلمة تود إيصالها لنا <small style={{ color: "var(--mu)" }}>اختياري</small></label>
                  <textarea id="nt" maxLength={300} rows={3} value={note} onChange={(e) => setNote(e.target.value)} />
                  <div className="tw">
                    <button className="y" type="submit" disabled={busy}>إرسال الاعتذار</button>
                    <button className="o" type="button" onClick={() => setReply("ask")}>رجوع</button>
                  </div>
                </form>
              )}

              {mode === "done" && guest.rsvp_status === "confirmed" && (
                <div className="okb">
                  <p><Icon name="check" />{guest.checked_in ? "تم تسجيل حضورك في القاعة" : "تم تأكيد حضورك"}</p>
                  <div className="tw"><button className="y" type="button" onClick={() => show("card")}>فتح بطاقة الدخول</button></div>
                </div>
              )}

              {mode === "done" && guest.rsvp_status === "declined" && (
                <div style={{ textAlign: "center" }}>
                  <h2>شكرًا لإبلاغنا</h2>
                  <p style={{ margin: "8px 0 16px" }}>
                    نقدّر لك اهتمامك، ويسعدنا لقاؤك في برامج مراس القادمة.
                    {canEdit && " وإن تغيّرت ظروفك، يمكنك تعديل الرد من هذا الرابط."}
                  </p>
                  {canEdit && <button className="o" type="button" onClick={edit}>تعديل الرد</button>}
                </div>
              )}

              <p aria-live="polite" style={{ fontSize: 14, marginTop: 12, textAlign: "center" }}>{message}</p>
            </div>
            {footer}
          </div>
        )}
      </section>
    </main>
  );
}
