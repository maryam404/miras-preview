/**
 * إعداد النسخة التجريبية (المعاينة المستقلة).
 * - NEXT_PUBLIC_MIRAS_PREVIEW=1 يُفعّل وضع المعاينة وقت البناء.
 * - في المعاينة تُعطَّل كل اتصالات التسجيل والإحصائيات، وتُعزل مفاتيح
 *   التخزين المحلي ببادئة خاصة لأن المعاينة تشترك في الأصل (origin) مع الموقع الرسمي
 *   على نطاق GitHub Pages.
 */
// هذا المستودع مخصص للمعاينة فقط: الوضع التجريبي مثبت دائمًا.
export const IS_PREVIEW = true;

/** بادئة مفاتيح التخزين المحلي الخاصة بالمعاينة فقط (لا تُستخدم في الموقع الرسمي). */
export const PREVIEW_STORAGE_PREFIX = "MIRAS_PREVIEW_";

/** يمنع تداخل مفاتيح المعاينة مع مفاتيح الموقع الرسمي على النطاق نفسه. */
export function storageKey(key: string): string {
  return IS_PREVIEW ? `${PREVIEW_STORAGE_PREFIX}${key}` : key;
}

/** نص الشريط العلوي الواضح الذي يميز النسخة التجريبية. */
export const PREVIEW_BANNER_TEXT = "نسخة تجريبية — لا يُرسل أي تسجيل أو إحصائيات";

/** عنوان الصفحة والاسم المختصر في نسخة المعاينة. */
export const PREVIEW_SITE_TITLE = "مراس أثر الموسم — نسخة تجريبية";
export const PREVIEW_SHORT_NAME = "مراس تجريبي";
