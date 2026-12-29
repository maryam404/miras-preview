-- ============================================================================
-- Migration 01: Private Schema, Least-Privilege Baseline & Utility Functions
-- Project: مراس أثر الموسم — نظام الدعوات الإلكترونية ولوحة الإدارة والتحقق من الحضور
-- Branch: feature/miras-invitations (isolated worktree)
-- Version: v3 DRAFT — DO NOT APPLY WITHOUT EXPLICIT APPROVAL (v2 baseline preserved; no schema change required for v3)
-- ============================================================================
-- Notes:
--   1. Extensions `pgcrypto` (v1.3) and `supabase_vault` (v0.3.2) are expected
--      in schemas `extensions` and `vault` respectively.
--   2. `miras_private` MUST remain excluded from Supabase Data API (PostgREST)
--      "Exposed schemas" settings so tables are never directly reachable over REST.
--   3. All timestamps use `timestamptz` and `now()` directly — NEVER
--      `timezone('utc', now())`, which returns `timestamp without time zone`.
-- ============================================================================

create extension if not exists pgcrypto with schema extensions;

-- ----------------------------------------------------------------------------
-- 1. Create non-exposed private schema (strict least privilege)
-- ----------------------------------------------------------------------------
create schema if not exists miras_private;

comment on schema miras_private is
  'مخطط خاص غير مكشوف عبر PostgREST لتخزين جداول نظام الدعوات الإلكترونية والبيانات الحساسة والدوال الداخلية.';

-- Strictly revoke all access from public/client roles and avoid blanket service_role grants
revoke all on schema miras_private from public;
revoke all on schema miras_private from anon;
revoke all on schema miras_private from authenticated;
revoke all on schema miras_private from service_role;

alter default privileges in schema miras_private
  revoke all on tables from public, anon, authenticated, service_role;
alter default privileges in schema miras_private
  revoke all on sequences from public, anon, authenticated, service_role;
alter default privileges in schema miras_private
  revoke all on functions from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. Generic updated_at trigger function (pure TIMESTAMPTZ via now())
-- ----------------------------------------------------------------------------
create or replace function miras_private.touch_updated_at()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

revoke all on function miras_private.touch_updated_at() from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 3. Phone normalization helper (matches site rule in lib/attendance.ts)
-- ----------------------------------------------------------------------------
create or replace function miras_private.normalize_phone(p_raw text)
returns text
language plpgsql
immutable
strict
set search_path = ''
as $$
declare
  v_digits text;
begin
  v_digits := regexp_replace(btrim(p_raw), '\D+', '', 'g');
  if v_digits = '' then
    return null;
  end if;

  if v_digits ~ '^05[0-9]{8}$' then
    return '966' || substr(v_digits, 2);
  elsif v_digits ~ '^5[0-9]{8}$' then
    return '966' || v_digits;
  elsif v_digits ~ '^009665[0-9]{8}$' then
    return substr(v_digits, 3);
  elsif v_digits ~ '^9665[0-9]{8}$' then
    return v_digits;
  end if;

  if v_digits ~ '^00[1-9][0-9]{7,14}$' then
    v_digits := substr(v_digits, 3);
  end if;

  if v_digits ~ '^[1-9][0-9]{7,14}$' then
    return v_digits;
  end if;

  return null;
end;
$$;

revoke all on function miras_private.normalize_phone(text) from public, anon, authenticated, service_role;

comment on function miras_private.normalize_phone(text) is
  'تطبيع أرقام الجوال السعودية إلى 9665XXXXXXXX والدولية إلى صيغة E.164 رقمية بدون علامة +.';

-- ----------------------------------------------------------------------------
-- 4. Cryptographic token helpers (server-side only)
-- ----------------------------------------------------------------------------
create or replace function miras_private.hash_token(p_raw_token text)
returns bytea
language sql
immutable
strict
set search_path = ''
as $$
  select extensions.digest(convert_to(btrim(p_raw_token), 'UTF8'), 'sha256');
$$;

revoke all on function miras_private.hash_token(text) from public, anon, authenticated, service_role;

create or replace function miras_private.generate_secure_token(
  p_prefix text default 'inv',
  p_bytes integer default 32
)
returns text
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_b64 text;
begin
  if p_bytes < 24 or p_bytes > 64 then
    raise exception 'Token entropy must be between 24 and 64 bytes.';
  end if;

  v_b64 := encode(extensions.gen_random_bytes(p_bytes), 'base64');
  v_b64 := replace(replace(replace(rtrim(v_b64, '='), '+', '-'), '/', '_'), E'\n', '');
  return p_prefix || '_' || v_b64;
end;
$$;

revoke all on function miras_private.generate_secure_token(text, integer) from public, anon, authenticated, service_role;

comment on function miras_private.generate_secure_token(text, integer) is
  'توليد رمز عشوائي آمن (256-bit افتراضيًا) بصيغة URL-safe Base64 على مستوى الخادم باستخدام pgcrypto.';

-- ----------------------------------------------------------------------------
-- 5. Safe metadata sanitizer for audit_logs (strips any sensitive keys)
-- ----------------------------------------------------------------------------
create or replace function miras_private.scrub_audit_metadata(p_meta jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select coalesce(
    (
      select jsonb_object_agg(k, v)
      from jsonb_each(coalesce(p_meta, '{}'::jsonb)) as t(k, v)
      where lower(k) !~ '(token|secret|password|passcode|authorization|api_key|service_role|jwt|hash|vault|invite_link|qr_payload)'
    ),
    '{}'::jsonb
  );
$$;

revoke all on function miras_private.scrub_audit_metadata(jsonb) from public, anon, authenticated, service_role;
