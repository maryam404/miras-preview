const BASE = process.env.NEXT_PUBLIC_BASE_PATH || "";

/** صفحتا الدعوة والإدارة: بلا إحصائيات ولا كاش ولا أزرار عائمة. الاستثناء نفسه مكتوب في public/sw.js. */
export function isPrivatePath(pathname: string): boolean {
  const path = BASE && pathname.startsWith(BASE) ? pathname.slice(BASE.length) : pathname;
  return /^\/(invite|admin)(\/|$)/.test(path);
}
