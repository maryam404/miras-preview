import { englishDigits } from "@/lib/invitation/content";

/** أجزاء الوقت كما تُعرض. كلها نصوص بأرقام إنجليزية، لأن خانة datetime-local تتبع لغة المتصفح. */
export type TimeParts = { date: string; hour: string; minute: string; half: "" | "am" | "pm" };
export const NO_TIME: TimeParts = { date: "", hour: "", minute: "", half: "" };

const two = (n: number) => String(n).padStart(2, "0");
const HOURS = Array.from({ length: 12 }, (_, i) => String(i + 1));
const MINUTES = Array.from({ length: 60 }, (_, i) => two(i));

/** يحوّل الوقت المحفوظ إلى أجزاء بتوقيت الرياض. */
export function toParts(iso: string | null): TimeParts {
  if (!iso) return NO_TIME;
  const d = new Date(Date.parse(iso) + 3 * 3600_000);
  const h = d.getUTCHours();
  return {
    date: `${two(d.getUTCDate())}/${two(d.getUTCMonth() + 1)}/${d.getUTCFullYear()}`,
    hour: String(h % 12 || 12),
    minute: two(d.getUTCMinutes()),
    half: h < 12 ? "am" : "pm",
  };
}

/** الوقت بصيغة الخادم، أو value فارغة إن كانت كل الخانات فارغة، أو سبب الرفض. */
export function fromParts(p: TimeParts): { value: string; error: string } {
  const bad = (error: string) => ({ value: "", error });
  if (!p.date && !p.hour && !p.minute && !p.half) return bad("");
  if (!p.date) return bad("اكتبي التاريخ.");
  const m = p.date.match(/^(\d{1,2})\/(\d{1,2})\/(20\d{2})$/);
  const [day, month, year] = m ? m.slice(1).map(Number) : [0, 0, 0];
  const d = new Date(Date.UTC(year, month - 1, day));
  if (!m || d.getUTCMonth() !== month - 1 || d.getUTCDate() !== day) {
    return bad("التاريخ غير صحيح. اكتبيه هكذا: 16/01/2027.");
  }
  if (!p.hour || !p.minute || !p.half) return bad("اختاري الساعة والدقيقة وص أو م.");
  const hour = (Number(p.hour) % 12) + (p.half === "pm" ? 12 : 0);
  return { value: `${year}-${two(month)}-${two(day)}T${two(hour)}:${p.minute}:00+03:00`, error: "" };
}

/** يضيف الفاصلين أثناء الكتابة، فلوحة أرقام الجوال بلا «/». */
const typeDate = (raw: string) =>
  englishDigits(raw)
    .replace(/[^\d/]/g, "")
    .replace(/^(\d{2})(\d)/, "$1/$2")
    .replace(/^(\d{1,2}\/\d{2})(\d)/, "$1/$2")
    .slice(0, 10);

export default function TimeField({ id, label, optional, value, onChange }: {
  id: string; label: string; optional?: boolean; value: TimeParts; onChange: (v: TimeParts) => void;
}) {
  const set = (part: Partial<TimeParts>) => onChange({ ...value, ...part });
  const filled = Object.values(value).some(Boolean);
  return (
    <div role="group" aria-labelledby={`${id}-l`}>
      <label id={`${id}-l`} htmlFor={id}>{label}{optional && <> <small>اختياري</small></>}</label>
      <div className="tf">
        <input id={id} type="text" inputMode="numeric" autoComplete="off" dir="ltr" placeholder="يوم/شهر/سنة"
          aria-label={`${label}، التاريخ`} value={value.date} onChange={(e) => set({ date: typeDate(e.target.value) })} />
        <span dir="ltr">
          <select id={`${id}-h`} aria-label={`${label}، الساعة`} value={value.hour} onChange={(e) => set({ hour: e.target.value })}>
            <option value="">--</option>
            {HOURS.map((h) => <option key={h}>{h}</option>)}
          </select>
          <b>:</b>
          <select id={`${id}-m`} aria-label={`${label}، الدقيقة`} value={value.minute} onChange={(e) => set({ minute: e.target.value })}>
            <option value="">--</option>
            {MINUTES.map((m) => <option key={m}>{m}</option>)}
          </select>
        </span>
        <select id={`${id}-p`} aria-label={`${label}، صباحًا أو مساءً`} value={value.half}
          onChange={(e) => set({ half: e.target.value as TimeParts["half"] })}>
          <option value="">--</option>
          <option value="am">ص</option>
          <option value="pm">م</option>
        </select>
      </div>
      {optional && filled && <button className="q tx" type="button" onClick={() => onChange(NO_TIME)}>إفراغ الوقت</button>}
    </div>
  );
}
