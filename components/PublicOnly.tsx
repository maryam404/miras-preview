"use client";

import { usePathname } from "next/navigation";
import type { ReactNode } from "react";
import { isPrivatePath } from "@/lib/private-paths";

/** يخفي محتواه في صفحتي الدعوة والإدارة. */
export default function PublicOnly({ children }: { children: ReactNode }) {
  return isPrivatePath(usePathname() || "/") ? null : <>{children}</>;
}
