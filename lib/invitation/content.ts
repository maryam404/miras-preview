/** نصوص الدعوة المعتمدة وقواعد الجوال والتواريخ، مشتركة بين صفحة المدعو ولوحة الإدارة. */

export const SEASON_EVENT_ID = 9;
export const EVENT_NAME = "لقاء الخبرات";
export const EVENT_SUBTITLE = "لجودة الخدمات بمنشآت حجاج الداخل، الأقسام النسائية";
export const NAME_MAX = 60;

/** بداية الخط الزمني في صفحة المدعو (يوم إطلاق الدعوات). */
export const TIMELINE_START = Date.parse("2026-12-30T00:00:00+03:00");
export const TIMELINE_START_LABEL = "30 ديسمبر";

const NAME_SLOT = "{الاسم}";
const LINK_SLOT = "{الرابط}";

export const DEFAULT_TEMPLATE = `السلام عليكم ورحمة الله وبركاته

{الاسم}، حفظكم الله

يسرّنا دعوتكم وتشريفنا بحضوركم الكريم في «لقاء الخبرات» لجودة الخدمات بمنشآت حجاج الداخل، الأقسام النسائية، ضمن برنامج مراس أثر الموسم.

السبت 16 يناير 2027
من 9 صباحًا إلى 5 مساءً
مركز الأمل المنشود، مكة المكرمة

للاطلاع على دعوتكم الخاصة وتأكيد الحضور:
{الرابط}

حضوركم يشرفنا، ومشاركتكم تثري اللقاء.`;

export const fillTemplate = (template: string, name: string, link: string) =>
  template.split(NAME_SLOT).join(name).split(LINK_SLOT).join(link);

/** يستبدل رابط المدعو بخانته حتى لا يُحفظ الرابط الخام في أي مكان. */
export const hideLink = (text: string, link: string) => text.split(link).join(LINK_SLOT);

/** يحوّل رسالة مدعو إلى نص عام. الاسم يُستبدل ككلمة كاملة فقط حتى لا تتأثر كلمات تشبهه. */
export function toTemplate(text: string, name: string, link: string): string {
  const escaped = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return hideLink(text, link).replace(
    new RegExp(`(^|[^\\p{L}])${escaped}(?=[^\\p{L}]|$)`, "gu"),
    (_, before: string) => before + NAME_SLOT,
  );
}

/** رمز الدعوة بعد # فقط: هذا الجزء لا يُرسل إلى الخادم ولا يظهر في سجلاته. */
export const guestLink = (token: string) =>
  `${window.location.origin}${process.env.NEXT_PUBLIC_BASE_PATH || ""}/invite/#${token}`;

/** أرقام لوحة المفاتيح العربية والفارسية تصبح إنجليزية. */
export const englishDigits = (value: string) =>
  value.replace(/[٠-٩۰-۹]/g, (d) => String(d.charCodeAt(0) & 15));

export const cleanPhone = (value: string) =>
  englishDigits(value)
    .replace(/[^\d+]/g, "")
    .replace(/(?!^)\+/g, "");

/** 9665xxxxxxxx أو نص فارغ إن لم يكن جوالًا سعوديًا صحيحًا. */
export function normalizePhone(value: string): string {
  const m = cleanPhone(value).match(/^(?:0|966|\+966|00966)?(5\d{8})$/);
  return m ? `966${m[1]}` : "";
}

/** سبب عدم قبول الرقم، أو نص فارغ إن كان صحيحًا. */
export function phoneProblem(raw: string): string {
  const v = cleanPhone(raw);
  if (!v) return "اكتبي رقم الجوال.";
  if (normalizePhone(v)) return "";
  const prefix = ["+966", "00966", "966", "05", "5"].find((p) => v.startsWith(p));
  if (!prefix) {
    return ["+966", "00966", "05", "966"].some((p) => p.startsWith(v))
      ? "أكملي الرقم."
      : "رقم غير صحيح. يبدأ الجوال السعودي بـ 05 أو 5 أو 966.";
  }
  const rest = v.slice(prefix.length);
  if (prefix.includes("966") && rest && rest[0] !== "5") return "بعد 966 يبدأ الرقم بـ 5، دون صفر.";
  const need = prefix === "05" ? 10 : prefix === "5" ? 9 : prefix === "00966" ? 14 : 12;
  const digits = v.replace("+", "").length;
  const unit = need > 10 ? "رقمًا" : "أرقام";
  return digits < need
    ? `المتبقي ${need - digits} من ${need} ${unit}.`
    : `الرقم أطول من المطلوب. يجب أن يكون ${need} ${unit}.`;
}

const TZ = "Asia/Riyadh";
const LOCALE = "ar-SA-u-ca-gregory-nu-latn";
const part = (iso: string, options: Intl.DateTimeFormatOptions) =>
  new Intl.DateTimeFormat(LOCALE, { timeZone: TZ, ...options }).format(new Date(iso));

export const dayLabel = (iso: string) => part(iso, { day: "numeric", month: "long" });
export const weekdayLabel = (iso: string) => part(iso, { weekday: "long" });
export const fullDateLabel = (iso: string) =>
  `${weekdayLabel(iso)} ${dayLabel(iso)} ${new Intl.DateTimeFormat("en", { timeZone: TZ, year: "numeric" }).format(new Date(iso))}`;

function clock(iso: string) {
  const [h, m] = new Intl.DateTimeFormat("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit" })
    .format(new Date(iso))
    .split(":");
  const hour = Number(h);
  return { text: `${hour % 12 || 12}${m === "00" ? "" : `:${m}`}`, am: hour < 12 };
}
export const shortTime = (iso: string) => {
  const c = clock(iso);
  return `${c.text} ${c.am ? "ص" : "م"}`;
};
export const longTime = (iso: string) => {
  const c = clock(iso);
  return `${c.text} ${c.am ? "صباحًا" : "مساءً"}`;
};
export const timeRange = (start: string, end: string) => `${shortTime(start)} – ${shortTime(end)}`;
/** الوقت بالدقائق دائمًا كما في صفحات الرحلة: «11:00 ص» أو «3:00 مساءً». */
export const exactTime = (iso: string, long = false) => {
  const [h, m] = new Intl.DateTimeFormat("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit" }).format(new Date(iso)).split(":");
  const hour = Number(h);
  return `${hour % 12 || 12}:${m} ${long ? (hour < 12 ? "صباحًا" : "مساءً") : hour < 12 ? "ص" : "م"}`;
};
/** «10:00 ص – 12:00 م»، وإن اتفق الطرفان في ص أو م تُكتب مرة واحدة: «1:00 – 3:00 م». */
export const exactRange = (start: string, end: string) => {
  const from = exactTime(start), to = exactTime(end);
  return `${from.slice(-1) === to.slice(-1) ? from.slice(0, -2) : from} – ${to}`;
};
export const stampLabel = (iso: string) =>
  part(iso, { day: "numeric", month: "short", hour: "numeric", minute: "2-digit" });

/** البرنامج الزمني المختصر كما في النموذج المعتمد 1.02.1. زر التسجيل لا يعمل ولا يرتبط بأي صفحة. */
export const AGENDA: { title: string; time: string; place?: string; registration?: boolean; icon: string; dots?: [number, number, number][] }[] = [
  { title: "الاستقبال", time: "9:00 ص", icon: "M11 4H5.5v16H11M20 12H10m0 0 3.8-3.8M10 12l3.8 3.8" },
  {
    title: "ورش العمل", time: "10:00 ص – 3:00 م", place: "قاعة 1 وقاعة 2", registration: true,
    dots: [[8, 8, 2.6], [16.5, 9, 2.1]], icon: "M3 19c0-3.2 2.2-5.2 5-5.2s5 2 5 5.2M14.6 14.2c3.3-.9 6.1.9 6.1 4.3",
  },
  {
    title: "الأوراق العلمية", time: "10:30 ص – 3:00 م", place: "المسرح", registration: true,
    icon: "M6 3.5h8.5L18.5 7.5V20.5H6zM14 3.5V8h4.5M9 12h6.5M9 15.5h6.5",
  },
  {
    title: "معرض المبادرات النوعية", time: "10:00 ص – 4:00 م",
    icon: "M9.3 18h5.4M10.2 21h3.6M12 3a6 6 0 0 0-3.7 10.7c.8.7 1.2 1.3 1.2 2.3h5c0-1 .4-1.6 1.2-2.3A6 6 0 0 0 12 3z",
  },
  {
    title: "حفل التكريم", time: "4:00 – 5:00 م", place: "المسرح",
    icon: "M7.5 4h9v5a4.5 4.5 0 0 1-9 0zM7.5 5.5H4.2c0 3 1.3 4.6 3.6 4.8M16.5 5.5h3.3c0 3-1.3 4.6-3.6 4.8M12 13.5V17M8.5 20h7M9.8 20c0-1.9.8-3 2.2-3s2.2 1.1 2.2 3",
  },
];
