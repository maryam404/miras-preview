import { IS_PREVIEW, PREVIEW_BANNER_TEXT } from "@/lib/preview";

/** شريط علوي ثابت يوضّح أن الموقع نسخة تجريبية للمعاينة فقط. */
export default function PreviewBanner() {
  if (!IS_PREVIEW) return null;

  return (
    <div
      role="status"
      aria-label={PREVIEW_BANNER_TEXT}
      title={PREVIEW_BANNER_TEXT}
      className="fixed inset-x-0 top-0 z-[55] flex h-10 items-center justify-center gap-2 bg-amber-950 px-3 text-center text-[11px] font-bold text-amber-50 shadow-sm sm:text-xs"
    >
      <span aria-hidden="true" className="inline-block h-1.5 w-1.5 shrink-0 rounded-full bg-amber-300" />
      <span className="truncate">{PREVIEW_BANNER_TEXT}</span>
    </div>
  );
}
