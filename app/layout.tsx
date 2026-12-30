import type { Metadata } from "next";
import "./globals.css";
import { handicrafts } from "./fonts";
import PWARegister from "@/components/PWARegister";
import VisitTracker from "@/components/VisitTracker";
import FloatingActions from "@/components/FloatingActions";
import PreviewBanner from "@/components/PreviewBanner";
import PublicOnly from "@/components/PublicOnly";
import { EXPORT_NOW_MS } from "@/lib/build-stamp";
import { IS_PREVIEW, PREVIEW_SHORT_NAME, PREVIEW_SITE_TITLE } from "@/lib/preview";

const BASE_PATH = process.env.PAGES_BASE_PATH || "";
const SITE_TITLE = IS_PREVIEW ? PREVIEW_SITE_TITLE : "مراس أثر الموسم | مبادرة نون متحد";
const SITE_DESCRIPTION = IS_PREVIEW
  ? "نسخة تجريبية مستقلة لمعاينة موقع مراس أثر الموسم — التسجيل والإحصائيات معطّلة."
  : "أجندة برامج وفعاليات مبادرة نون متحد بالشراكة مع جمعية علم الحج لموسم 1448هـ - 2026 - 2027م";

export const metadata: Metadata = {
  title: SITE_TITLE,
  description: SITE_DESCRIPTION,
  keywords: ["نون متحد", "مراس أثر الموسم", "جمعية علم الحج", "فعاليات", "برامج"],
  ...(IS_PREVIEW
    ? {
        robots: {
          index: false,
          follow: false,
          nocache: true,
          googleBot: {
            index: false,
            follow: false,
            noimageindex: true,
          },
        },
      }
    : {}),
  openGraph: {
    title: SITE_TITLE,
    description: SITE_DESCRIPTION,
    locale: "ar_SA",
    type: "website",
  },
};

export default function RootLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="ar" dir="rtl">
      <head>
        <link
          rel="manifest"
          href={`${BASE_PATH}/manifest.webmanifest`}
        />
        <meta name="theme-color" content="#855970" />
        <meta name="mobile-web-app-capable" content="yes" />
        <meta name="apple-mobile-web-app-capable" content="yes" />
        <meta name="apple-mobile-web-app-status-bar-style" content="#855970" />
        <meta name="apple-mobile-web-app-title" content={IS_PREVIEW ? PREVIEW_SHORT_NAME : "مراس أثر الموسم"} />
        <meta name="application-name" content={IS_PREVIEW ? PREVIEW_SHORT_NAME : "مراس أثر الموسم"} />
        <link rel="apple-touch-icon" href={`${BASE_PATH}/apple-touch-icon.png`} />
        <link rel="preconnect" href="https://fonts.googleapis.com" />
        <link rel="preconnect" href="https://fonts.gstatic.com" crossOrigin="anonymous" />
        <link
          href="https://fonts.googleapis.com/css2?family=IBM+Plex+Sans+Arabic:wght@400;500;600;700&family=Tajawal:wght@400;500;700;800;900&display=swap"
          rel="stylesheet"
        />
      </head>
      <body className={`min-h-screen bg-sand-cream ${handicrafts.variable}`}>
        <PreviewBanner />
        {/* طابع لحظة التصدير يُقرأ من أول رسم عميل فتتطابق الإمااعة حرفيًا (ثابت داخل HTML نفسه). */}
        <script
          dangerouslySetInnerHTML={{
            __html: `window.__MIRAS_NOW__=${EXPORT_NOW_MS};window.__MIRAS_PREVIEW__=${IS_PREVIEW ? "true" : "false"};`,
          }}
        />
        {children}
        <PWARegister />
        <VisitTracker />
        <PublicOnly>
          <FloatingActions />
        </PublicOnly>
      </body>
    </html>
  );
}
