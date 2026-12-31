"use client";

import { useEffect, useState } from "react";
import Icon from "./Icon";

/** زر يجهز البطاقة كصورة ويحفظها، ويعرضها أيضًا للأجهزة التي تمنع الحفظ المباشر. */
export default function CardDownload({ label, id, className, make, fileName, showImage = true }: {
  label: string; id?: string; className?: string; make: () => Promise<Blob>; fileName: string;
  /** false حين تكون الصورة معروضة أصلًا فوق الزر. */
  showImage?: boolean;
}) {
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
      {showImage && url && <img src={url} alt={label} style={{ width: "100%", height: "auto", borderRadius: 16, marginTop: 10 }} />}
    </>
  );
}
