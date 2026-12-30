"use client";

import { usePathname } from "next/navigation";
import { IS_PREVIEW, PREVIEW_BANNER_TEXT } from "@/lib/preview";
import { isPrivatePath } from "@/lib/private-paths";

/** شريط علوي ثابت يوضّح أن الموقع نسخة تجريبية للمعاينة فقط. */
export default function PreviewBanner() {
  const pathname = usePathname() || "/";
  if (!IS_PREVIEW) return null;
  // الردود على الدعوة تُحفظ في مشروع التجربة، فلا يصح عليها نص «لا يُرسل أي تسجيل»
  const text = isPrivatePath(pathname) ? "نسخة تجريبية" : PREVIEW_BANNER_TEXT;

  return (
    <div
      role="status"
      aria-label={text}
      title={text}
      className="fixed inset-x-0 top-0 z-[55] flex h-10 items-center justify-center gap-2 bg-amber-950 px-3 text-center text-[11px] font-bold text-amber-50 shadow-sm sm:text-xs"
    >
      <span aria-hidden="true" className="inline-block h-1.5 w-1.5 shrink-0 rounded-full bg-amber-300" />
      <span className="truncate">{text}</span>
    </div>
  );
}
