-- ============================================================================
-- Tests for the TRIAL-ONLY check-in functions (trial_checkin.sql).
-- Run ONLY on an isolated local database, after applying that file.
-- ============================================================================
begin;

create or replace function pg_temp.ok(p_condition boolean, p_label text)
returns void language plpgsql as $$
begin
  if p_condition is distinct from true then
    raise exception 'FAIL: %', p_label;
  end if;
  raise notice 'PASS: %', p_label;
end;
$$;

create or replace function pg_temp.call(p_role text, p_uid uuid, p_expr text)
returns jsonb language plpgsql as $$
declare v_out jsonb;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_uid, 'role', p_role, 'is_anonymous', false)::text, true);
  execute format('set local role %I', p_role);
  execute 'select (' || p_expr || ')' into v_out;
  reset role;
  return v_out;
end;
$$;

do $$
declare
  v_admin uuid := gen_random_uuid();
  v_other uuid;
  v_role text;
  v_e miras_private.events%rowtype;
  v_r jsonb;
  v_id bigint;
  v_tok text;
  v_qr text;
  v_denied boolean;
  v_expr text;
begin
  insert into auth.users (id, email) values (v_admin, 'trial-admin@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access)
  values (v_admin, 'Trial Admin', 'trial-admin@example.invalid', 'super_admin', true);
  update miras_private.events set start_at = now() + interval '10 days', end_at = now() + interval '10 days 8 hours',
    checkin_opens_at = now() + interval '10 days', checkin_closes_at = now() + interval '10 days 8 hours'
   where season_event_id = 9 returning * into v_e;

  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e.id, 'ضيفة تجربة', 'vip', '0500000081'));
  v_id := (v_r ->> 'invitation_id')::bigint;
  v_tok := v_r ->> 'invite_token';

  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'code' = 'not_confirmed', 'pending guest refused');
  perform pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L)', v_tok, 'declined'));
  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'code' = 'not_confirmed', 'declined guest refused');
  v_qr := pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L)', v_tok, 'confirmed')) ->> 'qr_payload';

  foreach v_role in array array['event_manager', 'invitation_operator', 'checkin_staff', 'viewer'] loop
    v_other := gen_random_uuid();
    insert into auth.users (id, email) values (v_other, v_role || '-trial@example.invalid');
    insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access)
    values (v_other, 'Trial ' || v_role, v_role || '-trial@example.invalid', v_role, true);
    foreach v_expr in array array['preview_only_trial_checkin', 'preview_only_cancel_trial_checkin'] loop
      v_denied := false;
      begin perform pg_temp.call('authenticated', v_other, format('public.%s(%s)', v_expr, v_id)); exception when insufficient_privilege then v_denied := true; end;
      perform pg_temp.ok(v_denied, v_role || ' refused: ' || v_expr);
    end loop;
  end loop;
  foreach v_expr in array array['preview_only_trial_checkin', 'preview_only_cancel_trial_checkin'] loop
    v_denied := false;
    begin perform pg_temp.call('anon', null, format('public.%s(%s)', v_expr, v_id)); exception when insufficient_privilege then v_denied := true; end;
    perform pg_temp.ok(v_denied, 'visitor refused: ' || v_expr);
  end loop;

  v_r := pg_temp.call('authenticated', v_admin, format('public.verify_and_checkin_qr(%L, %s)', v_qr, v_e.id));
  perform pg_temp.ok(v_r ->> 'code' = 'checkin_not_open_yet', 'the real scan is still closed before the day');
  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'trial check-in works before the day');
  perform pg_temp.ok(pg_temp.call('anon', null, format('public.get_public_invitation(%L)', v_tok)) #>> '{invitation,checked_in}' = 'true', 'guest page sees the attendance');
  perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.admin_list_invitations(%s)', v_e.id)) #>> '{rows,0,checked_in_at}' is not null, 'list shows the attendance time');
  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'code' = 'already_checked_in' and (select count(*) from miras_private.checkins where invitation_id = v_id) = 1, 'second press refused');
  perform pg_temp.ok((select checkin_opens_at = v_e.checkin_opens_at and checkin_closes_at = v_e.checkin_closes_at from miras_private.events where id = v_e.id), 'QR window untouched');

  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_cancel_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'ok' = 'true' and not exists (select 1 from miras_private.checkins where invitation_id = v_id), 'trial check-in cancelled');
  v_r := pg_temp.call('anon', null, format('public.get_public_invitation(%L)', v_tok));
  perform pg_temp.ok(v_r #>> '{invitation,checked_in}' = 'false' and v_r #>> '{invitation,qr_payload}' = v_qr, 'guest returns to confirmed with the same QR');
  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_cancel_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'code' = 'no_trial_checkin', 'nothing left to cancel');
  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'the trial can be repeated');
  perform pg_temp.call('authenticated', v_admin, format('public.preview_only_cancel_trial_checkin(%s)', v_id));

  -- A real scan can never be undone by the trial button
  update miras_private.events set checkin_opens_at = now() - interval '1 hour' where id = v_e.id;
  v_r := pg_temp.call('authenticated', v_admin, format('public.verify_and_checkin_qr(%L, %s)', v_qr, v_e.id));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'the same QR still works for the real scan');
  v_r := pg_temp.call('authenticated', v_admin, format('public.preview_only_cancel_trial_checkin(%s)', v_id));
  perform pg_temp.ok(v_r ->> 'code' = 'no_trial_checkin' and exists (select 1 from miras_private.checkins where invitation_id = v_id), 'real attendance is kept');
  v_r := pg_temp.call('authenticated', v_admin, 'public.preview_only_trial_checkin(999999999)');
  perform pg_temp.ok(v_r ->> 'code' = 'not_found', 'unknown invitation');
end;
$$;

rollback;
