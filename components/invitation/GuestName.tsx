"use client";

import { useEffect, useRef } from "react";

/** اسم المدعو داخل مربع التصميم: يصغر حتى يتسع، ثم ينقسم على سطرين إن طال. المقاسات بوحدة cqw. */
export default function GuestName({ name, max, min }: { name: string; max: number; min: number }) {
  const ref = useRef<HTMLSpanElement>(null);

  useEffect(() => {
    const el = ref.current;
    const box = el?.parentElement;
    if (!el || !box) return;
    const fit = () => {
      const { width, height } = box.getBoundingClientRect();
      if (!width) return;
      const W = width * 0.9;
      const H = height * 0.94;
      const attempt = (from: number, to: number, wrap: boolean) => {
        el.style.whiteSpace = wrap ? "normal" : "nowrap";
        el.style.width = wrap ? `${W}px` : "auto";
        el.style.setProperty("text-wrap", "balance");
        for (let size = from; size >= to; size -= 0.1) {
          el.style.fontSize = `${size}cqw`;
          if (el.scrollWidth <= W + 1 && el.offsetWidth <= W + 1 && el.offsetHeight <= H) return true;
        }
        return false;
      };
      if (!attempt(max, min, false)) attempt(min, 1.2, true);
    };
    fit();
    document.fonts?.ready.then(fit);
    const observer = new ResizeObserver(fit);
    observer.observe(box);
    return () => observer.disconnect();
  }, [name, max, min]);

  return (
    <div className="gn">
      <span ref={ref}>{name}</span>
    </div>
  );
}
