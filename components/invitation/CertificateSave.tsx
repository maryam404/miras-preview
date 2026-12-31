"use client";

import { useEffect, useState } from "react";
import Icon from "./Icon";

/** متصفح داخل تطبيق مثل واتساب: كثير منها يمنع التنزيل دون أن يخبر الصفحة. */
const insideApp = (ua: string, ios: boolean) =>
  /; wv\)|WhatsApp|FBAN|FBAV|Instagram/.test(ua) || (ios && !/Safari\//.test(ua));

/**
 * يحفظ ملف الشهادة. الملف جاهز قبل الضغط حتى يقبل iPhone فتح قائمة المشاركة.
 * بعد الضغط يبقى الملف وطريقة حفظه ظاهرين، لأن الصفحة لا تعرف هل مُنع التنزيل.
 */
export default function CertificateSave({ file }: { file: File }) {
  const [url, setUrl] = useState("");
  const [device, setDevice] = useState({ ios: false, app: false, share: false });
  const [step, setStep] = useState<"" | "saved" | "help">("");

  useEffect(() => {
    const next = URL.createObjectURL(file);
    setUrl(next);
    const ua = navigator.userAgent;
    const ios = /iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1);
    setDevice({ ios, app: insideApp(ua, ios), share: Boolean(navigator.canShare?.({ files: [file] })) });
    return () => URL.revokeObjectURL(next);
  }, [file]);

  const share = async () => {
    try {
      await navigator.share({ files: [file] });
      setStep("saved");
    } catch {
      setStep("help");
    }
  };
  const download = () => {
    const a = document.createElement("a");
    a.href = url;
    a.download = file.name;
    a.click();
  };
  const save = () => {
    if (device.app && device.share) return share();
    // داخل تطبيقات iPhone يستبدل التنزيل الصفحة بالملف، فنعرض الطريقة أولًا
    if (!(device.app && device.ios)) download();
    setStep(device.app ? "help" : "saved");
  };

  return (
    <>
      <button className="y" type="button" onClick={save} disabled={!url}><Icon name="download" size={21} />تحميل الشهادة PDF</button>
      <div aria-live="polite">
        {step && (
          <div className="sv">
            <b>{step === "saved" ? "تم تجهيز الشهادة بصيغة PDF." : "إن لم يبدأ التنزيل، فاحفظ الملف بإحدى الطرق الآتية:"}</b>
            {step === "saved" && <span>إن لم تجدها في التنزيلات، فاحفظها من هنا:</span>}
            {device.share && <button className="o" type="button" onClick={share}>حفظ الملف أو مشاركته</button>}
            <a className="b o" href={url} target={device.app ? undefined : "_blank"} rel="noopener">عرض ملف الشهادة</a>
            <span>
              {device.ios
                ? "بعد عرض الملف اضغط زر المشاركة، ثم اختر «حفظ في الملفات»."
                : "بعد عرض الملف اضغط زر التنزيل أعلى الصفحة."}
              {device.app && ` وإن لم يُعرض الملف، فافتح قائمة هذه الصفحة واختر «فتح في ${device.ios ? "Safari" : "المتصفح"}»، ثم حمّل الشهادة من هناك.`}
            </span>
          </div>
        )}
      </div>
    </>
  );
}
