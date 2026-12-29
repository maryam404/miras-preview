-- ============================================================================
-- Test Suite 01: Security, Roles, Permissions & Storage Path Validation (v3)
-- Run ONLY on an isolated local PostgreSQL / Supabase instance!
-- DO NOT run against the production project database.
--
-- v3 notes:
--   - All assertions are NULL-safe (`IS DISTINCT FROM` / `IS TRUE`) so a NULL
--     result can NEVER be treated as a passing test.
--   - Storage tests use the REAL generated event IDs (never a hardcoded `9`),
--     and cover cross-event scoping for event managers.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- Test helpers (transaction-local temp schema only)
-- ----------------------------------------------------------------------------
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

-- Switch simulated Supabase JWT claims + role (restored by caller with reset role)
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
    'sub', p_uid,
    'role', p_role,
    'is_anonymous', p_is_anonymous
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

-- Execute a jsonb expression as a simulated role and always restore role
create or replace function pg_temp.call_jsonb(
  p_role text,
  p_uid uuid,
  p_expr text
)
returns jsonb
language plpgsql
as $$
declare
  v_out jsonb;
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

-- Execute a boolean expression as a simulated role and always restore role
create or replace function pg_temp.call_bool(
  p_role text,
  p_uid uuid,
  p_expr text
)
returns boolean
language plpgsql
as $$
declare
  v_out boolean;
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

-- NULL-safe permission denial assertion: MUST raise SQLSTATE 42501
-- Execute the tested expression itself (top-level SELECT target) so PostgreSQL
-- cannot optimize it away as an unused subquery column.
create or replace function pg_temp.assert_denied(
  p_role text,
  p_uid uuid,
  p_expr text,
  p_label text,
  p_is_anonymous boolean default false
)
returns void
language plpgsql
as $$
declare
  v_blocked boolean := false;
  v_state text;
  v_msg text;
begin
  perform pg_temp.set_auth(p_role, p_uid, p_is_anonymous);
  begin
    execute 'select (' || p_expr || ')';
  exception when others then
    v_state := sqlstate;
    v_msg := sqlerrm;
    if sqlstate = '42501' then
      v_blocked := true;
    end if;
  end;
  reset role;

  if v_blocked is distinct from true then
    raise exception 'FAIL: % (expected SQLSTATE 42501, got %: %)',
      p_label, coalesce(v_state, 'NO_ERROR'), coalesce(v_msg, 'no exception');
  end if;
  raise notice 'PASS: %', p_label;
end;
$$;

-- ----------------------------------------------------------------------------
-- Test 1: `anon` and `authenticated` cannot query `miras_private` tables directly
-- ----------------------------------------------------------------------------
do $$
declare
  v_blocked boolean;
begin
  perform pg_temp.set_auth('anon', null, false);
  v_blocked := false;
  begin
    perform 1 from miras_private.invitations limit 1;
  exception when insufficient_privilege then
    v_blocked := true;
  end;
  reset role;
  perform pg_temp.assert_true(v_blocked, 'anon blocked from miras_private.invitations');

  perform pg_temp.set_auth('authenticated', gen_random_uuid(), false);
  v_blocked := false;
  begin
    perform 1 from miras_private.invitation_tokens limit 1;
  exception when insufficient_privilege then
    v_blocked := true;
  end;
  reset role;
  perform pg_temp.assert_true(v_blocked, 'authenticated blocked from miras_private.invitation_tokens');
end;
$$;

-- ----------------------------------------------------------------------------
-- Test 2: Anonymous JWT session rejected even if role = authenticated
-- ----------------------------------------------------------------------------
do $$
declare
  v_uid uuid := gen_random_uuid();
  v_blocked boolean := false;
begin
  perform pg_temp.set_auth('authenticated', v_uid, true);
  begin
    perform public.admin_get_my_profile();
  exception when insufficient_privilege then
    v_blocked := true;
  end;
  reset role;
  perform pg_temp.assert_true(v_blocked, 'anonymous JWT rejected by admin_get_my_profile');
end;
$$;

-- ----------------------------------------------------------------------------
-- Test 3: `viewer` (stats officer) can read stats/report ONLY; denied lists/reveal/mutations/audit
-- ----------------------------------------------------------------------------
do $$
declare
  v_viewer_id uuid := gen_random_uuid();
  v_event_id bigint;
  v_inv_id bigint;
  v_report jsonb;
  v_stats jsonb;
begin
  insert into miras_private.events (
    slug, title, start_at, end_at, rsvp_deadline_at,
    checkin_opens_at, checkin_closes_at, status
  ) values (
    'test-security-viewer', 'فعالية اختبار صلاحيات العارض',
    now() - interval '1 hour', now() + interval '2 hours', now() + interval '1 hour',
    now() - interval '2 hours', now() + interval '3 hours', 'published'
  ) returning id into v_event_id;

  insert into miras_private.invitations (event_id, reference_code, full_name, guest_category)
  values (v_event_id, miras_private.next_reference_code(v_event_id), 'ضيفة اختبار', 'regular')
  returning id into v_inv_id;

  insert into auth.users (id, email) values (v_viewer_id, 'viewer-test@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active)
  values (v_viewer_id, 'Stats Viewer Test', 'viewer-test@example.invalid', 'viewer', true, true);

  v_report := pg_temp.call_jsonb('authenticated', v_viewer_id,
    format('public.admin_get_event_report(%s)', v_event_id));
  perform pg_temp.assert_true((v_report ? 'rate_definitions') is true,
    'viewer allowed admin_get_event_report');

  v_stats := pg_temp.call_jsonb('authenticated', v_viewer_id,
    format('public.admin_get_event_stats(%s)', v_event_id));
  perform pg_temp.assert_true((v_stats ? 'total_invitations') is true,
    'viewer allowed admin_get_event_stats');

  perform pg_temp.assert_denied('authenticated', v_viewer_id,
    format('public.admin_list_invitations(%s)', v_event_id),
    'viewer denied admin_list_invitations');
  perform pg_temp.assert_denied('authenticated', v_viewer_id,
    format('public.admin_list_audit_logs(%s)', v_event_id),
    'viewer denied admin_list_audit_logs');
  perform pg_temp.assert_denied('authenticated', v_viewer_id,
    format('public.admin_list_checkins(%s)', v_event_id),
    'viewer denied admin_list_checkins');
  perform pg_temp.assert_denied('authenticated', v_viewer_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_id),
    'viewer denied admin_reveal_invitation_link');
  perform pg_temp.assert_denied('authenticated', v_viewer_id,
    format('public.admin_cancel_invitation(%s)', v_inv_id),
    'viewer denied admin_cancel_invitation');
  perform pg_temp.assert_denied('authenticated', v_viewer_id,
    'public.admin_list_admin_users()',
    'viewer denied admin_list_admin_users');
end;
$$;

-- ----------------------------------------------------------------------------
-- Test 4: `checkin_staff` cannot call manual reference check-in (removed), reveal, or invite list
-- ----------------------------------------------------------------------------
do $$
declare
  v_staff_id uuid := gen_random_uuid();
  v_event_id bigint;
  v_inv_id bigint;
  v_fn_exists boolean;
begin
  select exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'manual_checkin_by_reference'
  ) into v_fn_exists;
  perform pg_temp.assert_true(v_fn_exists is false, 'manual_checkin_by_reference removed');

  insert into miras_private.events (
    slug, title, start_at, end_at, rsvp_deadline_at,
    checkin_opens_at, checkin_closes_at, status
  ) values (
    'test-security-staff', 'فعالية اختبار موظفة الاستقبال',
    now() - interval '1 hour', now() + interval '2 hours', now() + interval '1 hour',
    now() - interval '2 hours', now() + interval '3 hours', 'published'
  ) returning id into v_event_id;

  insert into miras_private.invitations (event_id, reference_code, full_name, guest_category)
  values (v_event_id, miras_private.next_reference_code(v_event_id), 'ضيفة اختبار', 'regular')
  returning id into v_inv_id;

  insert into auth.users (id, email) values (v_staff_id, 'checkin-test@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active)
  values (v_staff_id, 'Checkin Staff Test', 'checkin-test@example.invalid', 'checkin_staff', true, true);

  perform pg_temp.assert_denied('authenticated', v_staff_id,
    format('public.admin_list_invitations(%s)', v_event_id),
    'checkin_staff denied admin_list_invitations');
  perform pg_temp.assert_denied('authenticated', v_staff_id,
    format('public.admin_list_checkins(%s)', v_event_id),
    'checkin_staff denied admin_list_checkins');
  perform pg_temp.assert_denied('authenticated', v_staff_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_id),
    'checkin_staff denied admin_reveal_invitation_link');
  perform pg_temp.assert_denied('authenticated', v_staff_id,
    format('public.admin_reissue_invitation_link(%s)', v_inv_id),
    'checkin_staff denied admin_reissue_invitation_link');
end;
$$;

-- ----------------------------------------------------------------------------
-- Test 5: Storage path validation using REAL generated event IDs + cross-event scoping
-- ----------------------------------------------------------------------------
do $$
declare
  v_super_id uuid := gen_random_uuid();
  v_mgr_a_id uuid := gen_random_uuid();
  v_mgr_b_id uuid := gen_random_uuid();
  v_viewer_id uuid := gen_random_uuid();
  v_event_a bigint;
  v_event_b bigint;
  v_path_a text;
  v_path_b text;
begin
  insert into miras_private.events (
    slug, title, start_at, end_at, status
  ) values (
    'test-storage-event-a', 'فعالية اختبار التخزين أ',
    now() + interval '1 day', now() + interval '1 day 2 hours', 'published'
  ) returning id into v_event_a;

  insert into miras_private.events (
    slug, title, start_at, end_at, status
  ) values (
    'test-storage-event-b', 'فعالية اختبار التخزين ب',
    now() + interval '2 days', now() + interval '2 days 2 hours', 'published'
  ) returning id into v_event_b;

  insert into auth.users (id, email) values
    (v_super_id, 'super-storage@example.invalid'),
    (v_mgr_a_id, 'mgr-a-storage@example.invalid'),
    (v_mgr_b_id, 'mgr-b-storage@example.invalid'),
    (v_viewer_id, 'viewer-storage@example.invalid');

  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active) values
    (v_super_id, 'Super Storage', 'super-storage@example.invalid', 'super_admin', true, true),
    (v_mgr_a_id, 'Manager A', 'mgr-a-storage@example.invalid', 'event_manager', false, true),
    (v_mgr_b_id, 'Manager B', 'mgr-b-storage@example.invalid', 'event_manager', false, true),
    (v_viewer_id, 'Viewer Storage', 'viewer-storage@example.invalid', 'viewer', false, true);

  insert into miras_private.admin_event_scopes (user_id, event_id, granted_by) values
    (v_mgr_a_id, v_event_a, v_super_id),
    (v_mgr_b_id, v_event_b, v_super_id),
    (v_viewer_id, v_event_a, v_super_id);

  v_path_a := format('events/%s/card.webp', v_event_a);
  v_path_b := format('events/%s/card.webp', v_event_b);

  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)', v_path_a)) is true,
    'super_admin allowed Storage path for actual event ID');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)', v_path_b)) is true,
    'super_admin allowed Storage path for second actual event ID');

  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_mgr_a_id,
    format('public.can_manage_event_asset(%L)', v_path_a)) is true,
    'scoped event_manager allowed own event Storage path');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_mgr_a_id,
    format('public.can_manage_event_asset(%L)', v_path_b)) is false,
    'scoped event_manager denied other event Storage path');

  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_mgr_b_id,
    format('public.can_manage_event_asset(%L)', v_path_b)) is true,
    'second scoped manager allowed own event Storage path');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_mgr_b_id,
    format('public.can_manage_event_asset(%L)', v_path_a)) is false,
    'second scoped manager denied other event Storage path');

  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_viewer_id,
    format('public.can_manage_event_asset(%L)', v_path_a)) is false,
    'viewer denied Storage management on own scoped event');

  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)',
      format('events/%s/../%s/card.png', v_event_a, v_event_b))) is false,
    'path traversal rejected');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)',
      format('events/0%s/card.png', v_event_a))) is false,
    'leading-zero event ID rejected');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)',
      format('events/%s/card.png', v_event_a))) is true,
    'valid png path accepted');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)',
      format('events/%s/evil.svg', v_event_a))) is false,
    'disallowed extension rejected');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)',
      format('events/%s/sub/card.png', v_event_a))) is false,
    'unexpected nested folder rejected');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)',
      format('events/%s', v_event_a) || chr(92) || 'card.png')) is false,
    'backslash path rejected');
  perform pg_temp.assert_true(pg_temp.call_bool('authenticated', v_super_id,
    format('public.can_manage_event_asset(%L)',
      format('events/%s/card.jpeg', v_event_a))) is true,
    'jpeg extension accepted');
end;
$$;

-- ----------------------------------------------------------------------------
-- Test 6: Cannot remove/demote last active super_admin (NULL-safe)
-- ----------------------------------------------------------------------------
do $$
declare
  v_super_id uuid := gen_random_uuid();
  v_res jsonb;
begin
  delete from miras_private.admin_users where role = 'super_admin';
  insert into auth.users (id, email) values (v_super_id, 'last-super@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active)
  values (v_super_id, 'Last Super', 'last-super@example.invalid', 'super_admin', true, true);

  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_upsert_admin_user(%L::uuid, %L, %L, %L, false, true, array[]::bigint[])',
      v_super_id, 'Last Super', 'last-super@example.invalid', 'viewer'));

  perform pg_temp.assert_eq(v_res ->> 'ok', 'false', 'last super_admin demotion returned ok=false');
  perform pg_temp.assert_eq(v_res ->> 'code', 'cannot_remove_last_super_admin',
    'last super_admin demotion blocked atomically');
end;
$$;

rollback;
