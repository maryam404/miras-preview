-- ============================================================================
-- Test Suite 05: Event Reschedule -> Window & Token-Expiry Sync, Links Preserved (v3)
-- Run ONLY on an isolated local PostgreSQL / Supabase instance!
-- DO NOT run against the production project database.
--
-- Covers V3 requirement 1:
--   When event start/end are changed:
--     * rsvp_deadline_at          shifts with start delta
--     * checkin_opens_at          shifts with start delta
--     * checkin_closes_at         shifts with end delta
--     * active invite token expiry = new event end + 1 day
--     * active QR token expiry     = new checkin_closes_at (or end + 30m)
--   WITHOUT changing token_hash / token_version / raw invite links / QR tokens.
--   Also verifies cancelled invitations are excluded and invalid windows rejected.
-- ============================================================================

begin;

create or replace function pg_temp.assert_true(p_condition boolean, p_label text)
returns void
language plpgsql
as $$
begin
  if p_condition is distinct from true then
    raise exception 'FAIL: %', p_label;
  end if;
  raise notice 'PASS: %', p_label;
end;
$$;

create or replace function pg_temp.assert_eq(p_actual text, p_expected text, p_label text)
returns void
language plpgsql
as $$
begin
  if p_actual is distinct from p_expected then
    raise exception 'FAIL: % (expected=%, actual=%)',
      p_label, coalesce(p_expected, '<NULL>'), coalesce(p_actual, '<NULL>');
  end if;
  raise notice 'PASS: %', p_label;
end;
$$;

create or replace function pg_temp.assert_ts(p_actual timestamptz, p_expected timestamptz, p_label text)
returns void
language plpgsql
as $$
begin
  if p_actual is distinct from p_expected then
    raise exception 'FAIL: % (expected=%, actual=%)',
      p_label, coalesce(p_expected::text, '<NULL>'), coalesce(p_actual::text, '<NULL>');
  end if;
  raise notice 'PASS: %', p_label;
end;
$$;

create or replace function pg_temp.set_auth(
  p_role text,
  p_uid uuid default null,
  p_is_anonymous boolean default false
)
returns void
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object(
    'sub', p_uid, 'role', p_role, 'is_anonymous', p_is_anonymous
  )::text, true);
  if p_role = 'anon' then
    set local role anon;
  elsif p_role = 'authenticated' then
    set local role authenticated;
  else
    reset role;
  end if;
end;
$$;

create or replace function pg_temp.call_jsonb(p_role text, p_uid uuid, p_expr text)
returns jsonb
language plpgsql
as $$
declare v_out jsonb;
begin
  perform pg_temp.set_auth(p_role, p_uid, false);
  execute 'select (' || p_expr || ')' into v_out;
  reset role;
  return v_out;
exception when others then
  reset role;
  raise;
end;
$$;

do $$
declare
  v_super_id uuid := gen_random_uuid();
  v_event_id bigint;
  v_orig_start timestamptz := date_trunc('minute', now()) + interval '10 days';
  v_orig_end timestamptz;
  v_orig_rsvp timestamptz;
  v_orig_ci_open timestamptz;
  v_orig_ci_close timestamptz;
  v_new_start timestamptz;
  v_new_end timestamptz;
  v_new_rsvp timestamptz;
  v_new_ci_open timestamptz;
  v_new_ci_close timestamptz;
  v_inv_a_id bigint;
  v_inv_b_id bigint;
  v_inv_c_id bigint;
  v_res jsonb;
  v_rsvp jsonb;
  v_tok_a text;
  v_tok_b text;
  v_tok_c text;
  v_qr_a text;
  v_hash_a_before bytea;
  v_hash_b_before bytea;
  v_hash_qr_before bytea;
  v_hash_c_before bytea;
  v_ver_a_before integer;
  v_ver_b_before integer;
  v_ver_qr_before integer;
  v_ver_c_before integer;
  v_exp_c_before timestamptz;
  v_exp_a_invite timestamptz;
  v_exp_b_invite timestamptz;
  v_exp_qr timestamptz;
  v_hash_a_after bytea;
  v_hash_b_after bytea;
  v_hash_qr_after bytea;
  v_hash_c_after bytea;
  v_ver_a_after integer;
  v_ver_b_after integer;
  v_ver_qr_after integer;
  v_ver_c_after integer;
  v_exp_c_after timestamptz;
  v_public jsonb;
  v_reveal jsonb;
  v_row_count integer;
begin
  v_orig_end := v_orig_start + interval '6 hours';
  v_orig_rsvp := v_orig_start - interval '1 day';
  v_orig_ci_open := v_orig_start - interval '1 hour';
  v_orig_ci_close := v_orig_end + interval '30 minutes';

  insert into auth.users (id, email) values
    (v_super_id, 'super-schedule@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active) values
    (v_super_id, 'Super Schedule', 'super-schedule@example.invalid', 'super_admin', true, true);

  insert into miras_private.events (
    slug, title, start_at, end_at, rsvp_deadline_at,
    checkin_opens_at, checkin_closes_at, status
  ) values (
    'test-schedule-sync-v3', 'فعالية اختبار مزامنة المواعيد',
    v_orig_start, v_orig_end, v_orig_rsvp, v_orig_ci_open, v_orig_ci_close, 'published'
  ) returning id into v_event_id;

  -- Invitation A: confirmed (has both invite + qr tokens)
  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_create_invitation(%s, %L, %L)', v_event_id, 'ضيفة مؤكدة', 'vip'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'invitation A created');
  v_inv_a_id := (v_res ->> 'invitation_id')::bigint;
  v_tok_a := v_res ->> 'invite_token';

  v_rsvp := pg_temp.call_jsonb('anon', null,
    format('public.submit_public_rsvp(%L, %L)', v_tok_a, 'confirmed'));
  perform pg_temp.assert_eq(v_rsvp ->> 'ok', 'true', 'invitation A RSVP confirmed');
  v_qr_a := v_rsvp ->> 'qr_payload';

  -- Invitation B: pending (only invite token)
  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_create_invitation(%s, %L, %L)', v_event_id, 'ضيف منتظر', 'regular'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'invitation B created');
  v_inv_b_id := (v_res ->> 'invitation_id')::bigint;
  v_tok_b := v_res ->> 'invite_token';

  -- Invitation C: pending then cancelled (must NOT be touched by future sync)
  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_create_invitation(%s, %L, %L)', v_event_id, 'ضيف ملغى', 'regular'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'invitation C created');
  v_inv_c_id := (v_res ->> 'invitation_id')::bigint;
  v_tok_c := v_res ->> 'invite_token';

  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_cancel_invitation(%s, %L)', v_inv_c_id, 'test_cancel_before_reschedule'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'invitation C cancelled before reschedule');

  -- Capture pre-reschedule token hashes, versions, expiries
  select t.token_hash, t.token_version
    into v_hash_a_before, v_ver_a_before
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'invite' and t.revoked_at is null;

  select t.token_hash, t.token_version
    into v_hash_b_before, v_ver_b_before
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_b_id and t.token_purpose = 'invite' and t.revoked_at is null;

  select t.token_hash, t.token_version
    into v_hash_qr_before, v_ver_qr_before
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'qr' and t.revoked_at is null;

  select t.token_hash, t.token_version, t.expires_at
    into v_hash_c_before, v_ver_c_before, v_exp_c_before
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_c_id and t.token_purpose = 'invite';

  perform pg_temp.assert_true(
    v_hash_a_before is not null and v_hash_b_before is not null
    and v_hash_qr_before is not null and v_hash_c_before is not null,
    'all token hashes captured before reschedule'
  );

  -- ==========================================================================
  -- STEP 1: Move event +2 days (start and end) with no explicit windows
  -- ==========================================================================
  v_new_start := v_orig_start + interval '2 days';
  v_new_end := v_orig_end + interval '2 days';

  perform pg_temp.set_auth('authenticated', v_super_id);
  v_res := public.admin_update_event_details(
    p_event_id => v_event_id,
    p_start_at => v_new_start,
    p_end_at => v_new_end
  );
  reset role;

  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'reschedule +2 days succeeded');
  perform pg_temp.assert_eq(v_res ->> 'schedule_changed', 'true', 'reschedule flagged schedule_changed=true');
  perform pg_temp.assert_eq(v_res ->> 'invite_links_preserved', 'true',
    'reschedule explicitly reports invite_links_preserved=true');
  perform pg_temp.assert_eq(v_res ->> 'synced_invite_tokens', '2',
    'exactly 2 active invite tokens synced (cancelled C excluded)');
  perform pg_temp.assert_eq(v_res ->> 'synced_qr_tokens', '1',
    'exactly 1 active QR token synced');

  v_new_rsvp := v_orig_rsvp + interval '2 days';
  v_new_ci_open := v_orig_ci_open + interval '2 days';
  v_new_ci_close := v_orig_ci_close + interval '2 days';

  perform pg_temp.assert_ts((v_res ->> 'rsvp_deadline_at')::timestamptz, v_new_rsvp,
    'rsvp_deadline_at shifted by +2 days');
  perform pg_temp.assert_ts((v_res ->> 'checkin_opens_at')::timestamptz, v_new_ci_open,
    'checkin_opens_at shifted by +2 days');
  perform pg_temp.assert_ts((v_res ->> 'checkin_closes_at')::timestamptz, v_new_ci_close,
    'checkin_closes_at shifted by +2 days');
  perform pg_temp.assert_ts((v_res ->> 'invite_expires_at')::timestamptz, v_new_end + interval '1 day',
    'response invite_expires_at = new end + 1 day');
  perform pg_temp.assert_ts((v_res ->> 'qr_expires_at')::timestamptz, v_new_ci_close,
    'response qr_expires_at = new checkin_closes_at');

  perform pg_temp.assert_ts(
    (select e.rsvp_deadline_at from miras_private.events e where e.id = v_event_id),
    v_new_rsvp, 'stored rsvp_deadline_at synced');
  perform pg_temp.assert_ts(
    (select e.checkin_opens_at from miras_private.events e where e.id = v_event_id),
    v_new_ci_open, 'stored checkin_opens_at synced');
  perform pg_temp.assert_ts(
    (select e.checkin_closes_at from miras_private.events e where e.id = v_event_id),
    v_new_ci_close, 'stored checkin_closes_at synced');

  -- Token expiries updated
  select t.expires_at into v_exp_a_invite
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'invite' and t.revoked_at is null;
  select t.expires_at into v_exp_b_invite
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_b_id and t.token_purpose = 'invite' and t.revoked_at is null;
  select t.expires_at into v_exp_qr
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'qr' and t.revoked_at is null;

  perform pg_temp.assert_ts(v_exp_a_invite, v_new_end + interval '1 day',
    'invite token A expires_at = new end + 1 day');
  perform pg_temp.assert_ts(v_exp_b_invite, v_new_end + interval '1 day',
    'invite token B expires_at = new end + 1 day');
  perform pg_temp.assert_ts(v_exp_qr, v_new_ci_close,
    'QR token A expires_at = new checkin_closes_at');

  -- Cancelled invitation C token must remain untouched
  select t.token_hash, t.token_version, t.expires_at
    into v_hash_c_after, v_ver_c_after, v_exp_c_after
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_c_id and t.token_purpose = 'invite';
  perform pg_temp.assert_true(v_hash_c_after is not distinct from v_hash_c_before,
    'cancelled invitation C token_hash unchanged');
  perform pg_temp.assert_true(v_ver_c_after is not distinct from v_ver_c_before,
    'cancelled invitation C token_version unchanged');
  perform pg_temp.assert_ts(v_exp_c_after, v_exp_c_before,
    'cancelled invitation C expires_at NOT touched by sync');

  -- Token hashes/versions UNCHANGED (links preserved)
  select t.token_hash, t.token_version into v_hash_a_after, v_ver_a_after
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'invite' and t.revoked_at is null;
  select t.token_hash, t.token_version into v_hash_b_after, v_ver_b_after
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_b_id and t.token_purpose = 'invite' and t.revoked_at is null;
  select t.token_hash, t.token_version into v_hash_qr_after, v_ver_qr_after
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'qr' and t.revoked_at is null;

  perform pg_temp.assert_true(v_hash_a_after is not distinct from v_hash_a_before
    and v_ver_a_after is not distinct from v_ver_a_before,
    'invite token A hash/version unchanged after reschedule');
  perform pg_temp.assert_true(v_hash_b_after is not distinct from v_hash_b_before
    and v_ver_b_after is not distinct from v_ver_b_before,
    'invite token B hash/version unchanged after reschedule');
  perform pg_temp.assert_true(v_hash_qr_after is not distinct from v_hash_qr_before
    and v_ver_qr_after is not distinct from v_ver_qr_before,
    'QR token A hash/version unchanged after reschedule');

  -- Old raw invite link & QR still work without reissue
  v_public := pg_temp.call_jsonb('anon', null,
    format('public.get_public_invitation(%L)', v_tok_a));
  perform pg_temp.assert_eq(v_public ->> 'ok', 'true',
    'original guest A invite link still works after reschedule');
  perform pg_temp.assert_eq(v_public -> 'invitation' ->> 'qr_payload', v_qr_a,
    'original QR payload unchanged after reschedule');
  perform pg_temp.assert_ts((v_public -> 'event' ->> 'start_at')::timestamptz, v_new_start,
    'public invitation shows new event start');

  v_reveal := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_a_id));
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'true', 'reveal still works after reschedule');
  perform pg_temp.assert_eq(v_reveal ->> 'invite_token', v_tok_a,
    'reveal returns the SAME raw invite token (link not changed)');

  v_public := pg_temp.call_jsonb('anon', null,
    format('public.get_public_invitation(%L)', v_tok_b));
  perform pg_temp.assert_eq(v_public ->> 'ok', 'true',
    'pending invitation B link still works after reschedule');

  -- ==========================================================================
  -- STEP 2: Start-only shift +1 hour (end unchanged)
  --   -> RSVP deadline & checkin open shift; checkin close & invite expiry stay
  -- ==========================================================================
  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_update_event_details(%s, p_start_at => %L::timestamptz)',
      v_event_id, v_new_start + interval '1 hour'));

  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'start-only shift succeeded');
  perform pg_temp.assert_eq(v_res ->> 'schedule_changed', 'true', 'start-only shift flagged schedule_changed');
  perform pg_temp.assert_eq(v_res ->> 'invite_links_preserved', 'true',
    'start-only shift preserves links');

  perform pg_temp.assert_ts((v_res ->> 'rsvp_deadline_at')::timestamptz,
    v_new_rsvp + interval '1 hour', 'start-only: rsvp_deadline_at shifted by +1 hour');
  perform pg_temp.assert_ts((v_res ->> 'checkin_opens_at')::timestamptz,
    v_new_ci_open + interval '1 hour', 'start-only: checkin_opens_at shifted by +1 hour');
  perform pg_temp.assert_ts((v_res ->> 'checkin_closes_at')::timestamptz,
    v_new_ci_close, 'start-only: checkin_closes_at unchanged (tied to end)');
  perform pg_temp.assert_ts((v_res ->> 'invite_expires_at')::timestamptz,
    v_new_end + interval '1 day', 'start-only: invite expiry unchanged (tied to end)');
  perform pg_temp.assert_ts((v_res ->> 'qr_expires_at')::timestamptz,
    v_new_ci_close, 'start-only: QR expiry unchanged');

  select t.token_hash into v_hash_a_after
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'invite' and t.revoked_at is null;
  perform pg_temp.assert_true(v_hash_a_after is not distinct from v_hash_a_before,
    'start-only shift does not change invite token hash');

  -- ==========================================================================
  -- STEP 3: Explicit window overrides update windows + token expiry atomically
  -- ==========================================================================
  v_new_rsvp := v_new_start + interval '1 hour' - interval '2 hours'; -- new_start - 1 hour
  v_new_ci_open := v_new_start + interval '1 hour' - interval '30 minutes';
  v_new_ci_close := v_new_end + interval '1 hour';

  perform pg_temp.set_auth('authenticated', v_super_id);
  v_res := public.admin_update_event_details(
    p_event_id => v_event_id,
    p_rsvp_deadline_at => v_new_rsvp,
    p_checkin_opens_at => v_new_ci_open,
    p_checkin_closes_at => v_new_ci_close
  );
  reset role;

  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'explicit window override succeeded');
  perform pg_temp.assert_eq(v_res ->> 'schedule_changed', 'true', 'window override flagged schedule_changed');
  perform pg_temp.assert_ts((v_res ->> 'checkin_closes_at')::timestamptz, v_new_ci_close,
    'explicit checkin_closes_at stored');
  perform pg_temp.assert_ts((v_res ->> 'qr_expires_at')::timestamptz, v_new_ci_close,
    'QR expiry synced to explicit checkin_closes_at');
  perform pg_temp.assert_ts((v_res ->> 'invite_expires_at')::timestamptz, v_new_end + interval '1 day',
    'invite expiry remains end + 1 day after window override');

  select t.token_hash into v_hash_a_after
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'invite' and t.revoked_at is null;
  select t.token_hash into v_hash_qr_after
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'qr' and t.revoked_at is null;
  perform pg_temp.assert_true(v_hash_a_after is not distinct from v_hash_a_before
    and v_hash_qr_after is not distinct from v_hash_qr_before,
    'window override keeps all token hashes unchanged');

  -- ==========================================================================
  -- STEP 4: Invalid windows / RSVP deadlines rejected atomically
  -- ==========================================================================
  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_update_event_details(%s, p_checkin_opens_at => %L::timestamptz, p_checkin_closes_at => %L::timestamptz)',
      v_event_id, v_new_ci_close + interval '1 hour', v_new_ci_close));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'false', 'invalid check-in window rejected');
  perform pg_temp.assert_eq(v_res ->> 'code', 'invalid_checkin_window',
    'invalid check-in window code correct');

  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_update_event_details(%s, p_rsvp_deadline_at => %L::timestamptz)',
      v_event_id, v_new_end + interval '1 hour'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'false', 'RSVP deadline after end rejected');
  perform pg_temp.assert_eq(v_res ->> 'code', 'invalid_rsvp_deadline',
    'invalid RSVP deadline code correct');

  -- State unchanged after rejected updates
  perform pg_temp.assert_ts(
    (select e.checkin_closes_at from miras_private.events e where e.id = v_event_id),
    v_new_ci_close, 'rejected update left checkin_closes_at unchanged');

  -- Final link check
  v_reveal := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_b_id));
  perform pg_temp.assert_eq(v_reveal ->> 'invite_token', v_tok_b,
    'pending invitation B raw link still original after all reschedules');
end;
$$;

rollback;
