import type { Metadata } from "next";
import AdminPage from "@/components/invitation/AdminPage";

export const metadata: Metadata = {
  title: "إدارة الدعوات | مراس أثر الموسم",
  robots: { index: false, follow: false },
  referrer: "no-referrer",
};

export default function Page() {
  return <AdminPage />;
}
