/** نصوص رحلة المدعو وترتيب خطواتها كما في النموذج المعتمد. النقاط والصلاحيات تأتي من الخادم فقط. */
import { exactTime } from "./content";
import type { Journey, JourneyWorkshop, SessionKind, WorkshopRegistration } from "./types";

export type StepKey = "at" | "pre" | "post" | "ev";
export type Registered = JourneyWorkshop & { registration: WorkshopRegistration };

/** الصفحة المطلوبة عند ضغط أي زر في الرحلة. */
export type Go =
  | { view: "journey" | "program" | "invite" }
  | { view: "card"; pass: number | null }
  | { view: "form"; kind: "pre" | "post" | "ev"; workshop: number }
  | { view: "form"; kind: "ge" }
  | { view: "certificate"; workshop: number | null };

export const points = (n: number) => `${n}${n > 2 && n < 11 ? " نقاط" : " نقطة"}`;

export const STEPS: { key: StepKey; label: string; waiting: string }[] = [
  { key: "at", label: "حضور الجلسة", waiting: "بمسح بطاقة الجلسة" },
  { key: "pre", label: "الاختبار القبلي", waiting: "بعد تسجيل الحضور" },
  { key: "post", label: "الاختبار البعدي", waiting: "قبل نهاية الجلسة" },
  { key: "ev", label: "تقييم الجلسة", waiting: "بعد الاختبار البعدي" },
];
export const stepDone = (r: WorkshopRegistration, k: StepKey) =>
  ({ at: r.attended, pre: r.pre, post: r.post, ev: r.evaluated })[k];
export const nextStep = (r: WorkshopRegistration) => STEPS.find((s) => !stepDone(r, s.key));
export const stepGo = (w: number, k: StepKey): Go =>
  k === "at" ? { view: "card", pass: w } : { view: "form", kind: k, workshop: w };

export const kindLabel = (k: SessionKind) => (k === "paper" ? "ورقة علمية" : "ورشة عمل");
/** اسم قصير للأزرار: «ورشة 10:00» أو «ورقة 1:00». */
export const shortLabel = (s: { kind: SessionKind; starts_at: string }) =>
  `${s.kind === "paper" ? "ورقة" : "ورشة"} ${exactTime(s.starts_at).slice(0, -2)}`;

export const registered = (j: Journey) => j.workshops.filter((w): w is Registered => Boolean(w.registration));
/** جلسة حضرها المدعو ولم يكمل خطواتها. */
export const activeWorkshop = (j: Journey) => registered(j).find((w) => w.registration.attended && !w.registration.evaluated);
export const upcomingWorkshop = (j: Journey) => registered(j).find((w) => !w.registration.attended && !w.registration.missed);

export const evaluationTime = (j: Journey) =>
  j.evaluation.opens_at ? `الساعة ${exactTime(j.evaluation.opens_at, true)}` : "لاحقًا";

export const encouragement = (percent: number) =>
  percent >= 100 ? "اكتملت رحلتك، شكرًا لأثرك الجميل معنا"
    : percent >= 80 ? "اقتربت من النهاية، بقي القليل"
      : percent >= 60 ? "أحسنت! قطعت شوطًا رائعًا"
        : percent >= 40 ? "أنت تتقدم بثبات، واصل"
          : percent >= 20 ? "بداية موفقة، وكل خطوة تترك أثرًا"
            : "خطوة أولى جميلة، ورحلتك بدأت";

export const remainingText = (n: number) =>
  n === 1 ? "إجراء واحد" : n === 2 ? "إجراءان" : n < 11 ? `${n} إجراءات` : `${n} إجراءً`;

/** نافذة كل إنجاز: النقاط والعنوان والنص. */
export const NOTICES: Record<string, [number, string, string]> = {
  yes: [10, "تم تأكيد حضورك", "خطوتك الأولى نحو لقاء يصنع الأثر."],
  hall: [20, "سعدنا بحضورك", "بوجودك يكتمل أثر اللقاء، نتمنى لك وقتًا ثريًا."],
  at: [10, "تم تسجيل حضورك في الجلسة", "تجربة جديدة تثري خبرتك، نتمنى لك الفائدة."],
  pre: [5, "أنهيت الاختبار القبلي", "استمتع بالجلسة، وسترى الفرق بعدها."],
  post: [5, "أنهيت الاختبار البعدي", "معرفة جديدة أضفتها إلى خبرتك."],
  ev: [5, "شكرًا على تقييمك للجلسة", "رأيك يطوّر جلساتنا القادمة، وشهادتها جاهزة."],
  ge: [20, "شكرًا على تقييمك", "رأيك يصنع أثر اللقاء القادم، وشهادتك جاهزة."],
};

export const RATING_WORDS = ["", "ضعيف", "مقبول", "جيد", "جيد جدًا", "ممتاز"];
export const EVENT_RATINGS: [string, string][] = [
  ["organization", "التنظيم والاستقبال"],
  ["content", "محتوى اللقاء وفائدته"],
  ["overall", "التجربة العامة"],
];
export const WORKSHOP_RATINGS: [string, string][] = [
  ["content", "محتوى الجلسة"],
  ["trainer", "أداء المقدمة"],
];

/** سبب رفض الخادم للإجراء. */
export const REFUSALS: Record<string, string> = {
  evaluation_not_open: "لم يفتح التقييم بعد.",
  evaluation_closed: "انتهى وقت التقييم.",
  workshop_steps_pending: "أكمل خطوات جلساتك أولًا، ثم قيّم اللقاء.",
  invalid_answers: "أجب عن جميع الأسئلة أولًا.",
  invalid_ratings: "أجب عن جميع الأسئلة أولًا.",
};
export const refusal = (code?: string) => REFUSALS[code || ""] || "لم يُنفّذ الإجراء. حدّثنا الصفحة، فحاول مرة أخرى.";
