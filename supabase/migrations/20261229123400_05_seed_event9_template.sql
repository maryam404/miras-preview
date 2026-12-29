-- ============================================================================
-- Migration 05: Draft Seed Template for Event #9 (لقاء الخبرات) — v3
-- Project: مراس أثر الموسم — نظام الدعوات الإلكترونية ولوحة الإدارة والتحقق من الحضور
-- Branch: feature/miras-invitations (isolated worktree)
-- Status: DRAFT ONLY — DO NOT APPLY WITHOUT EXPLICIT APPROVAL
-- ============================================================================

insert into miras_private.events (
  season_event_id,
  slug,
  title,
  event_type,
  execution_mode,
  hijri_date_label,
  gregorian_date_label,
  timezone,
  start_at,
  end_at,
  rsvp_deadline_at,
  checkin_opens_at,
  checkin_closes_at,
  status
)
values (
  9,
  'experience-sharing-2027',
  'لقاء الخبرات لجودة الخدمات بمنشآت حجاج الداخل الأقسام النسائية',
  'نقل تجربة',
  'حضوري',
  '1448/8/8 هـ',
  '16 يناير 2027',
  'Asia/Riyadh',
  '2027-01-16 10:00:00+03'::timestamptz,
  '2027-01-16 16:00:00+03'::timestamptz,
  '2027-01-15 23:59:59+03'::timestamptz,
  '2027-01-16 09:00:00+03'::timestamptz,
  '2027-01-16 16:30:00+03'::timestamptz,
  'draft'
)
on conflict (season_event_id) do nothing;

-- ============================================================================
-- POST-APPROVAL MANUAL BOOTSTRAP STEPS (run separately in Supabase SQL Editor;
-- NEVER commit actual secret values or real credentials to Git!)
-- ============================================================================
--
-- 1) Generate & store Vault HMAC secret used to derive separate QR tokens:
--    select vault.create_secret(
--      encode(extensions.gen_random_bytes(32), 'hex'),
--      'miras_qr_hmac_secret',
--      'Master HMAC key for deriving independent QR entry tokens'
--    );
--
-- 2) Disable public signups AND anonymous sign-ins in Supabase Dashboard:
--    Authentication -> Sign In / Providers:
--      - Allow new users to sign up = OFF
--      - Allow anonymous sign-ins = OFF
--
-- 3) Create the first Super Admin user via Supabase Auth Dashboard, then insert:
--    insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active)
--    values ('<AUTH_USER_UUID>'::uuid, '<ADMIN_NAME>', '<ADMIN_EMAIL>', 'super_admin', true, true);
--
-- 4) Verify `miras_private` is NOT listed under Data API "Exposed schemas".
--
-- 5) Verify `storage.buckets` visibility for `event-assets` before uploading
--    official shared non-personal artwork under `events/<event_id>/<file>.(png|jpg|webp)`.
--    (Migration uses ON CONFLICT DO NOTHING so existing private buckets stay private.)
-- 6) Before production use: run the isolated v3 test suites (`supabase/tests/`),
--    including the executable two-session concurrency runner (`03_concurrency_and_checkin_tests.mjs`)
--    and verify tests 01/02/04/05 pass on a LOCAL isolated database only.
-- 7) After event #9 is ready, update its schedule if needed via
--    `admin_update_event_details` (windows + token expiry sync automatically,
--    invite links are preserved) and publish it explicitly.
-- ============================================================================
