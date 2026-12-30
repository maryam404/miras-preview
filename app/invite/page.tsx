import type { Metadata } from "next";
import GuestPage from "@/components/invitation/GuestPage";

const ORIGIN = process.env.NEXT_PUBLIC_SITE_ORIGIN || "https://maryam404.github.io";
const TITLE = "دعوة خاصة | لقاء الخبرات";
const DESCRIPTION = "السبت 16 يناير 2027، مركز الأمل المنشود، مكة المكرمة";
// صورة عامة دون اسم: تظهر عند إرسال الرابط في واتساب
const IMAGE = `${ORIGIN}${process.env.PAGES_BASE_PATH || ""}/invitation/share.jpg`;

export const metadata: Metadata = {
  title: TITLE,
  description: DESCRIPTION,
  robots: { index: false, follow: false },
  referrer: "no-referrer",
  openGraph: {
    title: TITLE,
    description: DESCRIPTION,
    locale: "ar_SA",
    type: "website",
    images: [{ url: IMAGE, width: 1200, height: 630, type: "image/jpeg", alt: "دعوة خاصة إلى لقاء الخبرات" }],
  },
  twitter: { card: "summary_large_image", title: TITLE, description: DESCRIPTION, images: [IMAGE] },
};

export default function InvitePage() {
  return <GuestPage />;
}
