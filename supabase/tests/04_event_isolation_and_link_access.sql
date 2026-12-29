-- ============================================================================
-- Test Suite 04: Cross-Event Admin Isolation & Unauthorized Invite-Link Access (v3)
-- Run ONLY on an isolated local PostgreSQL / Supabase instance!
-- DO NOT run against the production project database.
--
-- Covers V3 requirement 5:
--   - Scoped admins (event_manager / invitation_operator / checkin_staff / viewer)
--     are strictly isolated to their assigned event(s) across all RPCs.
--   - Unauthorized roles and anonymous callers cannot reveal/reissue invitation
--     links or access another event's invitations, reports, check-ins, agenda,
--     audit logs, or QR check-in/preview.
--   - Denied reveal attempts never leak the token and never write a reveal audit.
--   - Invitation list responses contain no raw tokens, hashes, or Vault refs.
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

do $$
declare
  v_super_id uuid := gen_random_uuid();
  v_mgr_a_id uuid := gen_random_uuid();
  v_mgr_b_id uuid := gen_random_uuid();
  v_op_a_id uuid := gen_random_uuid();
  v_staff_a_id uuid := gen_random_uuid();
  v_viewer_a_id uuid := gen_random_uuid();
  v_event_a bigint;
  v_event_b bigint;
  v_res jsonb;
  v_inv_a_id bigint;
  v_inv_b_id bigint;
  v_tok_a text;
  v_tok_b text;
  v_qr_a text;
  v_qr_b text;
  v_profile jsonb;
  v_events jsonb;
  v_list jsonb;
  v_reveal jsonb;
  v_row_count integer;
begin
  -- Fixtures: two independent published events, both open for RSVP/check-in now
  insert into miras_private.events (
    slug, title, start_at, end_at, rsvp_deadline_at,
    checkin_opens_at, checkin_closes_at, status
  ) values (
    'test-isolation-event-a', 'فعالية العزل أ',
    now() - interval '1 hour', now() + interval '3 hours', now() + interval '1 hour',
    now() - interval '2 hours', now() + interval '4 hours', 'published'
  ) returning id into v_event_a;

  insert into miras_private.events (
    slug, title, start_at, end_at, rsvp_deadline_at,
    checkin_opens_at, checkin_closes_at, status
  ) values (
    'test-isolation-event-b', 'فعالية العزل ب',
    now() - interval '1 hour', now() + interval '3 hours', now() + interval '1 hour',
    now() - interval '2 hours', now() + interval '4 hours', 'published'
  ) returning id into v_event_b;

  insert into auth.users (id, email) values
    (v_super_id, 'super-iso@example.invalid'),
    (v_mgr_a_id, 'mgr-a-iso@example.invalid'),
    (v_mgr_b_id, 'mgr-b-iso@example.invalid'),
    (v_op_a_id, 'op-a-iso@example.invalid'),
    (v_staff_a_id, 'staff-a-iso@example.invalid'),
    (v_viewer_a_id, 'viewer-a-iso@example.invalid');

  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active) values
    (v_super_id, 'Super Iso', 'super-iso@example.invalid', 'super_admin', true, true),
    (v_mgr_a_id, 'Manager A Iso', 'mgr-a-iso@example.invalid', 'event_manager', false, true),
    (v_mgr_b_id, 'Manager B Iso', 'mgr-b-iso@example.invalid', 'event_manager', false, true),
    (v_op_a_id, 'Operator A Iso', 'op-a-iso@example.invalid', 'invitation_operator', false, true),
    (v_staff_a_id, 'Staff A Iso', 'staff-a-iso@example.invalid', 'checkin_staff', false, true),
    (v_viewer_a_id, 'Viewer A Iso', 'viewer-a-iso@example.invalid', 'viewer', false, true);

  insert into miras_private.admin_event_scopes (user_id, event_id, granted_by) values
    (v_mgr_a_id, v_event_a, v_super_id),
    (v_mgr_b_id, v_event_b, v_super_id),
    (v_op_a_id, v_event_a, v_super_id),
    (v_staff_a_id, v_event_a, v_super_id),
    (v_viewer_a_id, v_event_a, v_super_id);

  -- Create one invitation per event as super_admin
  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_create_invitation(%s, %L, %L)', v_event_a, 'ضيفة أ', 'vip'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'invitation A created');
  v_inv_a_id := (v_res ->> 'invitation_id')::bigint;
  v_tok_a := v_res ->> 'invite_token';

  v_res := pg_temp.call_jsonb('authenticated', v_super_id,
    format('public.admin_create_invitation(%s, %L, %L)', v_event_b, 'ضيفة ب', 'regular'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'invitation B created');
  v_inv_b_id := (v_res ->> 'invitation_id')::bigint;
  v_tok_b := v_res ->> 'invite_token';

  -- Confirm both so separate QR tokens exist
  v_res := pg_temp.call_jsonb('anon', null,
    format('public.submit_public_rsvp(%L, %L)', v_tok_a, 'confirmed'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'guest A confirmed RSVP');
  v_qr_a := v_res ->> 'qr_payload';

  v_res := pg_temp.call_jsonb('anon', null,
    format('public.submit_public_rsvp(%L, %L)', v_tok_b, 'confirmed'));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true', 'guest B confirmed RSVP');
  v_qr_b := v_res ->> 'qr_payload';

  perform pg_temp.assert_true(v_qr_a is not null and v_qr_b is not null,
    'both QR tokens exist');

  -- --------------------------------------------------------------------------
  -- 1. Profile & event list scoping
  -- --------------------------------------------------------------------------
  v_profile := pg_temp.call_jsonb('authenticated', v_mgr_a_id, 'public.admin_get_my_profile()');
  perform pg_temp.assert_eq(v_profile ->> 'ok', 'true', 'manager A profile readable');
  perform pg_temp.assert_true(
    exists (
      select 1
      from jsonb_array_elements(v_profile -> 'admin' -> 'event_ids') as e(value)
      where e.value = to_jsonb(v_event_a)
    ),
    'manager A profile includes only assigned event A (numeric JSON id)'
  );
  perform pg_temp.assert_true(
    not exists (
      select 1
      from jsonb_array_elements(v_profile -> 'admin' -> 'event_ids') as e(value)
      where e.value = to_jsonb(v_event_b)
    ),
    'manager A profile excludes event B (numeric JSON id)'
  );

  v_events := pg_temp.call_jsonb('authenticated', v_mgr_a_id, 'public.admin_list_events()');
  select count(*) into v_row_count from jsonb_array_elements(v_events) e
  where (e ->> 'id')::bigint = v_event_a;
  perform pg_temp.assert_eq(v_row_count::text, '1', 'manager A list_events includes event A');
  select count(*) into v_row_count from jsonb_array_elements(v_events) e
  where (e ->> 'id')::bigint = v_event_b;
  perform pg_temp.assert_eq(v_row_count::text, '0', 'manager A list_events excludes event B');

  -- --------------------------------------------------------------------------
  -- 2. manager_a allowed on own event; denied on event B across ALL RPCs
  -- --------------------------------------------------------------------------
  v_res := pg_temp.call_jsonb('authenticated', v_mgr_a_id,
    format('public.admin_get_event_report(%s)', v_event_a));
  perform pg_temp.assert_true((v_res ? 'rate_definitions') is true,
    'manager A allowed report on own event A');

  v_res := pg_temp.call_jsonb('authenticated', v_mgr_a_id,
    format('public.admin_list_invitations(%s)', v_event_a));
  perform pg_temp.assert_true(v_res ? 'rows', 'manager A allowed invitations list for event A');

  -- List response must not contain raw tokens or hashes
  perform pg_temp.assert_true(
    position(v_tok_a in v_res::text) = 0,
    'invitations list does not expose raw invite token'
  );
  perform pg_temp.assert_true(
    position('token_hash' in lower(v_res::text)) = 0,
    'invitations list does not expose token_hash field'
  );
  perform pg_temp.assert_true(
    position('vault_secret' in lower(v_res::text)) = 0,
    'invitations list does not expose vault_secret reference'
  );

  -- Denied on event B: stats/report/stats/list/reveal/reissue/cancel/update/agenda/checkins/audit/create
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_get_event_stats(%s)', v_event_b),
    'manager A denied stats of event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_get_event_report(%s)', v_event_b),
    'manager A denied report of event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_list_invitations(%s)', v_event_b),
    'manager A denied invitations list of event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_list_checkins(%s)', v_event_b),
    'manager A denied checkins list of event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_list_agenda_items(%s)', v_event_b),
    'manager A denied agenda list of event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_list_audit_logs(%s)', v_event_b),
    'manager A denied audit logs of event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_b_id),
    'manager A denied reveal of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_reissue_invitation_link(%s)', v_inv_b_id),
    'manager A denied reissue of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_cancel_invitation(%s)', v_inv_b_id),
    'manager A denied cancel of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_update_invitation(%s, p_full_name => %L)', v_inv_b_id, 'تعديل ممنوع'),
    'manager A denied update of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_mark_whatsapp_status(%s, %L)', v_inv_b_id, 'sent'),
    'manager A denied WhatsApp status update of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_reissue_qr_token(%s)', v_inv_b_id),
    'manager A denied QR reissue of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_create_invitation(%s, %L, %L)', v_event_b, 'دخيلة', 'regular'),
    'manager A denied creating invitation in event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_upsert_agenda_item(%s, p_start_time => %L::time, p_title => %L)', v_event_b, '10:00', 'فقرة ممنوعة'),
    'manager A denied agenda upsert in event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_update_event_details(%s, p_title => %L)', v_event_b, 'عنوان ممنوع'),
    'manager A denied event B update');

  -- Scoped manager cannot create new events (global event_manager only)
  perform pg_temp.assert_denied('authenticated', v_mgr_a_id,
    format('public.admin_create_event(%L, %L, now() + interval %L, now() + interval %L)', 'forbidden-event', 'ممنوعة', '10 days', '10 days 2 hours'),
    'scoped manager A denied admin_create_event');

  -- Reveal denied for B must not write a reveal audit for B's invitation
  select count(*) into v_row_count
  from miras_private.audit_logs l
  where l.entity_id = v_inv_b_id::text
    and l.action = 'invite_link_revealed';
  perform pg_temp.assert_eq(v_row_count::text, '0',
    'denied reveal of event B wrote NO reveal audit log');

  -- manager_b can access B and is denied A (symmetry check)
  v_res := pg_temp.call_jsonb('authenticated', v_mgr_b_id,
    format('public.admin_get_event_stats(%s)', v_event_b));
  perform pg_temp.assert_true((v_res ? 'total_invitations') is true,
    'manager B allowed stats on own event B');
  perform pg_temp.assert_denied('authenticated', v_mgr_b_id,
    format('public.admin_get_event_stats(%s)', v_event_a),
    'manager B denied stats on event A');
  perform pg_temp.assert_denied('authenticated', v_mgr_b_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_a_id),
    'manager B denied reveal of event A invitation');

  -- --------------------------------------------------------------------------
  -- 3. invitation_operator scoped to A
  -- --------------------------------------------------------------------------
  v_reveal := pg_temp.call_jsonb('authenticated', v_op_a_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_a_id));
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'true',
    'operator A allowed reveal of own event A invitation');
  perform pg_temp.assert_eq(v_reveal ->> 'invite_token', v_tok_a,
    'operator A reveal returns correct event A token');

  perform pg_temp.assert_denied('authenticated', v_op_a_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_b_id),
    'operator A denied reveal of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_op_a_id,
    format('public.admin_reissue_invitation_link(%s)', v_inv_b_id),
    'operator A denied reissue of event B invitation');
  perform pg_temp.assert_denied('authenticated', v_op_a_id,
    format('public.admin_list_invitations(%s)', v_event_b),
    'operator A denied invitations list of event B');
  perform pg_temp.assert_denied('authenticated', v_op_a_id,
    format('public.admin_list_checkins(%s)', v_event_a),
    'operator A denied checkins list even on own event');
  perform pg_temp.assert_denied('authenticated', v_op_a_id,
    format('public.admin_cancel_invitation(%s)', v_inv_a_id),
    'operator A denied cancel even on own event');

  -- --------------------------------------------------------------------------
  -- 4. viewer scoped to A (reports only; no invite link/list access)
  -- --------------------------------------------------------------------------
  v_res := pg_temp.call_jsonb('authenticated', v_viewer_a_id,
    format('public.admin_get_event_report(%s)', v_event_a));
  perform pg_temp.assert_true((v_res ? 'rate_definitions') is true,
    'viewer A allowed report on event A');

  perform pg_temp.assert_denied('authenticated', v_viewer_a_id,
    format('public.admin_get_event_report(%s)', v_event_b),
    'viewer A denied report of event B');
  perform pg_temp.assert_denied('authenticated', v_viewer_a_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_a_id),
    'viewer A denied reveal even on own event A');
  perform pg_temp.assert_denied('authenticated', v_viewer_a_id,
    format('public.admin_list_invitations(%s)', v_event_a),
    'viewer A denied invitations list on own event A');
  perform pg_temp.assert_denied('authenticated', v_viewer_a_id,
    format('public.admin_list_checkins(%s)', v_event_a),
    'viewer A denied checkins list on own event A');

  -- --------------------------------------------------------------------------
  -- 5. checkin_staff scoped to A
  -- --------------------------------------------------------------------------
  v_res := pg_temp.call_jsonb('authenticated', v_staff_a_id,
    format('public.preview_qr_ticket(%L, %s)', v_qr_a, v_event_a));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'false', 'staff A preview never grants entry');
  perform pg_temp.assert_eq(v_res ->> 'eligible_for_checkin', 'true',
    'staff A preview of event A QR is eligible');
  perform pg_temp.assert_eq(v_res ->> 'checked_in', 'false',
    'staff A preview does not mark guest checked in');

  perform pg_temp.assert_denied('authenticated', v_staff_a_id,
    format('public.preview_qr_ticket(%L, %s)', v_qr_b, v_event_b),
    'staff A denied preview of event B QR');
  perform pg_temp.assert_denied('authenticated', v_staff_a_id,
    format('public.verify_and_checkin_qr(%L, %s, %L)', v_qr_b, v_event_b, 'بوابة ب'),
    'staff A denied check-in of event B QR');
  perform pg_temp.assert_denied('authenticated', v_staff_a_id,
    format('public.admin_reveal_invitation_link(%s)', v_inv_a_id),
    'staff A denied reveal on own event A');
  perform pg_temp.assert_denied('authenticated', v_staff_a_id,
    format('public.admin_list_invitations(%s)', v_event_a),
    'staff A denied invitations list on own event A');

  -- --------------------------------------------------------------------------
  -- 6. Anonymous callers denied restricted RPCs entirely (no token leak)
  -- --------------------------------------------------------------------------
  perform pg_temp.assert_denied('anon', null,
    format('public.admin_reveal_invitation_link(%s)', v_inv_a_id),
    'anon denied admin_reveal_invitation_link');
  perform pg_temp.assert_denied('anon', null,
    format('public.admin_reissue_invitation_link(%s)', v_inv_a_id),
    'anon denied admin_reissue_invitation_link');
  perform pg_temp.assert_denied('anon', null,
    format('public.admin_list_invitations(%s)', v_event_a),
    'anon denied admin_list_invitations');
  perform pg_temp.assert_denied('anon', null,
    format('public.admin_get_event_report(%s)', v_event_a),
    'anon denied admin_get_event_report');

  -- --------------------------------------------------------------------------
  -- 7. Event A invite link still works for its own guest after all denied attempts
  -- --------------------------------------------------------------------------
  v_res := pg_temp.call_jsonb('anon', null,
    format('public.get_public_invitation(%L)', v_tok_a));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true',
    'event A invite link remains valid for guest after denied cross-event attempts');
  perform pg_temp.assert_eq(v_res -> 'invitation' ->> 'full_name', 'ضيفة أ',
    'event A invite resolves to guest A only');

  v_res := pg_temp.call_jsonb('anon', null,
    format('public.get_public_invitation(%L)', v_tok_b));
  perform pg_temp.assert_eq(v_res ->> 'ok', 'true',
    'event B invite link remains valid for its own guest');
  perform pg_temp.assert_eq(v_res -> 'invitation' ->> 'full_name', 'ضيفة ب',
    'event B invite resolves to guest B only');
end;
$$;

rollback;
