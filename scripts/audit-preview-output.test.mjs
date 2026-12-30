import assert from "node:assert/strict";
import test from "node:test";
import { auditText } from "./audit-preview-output.mjs";

const REF = "abcdefghijklmnopqrst";
const OTHER = "zyxwvutsrqponmlkjihg";
const jwt = (claims) => `eyJhbGciOiJIUzI1NiJ9.${Buffer.from(JSON.stringify(claims)).toString("base64url")}.c2lnbmF0dXJl`;
const ok = (t, ref = REF) => assert.deepEqual(auditText(t, ref), []);
const bad = (t, ref = REF) => assert.notDeepEqual(auditText(t, ref), []);

test("allows only the preview project", () => {
  ok(`"https://${REF}.supabase.co"`);
  ok("sb_publishable_abc123");
  ok(jwt({ iss: "supabase", role: "anon", ref: REF }));
  bad(`https://${OTHER}.supabase.co`);
  bad(`https://x${REF}.supabase.co`);
  bad(`https://${REF}.supabase.in`);
  bad(`https://${REF}.supabase.co`, "");
});

test("rejects the official Apps Script endpoint", () => bad("https://script.google.com/macros/s/x/exec"));

test("rejects secret keys", () => {
  bad(jwt({ iss: "supabase", role: "service_role", ref: REF }));
  bad(jwt({ iss: "supabase", role: "anon", ref: OTHER }));
  bad("sb_secret_abc");
  bad("service_role");
  bad("postgresql://postgres:x@db.example.com/postgres");
});
