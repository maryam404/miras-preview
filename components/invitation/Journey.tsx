"use client";

import { useEffect, useRef, useState, type FormEvent } from "react";
import { guestCall } from "@/lib/invitation/api";
import { cardFileName, drawCertificate } from "@/lib/invitation/cards";
import { exactRange, exactTime, fullDateLabel } from "@/lib/invitation/content";
import {
  activeWorkshop, encouragement, evaluationTime, EVENT_RATINGS, nextStep, NOTICES, points, RATING_WORDS, refusal, registered,
  remainingText, STEPS, stepDone, stepGo, upcomingWorkshop, WORKSHOP_RATINGS, type Go, type Registered,
} from "@/lib/invitation/journey";
import type { Certificate, GuestEvent, Journey } from "@/lib/invitation/types";
import CardDownload from "./CardDownload";

const ICONS = {
  done: "m5 12.5 4.5 4.5L19 7.5",
  now: "M14 6l-6 6 6 6",
  lock: "M7 11V8a5 5 0 0 1 10 0v3M6 11h12v9H6z",
  miss: "M6 12h12",
  clock: "M12 7v5l3 2M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18z",
};
const Mark = ({ name }: { name: keyof typeof ICONS }) => (
  <svg viewBox="0 0 24 24" width={18} height={18} fill="none" stroke="currentColor" strokeWidth={2.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
    <path d={ICONS[name]} />
  </svg>
);

function Ring({ percent }: { percent: number }) {
  return (
    <svg viewBox="0 0 120 120" role="img" aria-label={`اكتمل ${percent}% من الرحلة`}>
      <circle cx="60" cy="60" r="50" />
      <circle cx="60" cy="60" r="50" pathLength={100} strokeDasharray={`${percent} 100`} transform="rotate(-90 60 60)" />
      <text x="60" y="70" direction="ltr">{percent}%</text>
    </svg>
  );
}

/** نافذة الإنجاز. تظهر مرة واحدة، والخادم يتذكر أنها ظهرت. */
export function NoticeDialog({ notice, journey, onClose }: { notice: string; journey: Journey; onClose: () => void }) {
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const d = ref.current;
    if (d && !d.open) d.showModal();
  }, []);
  const [gained, title, text] = NOTICES[notice.split(":")[0]];
  const full = journey.percent >= 100;
  return (
    <dialog ref={ref} aria-labelledby="ht" onClose={onClose} onClick={(e) => { if (e.target === ref.current) ref.current?.close(); }}>
      <Ring percent={journey.percent} />
      <h2 id="ht">{full ? "اكتملت رحلتك" : title}</h2>
      <p id="hm">{full ? (notice === "ge" ? "شكرًا لأثرك الجميل معنا، وشهادتك جاهزة." : "شكرًا لأثرك الجميل معنا.") : text}</p>
      <p id="hp">+{points(gained)}، والمجموع {journey.points} من {journey.total}</p>
      <button id="hx" type="button" onClick={() => ref.current?.close()}>متابعة</button>
    </dialog>
  );
}

/** «خطوتك الآن» أعلى بطاقة الدخول بعد حضور القاعة. */
export function NextStep({ journey, pass, go }: { journey: Journey; pass: number | null; go: (to: Go) => void }) {
  const { evaluation: ev } = journey;
  const active = activeWorkshop(journey);
  const soon = upcomingWorkshop(journey);
  const step = active && nextStep(active.registration);
  let next: { title: string; text: string; to: Go; label: string } | null = null;
  if (active && step) next = { title: step.label, text: active.title, to: stepGo(active.id, step.key), label: step.key === "ev" ? "قيّم" : "ابدأ" };
  else if (ev.available) next = { title: "التقييم العام للقاء", text: "مفتوح الآن", to: { view: "form", kind: "ge" }, label: "قيّم" };
  else if (journey.certificate) next = { title: "شهادة حضور اللقاء", text: "جاهزة للتحميل", to: { view: "certificate", workshop: null }, label: "عرض" };
  else if (soon) next = { title: `حضور ${soon.title}`, text: `${exactRange(soon.starts_at, soon.ends_at)}، ${soon.room}`, to: { view: "card", pass: soon.id }, label: "البطاقة" };
  return (
    <div className="nx" style={{ marginBottom: 16 }}>
      {next ? (
        <>
          <small>سعدنا بحضورك، خطوتك الآن</small>
          <b>{next.title}</b>
          <small>{next.text}</small>
          {!(next.to.view === "card" && next.to.pass === pass) && <button type="button" onClick={() => go(next.to)}>{next.label}</button>}
        </>
      ) : (
        <>
          <b>سعدنا بحضورك</b>
          {ev.state === "before" && <small>التقييم العام يفتح {evaluationTime(journey)}، وبعده تصدر الشهادة.</small>}
        </>
      )}
    </div>
  );
}

function WorkshopBox({ w, now, go }: { w: Registered; now: number; go: (to: Go) => void }) {
  const r = w.registration;
  const next = nextStep(r);
  const time = exactRange(w.starts_at, w.ends_at);
  return (
    <div className="jc">
      <div className="jt">
        <span>{r.attended ? "الجلسة الحالية" : "الجلسة القادمة"}</span>
        <small>{r.attended && now < Date.parse(w.ends_at) ? "جارية الآن" : time}</small>
      </div>
      <h3>{w.title}</h3>
      <p>{w.room}، {time}</p>
      <ul>
        {STEPS.map((s) => {
          const done = stepDone(r, s.key);
          const current = s === next;
          return (
            <li key={s.key} className={done ? "d" : current ? "n" : ""}>
              <i><Mark name={done ? "done" : current ? "clock" : "lock"} /></i>
              <span>
                <b>{s.label}</b>
                {done
                  ? s.key === "post" && <small>النتيجة {r.post_score} من {r.post_total}</small>
                  : <small>{current && s.key !== "at" ? "مفتوح الآن" : s.waiting}</small>}
              </span>
              {done ? <em>مكتمل</em>
                : current ? <button type="button" onClick={() => go(stepGo(w.id, s.key))}>{s.key === "at" ? "البطاقة" : s.key === "ev" ? "قيّم" : "ابدأ"}</button>
                  : <em className="q1">قريبًا</em>}
            </li>
          );
        })}
      </ul>
    </div>
  );
}

function StepBox({ guest, event, journey, now, go }: { guest: { checked_in: boolean }; event: GuestEvent; journey: Journey; now: number; go: (to: Go) => void }) {
  const [early, setEarly] = useState(false);
  const { evaluation: ev } = journey;
  const active = activeWorkshop(journey);
  const soon = upcomingWorkshop(journey);
  const workshop = guest.checked_in ? active || (ev.available || ev.done ? undefined : soon) : undefined;
  if (workshop) return <WorkshopBox w={workshop} now={now} go={go} />;

  const box = (chip: string, title: string, text: string, button?: React.ReactNode) => (
    <div className="jc">
      <div className="jt"><span>{chip}</span></div>
      <h3>{title}</h3>
      <p>{text}</p>
      {button}
    </div>
  );
  const big = (label: string, to: Go) => <button className="bb" type="button" onClick={() => go(to)}>{label}</button>;
  const day = fullDateLabel(event.start_at).replace(/ \d{4}$/, "");

  if (!guest.checked_in) return box("الخطوة القادمة", "حضور القاعة", `${day}، يُسجَّل بمسح البطاقة`, big("بطاقة الدخول", { view: "card", pass: null }));
  if (ev.done) {
    return journey.certificate
      ? box("اكتمل", "شهادة حضور اللقاء", "جاهزة للتحميل", big("عرض الشهادة", { view: "certificate", workshop: null }))
      : box("اكتمل", "التقييم العام للقاء", "تم، شكرًا لك");
  }
  if (ev.available) return box("مفتوح الآن", "التقييم العام للقاء", "اضغط الزر، واختر النجوم، ثم أرسل. وبعدها تظهر الشهادة", big("قيّم اللقاء الآن", { view: "form", kind: "ge" }));
  if (ev.state === "closed") return box("انتهى", "التقييم العام للقاء", "انتهى وقت التقييم");
  const at = evaluationTime(journey);
  return box("الخطوة القادمة", "التقييم العام للقاء", `يفتح ${at}، وبعده تصدر الشهادة`, (
    <>
      <button className="bb lk" type="button" aria-describedby="ln" onClick={() => setEarly(true)}><Mark name="lock" />يفتح {at}</button>
      <p id="ln" aria-live="polite" style={{ marginTop: 8 }}>
        {early ? `لم يفتح التقييم بعد. ارجع إلى هذه الصفحة ${at}، وستجد الزر جاهزًا.` : `عند ${at} يتحول هذا الزر إلى «قيّم اللقاء الآن».`}
      </p>
    </>
  ));
}

export function JourneyView({ guest, event, journey, now, go }: {
  guest: { full_name: string; checked_in: boolean }; event: GuestEvent; journey: Journey; now: number; go: (to: Go) => void;
}) {
  const { evaluation: ev } = journey;
  const row = (key: string | number, state: "done" | "now" | "lock" | "miss", title: string, text: string, side: React.ReactNode, extra?: React.ReactNode) => (
    <li key={key} className={state}>
      <i><Mark name={state} /></i>
      <div><b>{title}</b><small>{text}</small>{extra}</div>
      {side}
    </li>
  );
  const gain = (n: number, ok: boolean) => <em className={ok ? "ok" : ""}>+{points(n)}</em>;
  const mine = registered(journey);
  const certificates: [number | null, string][] = [
    ...(journey.certificate ? [[null, "شهادة اللقاء"] as [null, string]] : []),
    ...mine.filter((w) => w.registration.certificate).map((w): [number, string] => [w.id, `شهادة ${w.title}`]),
  ];
  const evaluationText = ev.done ? "تم، شكرًا لك"
    : ev.available ? "مفتوح الآن"
      : ev.state === "closed" ? "انتهى وقت التقييم"
        : ev.state === "before" ? `يفتح ${evaluationTime(journey)}`
          : ev.waits_for_workshop ? "يفتح بعد إكمال خطوات ورشتك" : "يفتح بعد تسجيل حضور القاعة";

  return (
    <>
      <div className="jh">
        <p>أهلًا بك، <span>{guest.full_name}</span></p>
        <h2>رحلتي مع مراس</h2>
        <p>لقاء الخبرات لجودة الخدمات بمنشآت حجاج الداخل</p>
        <div className="rg">
          <Ring percent={journey.percent} />
          <div>
            <b>{journey.points} من {points(journey.total)}</b>
            <span>{encouragement(journey.percent)}</span>
            {journey.remaining > 0 && <small>متبقي {remainingText(journey.remaining)} لإكمال الرحلة</small>}
          </div>
        </div>
      </div>
      <StepBox guest={guest} event={event} journey={journey} now={now} go={go} />
      <h3>مسار رحلتك</h3>
      <ol className="st">
        {row("yes", "done", "تأكيد الحضور", "قبل اللقاء", gain(10, true))}
        {row("hall", guest.checked_in ? "done" : "now", "حضور القاعة الرئيسية", exactTime(event.start_at, true), gain(20, guest.checked_in))}
        {mine.map((w) => {
          const r = w.registration;
          if (r.missed) return row(w.id, "miss", w.title, "لم يُسجَّل حضورها، ولا تؤثر في شهادة اللقاء", <em>خارج الاحتساب</em>);
          const full = r.points === 25;
          const next = nextStep(r);
          return row(w.id, full ? "done" : r.points ? "now" : "lock", w.title, exactRange(w.starts_at, w.ends_at),
            <em className={full ? "ok" : ""}>{r.points && !full ? `${r.points} من 25 نقطة` : "+25 نقطة"}</em>,
            r.points > 0 && next && (ev.state === "open"
              ? <button type="button" onClick={() => go(stepGo(w.id, next.key))}>أكمل {next.label}</button>
              : <span className="ch1">قيد الإنجاز</span>));
        })}
        {row("ge", ev.done ? "done" : ev.available ? "now" : "lock", "التقييم العام للقاء", evaluationText, gain(20, ev.done),
          ev.available && <button type="button" onClick={() => go({ view: "form", kind: "ge" })}>قيّم اللقاء الآن</button>)}
        {row("ce", certificates.length ? "done" : "lock", "الشهادات الإلكترونية", certificates.length ? "جاهزة للتحميل" : "بعد استكمال المتطلبات", null,
          certificates.length > 0 && (
            <div className="cb">
              {certificates.map(([id, label]) => <button key={id ?? "g"} type="button" onClick={() => go({ view: "certificate", workshop: id })}>{label}</button>)}
            </div>
          ))}
      </ol>
      <button className="o" type="button" onClick={() => go({ view: "program" })}>البرنامج الزمني والورش</button>
      <button className="o" type="button" onClick={() => go({ view: "card", pass: null })}>بطاقات الدخول</button>
      <button className="o" type="button" onClick={() => go({ view: "invite" })}>العودة إلى صفحة الدعوة</button>
    </>
  );
}

export function ProgramView({ event, journey, now, busy, message, onRegister, onCancel, go }: {
  event: GuestEvent; journey: Journey; now: number; busy: boolean; message: string;
  onRegister: (id: number) => void; onCancel: (id: number) => void; go: (to: Go) => void;
}) {
  const { evaluation: ev } = journey;
  return (
    <>
      <p className="cr">لقاء الخبرات</p>
      <h2>البرنامج الزمني</h2>
      <div className="wk"><div><b>الاستقبال والافتتاح</b><small>{exactTime(event.start_at)}، القاعة الرئيسية</small></div></div>
      {journey.workshops.map((w) => {
        const r = w.registration;
        const ended = now >= Date.parse(w.ends_at) || r?.missed;
        const text = r ? (r.attended ? "تم تسجيل حضورك" : r.missed ? "انتهى وقت الورشة" : "تم تسجيلك، ومقعدك محفوظ")
          : ended ? "انتهى وقت الورشة"
            : w.conflict ? `تتعارض مع ${w.conflict}`
              : w.full ? (w.reserved ? "اكتمل العدد، ومقعدك محجوز كضيف خاص" : "اكتمل العدد") : "المقاعد متاحة";
        return (
          <div key={w.id} className={`wk${r ? " in" : ""}`}>
            <div>
              <b>{w.title}</b>
              <small>{exactRange(w.starts_at, w.ends_at)}، {w.room}</small>
              <small>{text}</small>
            </div>
            {r && <button type="button" onClick={() => go({ view: "card", pass: w.id })}>البطاقة</button>}
            {w.can_cancel && <button type="button" disabled={busy} aria-label={`إلغاء التسجيل في ${w.title}`} onClick={() => onCancel(w.id)}>إلغاء</button>}
            {w.can_register && <button type="button" disabled={busy} aria-label={`تسجيل في ${w.title}`} onClick={() => onRegister(w.id)}>تسجيل</button>}
          </div>
        );
      })}
      {ev.opens_at && (
        <div className="wk"><div><b>التقييم العام والشهادات</b><small>من {exactTime(ev.opens_at)}، {ev.closes_at ? `حتى ${fullDateLabel(ev.closes_at)} ${exactTime(ev.closes_at)}` : "ويبقى مفتوحًا بعد انتهاء اللقاء"}</small></div></div>
      )}
      <p className="er" aria-live="polite">{message}</p>
      {journey.workshops.some((w) => w.is_sample) && <p className="cr" style={{ marginTop: 12 }}>أسماء الورش وأوقاتها أمثلة.</p>}
      <button className="o" type="button" onClick={() => go({ view: "card", pass: null })}>بطاقات الدخول</button>
      <button className="o" type="button" onClick={() => go({ view: "journey" })}>رحلتي مع مراس</button>
    </>
  );
}

function Stars({ name, label, value, onChange }: { name: string; label: string; value: number; onChange: (v: number) => void }) {
  return (
    <fieldset>
      <legend>{label}</legend>
      <div className="sr">
        {[1, 2, 3, 4, 5].map((v) => (
          <label key={v}>
            <input type="radio" name={name} value={v} checked={value === v} onChange={() => onChange(v)} aria-label={`${v} من 5، ${RATING_WORDS[v]}`} />
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2.8l2.85 5.8 6.4.93-4.63 4.5 1.1 6.37L12 17.4l-5.72 3 1.1-6.37-4.63-4.5 6.4-.93z" /></svg>
          </label>
        ))}
        <output>{RATING_WORDS[value]}</output>
      </div>
    </fieldset>
  );
}

type FormTarget = Extract<Go, { view: "form" }>;

/** الاختبار القبلي والبعدي، وتقييم الورشة، والتقييم العام. */
export function JourneyForm({ target, journey, token, busy, message, onSubmit, onClosed, go }: {
  target: FormTarget; journey: Journey; token: string; busy: boolean; message: string;
  onSubmit: (name: string, args: object) => void; onClosed: () => void; go: (to: Go) => void;
}) {
  const [questions, setQuestions] = useState<{ prompt: string; options: string[] }[] | null>(null);
  const [answers, setAnswers] = useState<Record<string, number>>({});
  const [comment, setComment] = useState("");
  const [error, setError] = useState("");
  const [attempt, setAttempt] = useState(0);
  const isTest = target.kind === "pre" || target.kind === "post";
  const workshopId = target.kind === "ge" ? null : target.workshop;
  const workshop = journey.workshops.find((w) => w.id === workshopId);
  const closed = useRef(onClosed);
  closed.current = onClosed;

  useEffect(() => {
    if (!isTest) return;
    let live = true;
    setError("");
    guestCall<{ ok: boolean; code?: string; questions?: { prompt: string; options: string[] }[] }>("get_public_workshop_test", {
      p_invite_token: token, p_workshop_id: workshopId, p_phase: target.kind,
    }).then((r) => {
      if (!live) return;
      if (r.ok && r.questions) setQuestions(r.questions);
      else if (r.code === "test_unavailable") setError("لم تُجهّز أسئلة هذه الورشة بعد.");
      else closed.current();
    }, () => { if (live) setError("تعذر فتح الأسئلة. تحقق من الاتصال وحاول مرة أخرى."); });
    return () => { live = false; };
  }, [isTest, target.kind, token, workshopId, attempt]);

  const ratings = target.kind === "ge" ? EVENT_RATINGS : WORKSHOP_RATINGS;
  const title = target.kind === "ge" ? "التقييم العام للقاء"
    : target.kind === "ev" ? `تقييم ${workshop?.title}`
      : `${target.kind === "pre" ? "الاختبار القبلي" : "الاختبار البعدي"}، ${workshop?.title}`;
  const hint = target.kind === "ge" ? "سعدنا بحضورك، وتقييمك آخر خطوة قبل الشهادة"
    : isTest ? (workshop?.is_sample ? "أسئلة أمثلة" : "") : "لا يستغرق دقيقة";
  const pick = (key: string, v: number) => { setAnswers((a) => ({ ...a, [key]: v })); setError(""); };

  const submit = (e: FormEvent) => {
    e.preventDefault();
    const keys = isTest ? (questions || []).map((_, i) => String(i)) : ratings.map(([k]) => k);
    if (!keys.length || keys.some((k) => answers[k] === undefined)) return setError("أجب عن جميع الأسئلة أولًا.");
    if (isTest) onSubmit("submit_public_workshop_test", { p_workshop_id: workshopId, p_phase: target.kind, p_answers: keys.map((k) => answers[k]) });
    else onSubmit("submit_public_evaluation", { p_ratings: Object.fromEntries(keys.map((k) => [k, answers[k]])), p_comment: comment.trim() || null, p_workshop_id: workshopId });
  };

  const waiting = isTest && !questions;
  return (
    <>
      <p className="cr">{hint}</p>
      <h2>{title}</h2>
      <form onSubmit={submit} noValidate>
        {waiting && !error && <p className="cr" aria-live="polite">نفتح الأسئلة…</p>}
        {isTest
          ? questions?.map((q, i) => (
            <fieldset key={q.prompt}>
              <legend>{q.prompt}</legend>
              {q.options.map((o, k) => (
                <label key={o}><input type="radio" name={`q${i}`} checked={answers[i] === k} onChange={() => pick(String(i), k)} />{o}</label>
              ))}
            </fieldset>
          ))
          : (
            <>
              {ratings.map(([key, label]) => <Stars key={key} name={key} label={label} value={answers[key] || 0} onChange={(v) => pick(key, v)} />)}
              <label htmlFor="fc">كلمة أو اقتراح <small>اختياري</small></label>
              <textarea id="fc" rows={3} maxLength={500} value={comment} onChange={(e) => setComment(e.target.value)} />
            </>
          )}
        <p className="er" aria-live="polite">{error || message}</p>
        {waiting && error
          ? <button className="y" type="button" onClick={() => setAttempt(attempt + 1)}>إعادة المحاولة</button>
          : <button className="y" type="submit" disabled={busy || waiting}>إرسال</button>}
        <button className="o" type="button" onClick={() => go({ view: "journey" })}>لاحقًا</button>
      </form>
    </>
  );
}

export function CertificateView({ workshop, token, onClosed, go }: { workshop: number | null; token: string; onClosed: () => void; go: (to: Go) => void }) {
  const [certificate, setCertificate] = useState<Certificate | null>(null);
  const [image, setImage] = useState("");
  const [error, setError] = useState("");
  const closed = useRef(onClosed);
  closed.current = onClosed;

  useEffect(() => {
    let live = true;
    let url = "";
    (async () => {
      try {
        const r = await guestCall<{ ok: boolean; certificate?: Certificate }>("get_public_certificate", { p_invite_token: token, p_workshop_id: workshop });
        if (!live) return;
        if (!r.ok || !r.certificate) return closed.current();
        const blob = await drawCertificate(r.certificate);
        if (!live) return;
        url = URL.createObjectURL(blob);
        setCertificate(r.certificate);
        setImage(url);
      } catch {
        if (live) setError("تعذر عرض الشهادة. تحقق من الاتصال وحاول مرة أخرى.");
      }
    })();
    return () => {
      live = false;
      if (url) URL.revokeObjectURL(url);
    };
  }, [token, workshop]);

  return (
    <div style={{ textAlign: "center" }}>
      {certificate?.is_sample && <p className="cr">مثال: نموذج شهادة، يُستبدل بالتصميم المعتمد</p>}
      <h2>{certificate ? "الشهادة جاهزة" : "نجهز الشهادة…"}</h2>
      {image && <img src={image} alt={`شهادة باسم ${certificate?.full_name}`} style={{ width: "100%", height: "auto", borderRadius: 12, border: "1px solid #e4d6cb" }} />}
      <p className="er" aria-live="polite">{error}</p>
      <div className="tw">
        {certificate && <CardDownload label="تحميل الشهادة" className="y" showImage={false} make={() => drawCertificate(certificate)} fileName={cardFileName(certificate.heading, certificate.full_name)} />}
        <button className="o" type="button" onClick={() => go({ view: "journey" })}>رحلتي مع مراس</button>
      </div>
    </div>
  );
}
