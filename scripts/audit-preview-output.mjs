// فحص مخرجات موقع التجربة قبل النشر.
// يسمح بعنوان مشروع Supabase التجريبي وحده (MIRAS_PREVIEW_SUPABASE_URL)، ويرفض:
// رابط Google Apps Script، وأي مشروع Supabase آخر، وأي مفتاح سري أو service_role.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const PROJECT_URL = /^https:\/\/([a-z0-9]{20})\.supabase\.co$/;

export function auditText(text, allowedRef) {
  const problems = [];
  if (/script\.google(usercontent)?\.com/i.test(text)) problems.push("Google Apps Script URL");
  for (const m of text.matchAll(/([a-z0-9.-]*)\.supabase\.(co|in|net|com|red)\b/gi)) {
    if (!allowedRef || m[1].toLowerCase() !== allowedRef || m[2].toLowerCase() !== "co") {
      problems.push(`Supabase host not allowed: ${m[0]}`);
    }
  }
  if (/sb_secret_/i.test(text)) problems.push("Supabase secret key");
  if (/sbp_[a-z0-9]{20,}/i.test(text)) problems.push("Supabase access token");
  if (/service_role/i.test(text)) problems.push("service_role");
  if (/postgres(ql)?:\/\//i.test(text)) problems.push("database connection string");
  if (/-----BEGIN [A-Z ]*PRIVATE KEY/.test(text)) problems.push("private key");
  for (const m of text.matchAll(/eyJ[A-Za-z0-9_-]{8,}\.(eyJ[A-Za-z0-9_-]{8,})\.[A-Za-z0-9_-]+/g)) {
    let claims = {};
    try {
      claims = JSON.parse(Buffer.from(m[1], "base64url").toString("utf8"));
    } catch {
      // رمز لا يُقرأ يُعامل كمرفوض
    }
    if (claims.role !== "anon" || !allowedRef || claims.ref !== allowedRef) problems.push("JWT that is not the preview project's anon key");
  }
  return [...new Set(problems)];
}

export function auditFolder(dir, allowedUrl = "") {
  const ref = allowedUrl ? allowedUrl.match(PROJECT_URL)?.[1] : "";
  if (allowedUrl && !ref) return ["MIRAS_PREVIEW_SUPABASE_URL must look like https://<project-ref>.supabase.co"];
  const problems = [];
  const walk = (d) => {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else for (const x of auditText(fs.readFileSync(p, "latin1"), ref)) problems.push(`${path.relative(dir, p)}: ${x}`);
    }
  };
  walk(dir);
  const read = (f) => (fs.existsSync(path.join(dir, f)) ? fs.readFileSync(path.join(dir, f), "utf8") : "");
  if (!read("robots.txt").includes("Disallow: /")) problems.push("robots.txt: missing Disallow: /");
  for (const f of ["index.html", "invite/index.html", "admin/index.html"]) {
    if (!read(f).includes("noindex")) problems.push(`${f}: missing noindex`);
  }
  return problems;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const problems = auditFolder(process.argv[2] || "out", process.env.MIRAS_PREVIEW_SUPABASE_URL || "");
  if (problems.length) {
    for (const p of problems) console.error(`ERROR: ${p}`);
    process.exit(1);
  }
  console.log("Preview output audit passed");
}
