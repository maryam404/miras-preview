"use client";

import "./invitation.css";
import { useCallback, useEffect, useRef, useState } from "react";
import { guestCall } from "@/lib/invitation/api";
import { cardFileName, drawEntryCard, drawInvitation, hallPass, INVITE_IMAGE, qrDataUrl, TOP_IMAGE, VIP_SHAPE, type EntryPass } from "@/lib/invitation/cards";
import { dayLabel, EVENT_NAME, EVENT_SUBTITLE, exactRange, fullDateLabel, timeRange, TIMELINE_START, TIMELINE_START_LABEL, weekdayLabel } from "@/lib/invitation/content";
import { refusal, registered, type Go, type Registered } from "@/lib/invitation/journey";
import type { GuestEvent, GuestInvitation, GuestResponse, Journey } from "@/lib/invitation/types";
import { IS_PREVIEW } from "@/lib/preview";
import { APP_VERSION } from "@/lib/version";
import CardDownload from "./CardDownload";
import GuestName from "./GuestName";
import Icon from "./Icon";
import { CertificateView, JourneyForm, JourneyView, NextStep, NoticeDialog, ProgramView } from "./Journey";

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

function EntryCard({ guest, event, journey, workshop, now, go, onEdit }: {
  guest: GuestInvitation; event: GuestEvent; journey: Journey | null; workshop?: Registered; now: number; go: (to: Go) => void; onEdit?: () => void;
}) {
  const opens = event.checkin_opens_at ? Date.parse(event.checkin_opens_at) : 0;
  const closes = Date.parse(event.checkin_closes_at || event.end_at);
  const reg = workshop?.registration;
  const pass: EntryPass = workshop
    ? {
      title: workshop.title,
      subtitle: `ضمن ${EVENT_NAME}`,
      qr: workshop.registration.qr_payload,
      activation: "يتفعّل بعد تسجيل حضور القاعة",
      time: exactRange(workshop.starts_at, workshop.ends_at),
      place: workshop.room,
    }
    : hallPass(guest, event);
  const status = reg
    ? reg.attended ? "تم تسجيل حضور الورشة"
      : reg.missed ? "انتهى وقت الورشة"
        : guest.checked_in ? "الباركود مفعّل، أبرزه عند غرفة الورشة" : "يتفعّل بعد تسجيل حضور القاعة"
    : guest.checked_in ? "تم تسجيل حضورك في القاعة"
      : now >= closes || !guest.qr_payload ? "انتهت صلاحية الباركود"
        : now >= opens ? "الباركود مفعّل، أبرزه عند الاستقبال" : "يتفعّل الباركود يوم اللقاء بعد";
  const mine = journey ? registered(journey) : [];

  return (
    <div className="tkp">
      {journey && guest.checked_in && <NextStep journey={journey} pass={workshop?.id ?? null} go={go} />}
      {mine.length > 0 && (
        <div className="pk" role="group" aria-label="البطاقات">
          <button type="button" aria-pressed={!workshop} onClick={() => go({ view: "card", pass: null })}>القاعة</button>
          {mine.map((w) => <button key={w.id} type="button" aria-pressed={w.id === workshop?.id} onClick={() => go({ view: "card", pass: w.id })}>{w.title}</button>)}
        </div>
      )}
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
          <h2>{pass.title}</h2>
          <p>{pass.subtitle}</p>
        </div>
        <div className="tb">
          {pass.qr && <img src={qrDataUrl(pass.qr)} width={186} height={186} alt={workshop ? `باركود ${workshop.title} الخاص بك` : "باركود الدخول الخاص بك"} />}
          <div className="av" style={{ marginTop: 12 }}>
            <p>{status}</p>
            {!workshop && !guest.checked_in && now < opens && <Countdown to={opens} now={now} />}
          </div>
        </div>
        <div className="tc">
          <dl>
            <div className="f"><dt>الاسم</dt><dd>{guest.full_name}</dd></div>
            {guest.phone_masked && <div><dt>رقم الجوال</dt><dd dir="ltr" style={{ textAlign: "right" }}>{guest.phone_masked}</dd></div>}
            <div><dt>الموعد</dt><dd>{fullDateLabel(event.start_at)}</dd></div>
            <div><dt>الوقت</dt><dd>{pass.time}</dd></div>
            {pass.place && <div><dt>المكان</dt><dd>{pass.place}</dd></div>}
          </dl>
        </div>
      </div>
      <div style={{ marginTop: 22 }}>
        <CardDownload key={workshop?.id ?? "hall"} label="تحميل البطاقة" className="y" make={() => drawEntryCard(guest, event, pass)}
          fileName={cardFileName(workshop ? `بطاقة ${workshop.title}` : "بطاقة دخول لقاء الخبرات", guest.full_name)} />
      </div>
      {journey && (
        <div className="two2">
          <button type="button" onClick={() => go({ view: "program" })}>البرنامج الزمني</button>
          <button type="button" onClick={() => go({ view: "journey" })}>رحلتي مع مراس</button>
        </div>
      )}
      <div className="tw">
        <button className="o" type="button" onClick={() => go({ view: "invite" })}>العودة إلى صفحة الدعوة</button>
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

/** الصفحة المفتوحة تتحدث وحدها بعد مسح البطاقة: وقت اللقاء، وفي موقع التجربة دائمًا. */
const LIVE_REFRESH_MS = 5000;

type Reply = "ask" | "apology" | "done";

export default function GuestPage() {
  const now = useNow();
  const token = useRef("");
  const [problem, setProblem] = useState("");
  const [guest, setGuest] = useState<GuestInvitation | null>(null);
  const [event, setEvent] = useState<GuestEvent | null>(null);
  const [journey, setJourney] = useState<Journey | null>(null);
  const [page, setPage] = useState<Go>({ view: "invite" });
  const [notice, setNotice] = useState("");
  const [reply, setReply] = useState<Reply>("done");
  const [note, setNote] = useState("");
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");
  const askRef = useRef<HTMLDivElement>(null);

  /** يتجاهل الرد الأقدم إن بدأ بعده إجراء أحدث. */
  const turn = useRef(0);
  /** نوافذ ظهرت ولم يصل تأكيد ظهورها إلى الخادم بعد. */
  const shown = useRef(new Set<string>());
  /** حضور القاعة كما كان في آخر رد: null قبل أول رد. */
  const wasPresent = useRef<boolean | null>(null);

  const apply = useCallback((r: Extract<GuestResponse, { ok: true }>) => {
    const g = r.invitation;
    setProblem("");
    setGuest(g);
    setEvent(r.event);
    setJourney(r.journey ?? null);
    // بعد مسح بطاقة القاعة، وعند فتح الرابط بعده، تكون الرحلة أول ما يظهر
    if (g.checked_in && !wasPresent.current && r.journey) setPage({ view: "journey" });
    if (g.rsvp_status !== "confirmed") {
      shown.current.clear();
      setPage({ view: "invite" });
    }
    wasPresent.current = g.checked_in;
  }, []);

  const load = useCallback(async (quiet = false) => {
    if (!token.current) return setProblem("invalid_token");
    const mine = ++turn.current;
    try {
      const r = await guestCall<GuestResponse>("get_public_journey", { p_invite_token: token.current });
      if (mine !== turn.current) return;
      if (!r.ok) {
        setGuest(null);
        return setProblem(PROBLEMS[r.code] ? r.code : "event_unavailable");
      }
      apply(r);
    } catch {
      if (!quiet && mine === turn.current) setProblem("network");
    }
  }, [apply]);

  useEffect(() => {
    const open = () => {
      token.current = readToken();
      setGuest(null);
      setProblem("");
      setJourney(null);
      setNotice("");
      setPage({ view: "invite" });
      shown.current.clear();
      wasPresent.current = null;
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
  const live = IS_PREVIEW || Boolean(event && now >= Date.parse(event.checkin_opens_at || event.start_at) && now < Date.parse(event.end_at));
  useEffect(() => {
    if (!live || !confirmed || busy) return;
    const id = window.setInterval(() => {
      if (document.visibilityState === "visible") load(true);
    }, LIVE_REFRESH_MS);
    return () => window.clearInterval(id);
  }, [live, confirmed, busy, load]);

  const go = useCallback((to: Go) => {
    setPage(to);
    setReply("done");
    setMessage("");
    window.scrollTo(0, 0);
  }, []);

  // نافذة واحدة في كل مرة، ولا تقطع اختبارًا أو تقييمًا مفتوحًا
  const waiting = journey?.notices.find((k) => !shown.current.has(k)) || "";
  useEffect(() => {
    if (!waiting || notice || busy || page.view === "form") return;
    const key = waiting;
    shown.current.add(key);
    setNotice(key);
    if (key.startsWith("at:")) go({ view: "journey" });
    turn.current++;
    guestCall("ack_public_notice", { p_invite_token: token.current, p_key: key }).then(() => {
      turn.current++;
      setJourney((j) => j && { ...j, notices: j.notices.filter((k) => k !== key) });
      shown.current.delete(key);
    }, () => undefined);
  }, [waiting, notice, busy, page.view, go]);

  /** إجراء في الرحلة: الخادم يقرر، ويعيد الرحلة كاملة بعده. */
  const act = async (name: string, args: object, after?: (r: Extract<GuestResponse, { ok: true }>) => Go) => {
    setBusy(true);
    setMessage("");
    turn.current++;
    try {
      const r = await guestCall<GuestResponse>(name, { p_invite_token: token.current, ...args });
      if (r.ok) {
        apply(r);
        if (after) go(after(r));
      } else {
        await load(true);
        setMessage(refusal(r.code));
      }
    } catch {
      setMessage("لم يصل طلبك. تحقق من الاتصال وحاول مرة أخرى.");
    }
    setBusy(false);
  };

  const send = async (status: "confirmed" | "declined") => {
    setBusy(true);
    setMessage("");
    turn.current++;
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
        if (status === "confirmed") go({ view: "card", pass: null });
        else setReply("done");
        await load(true);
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
    setPage({ view: "invite" });
    setMessage("");
    setReply("ask");
    window.setTimeout(() => askRef.current?.scrollIntoView({ block: "center" }), 0);
  };

  const back = () => { go({ view: "journey" }); load(true); };
  const inJourney = journey && (page.view === "journey" || page.view === "program" || page.view === "form" || page.view === "certificate");

  return (
    <main className={root}>
      <section id="guest">
        {inJourney ? (
          <div className="pn" id="px">
            {page.view === "journey" && <JourneyView guest={guest} event={event} journey={journey} now={now} go={go} />}
            {page.view === "program" && (
              <ProgramView event={event} journey={journey} now={now} busy={busy} message={message} go={go}
                onRegister={(id) => act("register_public_workshop", { p_workshop_id: id })}
                onCancel={(id) => act("cancel_public_workshop", { p_workshop_id: id })} />
            )}
            {page.view === "form" && (
              <JourneyForm key={JSON.stringify(page)} target={page} journey={journey} token={token.current} busy={busy} message={message} onClosed={back} go={go}
                onSubmit={(name, args) => act(name, args, (r) => {
                  const ready = page.kind === "ge" ? r.journey?.certificate : r.journey?.workshops.find((w) => w.id === page.workshop)?.registration?.certificate;
                  if ((page.kind === "ge" || page.kind === "ev") && ready) return { view: "certificate", workshop: page.kind === "ge" ? null : page.workshop };
                  return { view: "journey" };
                })} />
            )}
            {page.view === "certificate" && <CertificateView key={page.workshop ?? "event"} workshop={page.workshop} token={token.current} onClosed={back} go={go} />}
            {footer}
          </div>
        ) : page.view === "card" && guest.rsvp_status === "confirmed" ? (
          <>
            <EntryCard guest={guest} event={event} journey={journey} now={now} go={go} onEdit={canEdit ? edit : undefined}
              workshop={journey ? registered(journey).find((w) => w.id === page.pass) : undefined} />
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
                  <div className="tw">
                    {journey && guest.checked_in && <button className="y" type="button" onClick={() => go({ view: "journey" })}>رحلتي مع مراس</button>}
                    <button className={journey && guest.checked_in ? "o" : "y"} type="button" onClick={() => go({ view: "card", pass: null })}>فتح بطاقة الدخول</button>
                  </div>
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
      {notice && journey && <NoticeDialog key={notice} notice={notice} journey={journey} onClose={() => setNotice("")} />}
    </main>
  );
}
