-- ============================================================================
-- Test Suite 10: one system for all sessions, release 1.02.1 (migration 09)
-- Run ONLY on an isolated local database. Everything is rolled back.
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

-- Guest call without a session, as the public page does it
create or replace function pg_temp.g(p_expr text)
returns jsonb language sql as $$ select pg_temp.call('anon', null, 'public.' || p_expr) $$;

-- Runs an expression that must be refused by the database itself
create or replace function pg_temp.denied(p_role text, p_uid uuid, p_sql text)
returns boolean language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', p_role)::text, true);
  execute format('set local role %I', p_role);
  begin
    execute p_sql;
  exception when insufficient_privilege then
    reset role;
    return true;
  end;
  reset role;
  return false;
end;
$$;

-- Attendance as a real scan records it
create or replace function pg_temp.hall(p_id bigint) returns void language plpgsql as $$
begin
  insert into miras_private.checkins (invitation_id, event_id, token_id)
  select i.id, i.event_id, t.id from miras_private.invitations i
  join miras_private.invitation_tokens t on t.invitation_id = i.id and t.token_purpose = 'qr' and t.revoked_at is null
  where i.id = p_id;
  update miras_private.invitations set checked_in_at = now() where id = p_id;
end;
$$;
create or replace function pg_temp.attend(p_id bigint, p_w bigint) returns void language sql as $$
  update miras_private.workshop_registrations set attended_at = now() where invitation_id = p_id and workshop_id = p_w;
$$;

do $$
declare
  v_admin uuid := gen_random_uuid();
  v_mgr uuid := gen_random_uuid();
  v_u uuid;
  v_role text;
  v_e bigint;
  v_id bigint[] := '{}';
  v_t text[] := '{}';
  v_cat text;
  v_wa bigint; v_wb bigint; v_pa bigint; v_pb bigint; v_pc bigint;
  a text; b text; c text;
  r jsonb; j jsonb; k text;
  v_pass bytea;
  v_step integer;
  v_stars constant text := '{"organization":5,"content":4,"overall":5}';
  v_sstars constant text := '{"content":5,"trainer":4}';
begin
  insert into auth.users (id, email) values (v_admin, 's10-admin@example.invalid'), (v_mgr, 's10-mgr@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access) values
    (v_admin, 'S10 Admin', 's10-admin@example.invalid', 'super_admin', true),
    (v_mgr, 'S10 Manager', 's10-mgr@example.invalid', 'event_manager', true);
  select id into v_e from miras_private.events where season_event_id = 9;

  perform pg_temp.ok((select count(*) from miras_private.workshops) + (select count(*) from miras_private.workshop_questions)
    + (select count(*) from miras_private.certificate_templates) = 0, 'migrations ship no session, question or certificate');
  perform pg_temp.ok((select not sessions_registration_open from miras_private.events where id = v_e), 'registration starts closed');
  perform pg_temp.ok((select evaluation_opens_at = '2027-01-16 12:00:00+00' from miras_private.events where id = v_e), 'general evaluation opens 3:00 pm Riyadh');

  update miras_private.events set start_at = now() - interval '1 hour', end_at = now() + interval '9 hours',
    checkin_opens_at = now() - interval '2 hours', checkin_closes_at = now() + interval '9 hours',
    evaluation_opens_at = now() + interval '6 hours' where id = v_e;

  -- Shape of the real day: long workshops beside short papers
  insert into miras_private.workshops (event_id, kind, title, presenter, room, starts_at, ends_at) values
    (v_e, 'workshop', 'WA', 'Trainer A', 'R1', now() + interval '1 hour', now() + interval '3 hours') returning id into v_wa;
  insert into miras_private.workshops (event_id, kind, title, presenter, room, starts_at, ends_at) values
    (v_e, 'workshop', 'WB', 'Trainer B', 'R2', now() + interval '1 hour', now() + interval '3 hours') returning id into v_wb;
  insert into miras_private.workshops (event_id, kind, title, presenter, room, starts_at, ends_at) values
    (v_e, 'paper', 'PA', 'Speaker A', 'Stage', now() + interval '150 minutes', now() + interval '210 minutes') returning id into v_pa;
  insert into miras_private.workshops (event_id, kind, title, presenter, room, starts_at, ends_at) values
    (v_e, 'paper', 'PB', 'Speaker B', 'Stage', now() + interval '3 hours', now() + interval '4 hours') returning id into v_pb;
  insert into miras_private.workshops (event_id, kind, title, room, starts_at, ends_at) values
    (v_e, 'paper', 'PC', 'Stage', now() + interval '4 hours', now() + interval '5 hours') returning id into v_pc;
  insert into miras_private.workshop_questions (workshop_id, sort_order, prompt, options, correct_index)
    select id, 1, 'Q1', array['x', 'y'], 0 from miras_private.workshops;
  insert into miras_private.certificate_templates values
    (v_e, 'event', 'H', 'I', 'S', 'U', 'D', true),
    (v_e, 'workshop', 'شهادة {النوع}', 'I', '«{الجلسة}»', 'تقديم {المقدمة}، ضمن اللقاء', 'D', true);

  -- a: regular, b: VIP, c: regular
  foreach v_cat in array array['regular', 'vip', 'regular'] loop
    r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e,
      'ضيف عشرة ' || (cardinality(v_id) + 1), v_cat, '050000100' || cardinality(v_id)));
    v_id := v_id || (r ->> 'invitation_id')::bigint;
    v_t := v_t || (r ->> 'invite_token');
  end loop;
  a := v_t[1]; b := v_t[2]; c := v_t[3];
  foreach k in array v_t loop
    perform pg_temp.g(format('submit_public_rsvp(%L, %L)', k, 'confirmed'));
  end loop;

  -- Closed registration: the server refuses, for every category
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, v_wa)) ->> 'code' = 'registration_closed', 'closed for a regular guest');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', b, v_wa)) ->> 'code' = 'registration_closed', 'closed for a VIP guest');
  j := pg_temp.g(format('get_public_journey(%L)', a)) -> 'journey';
  perform pg_temp.ok((select bool_and(x ->> 'can_register' = 'false') from jsonb_array_elements(j -> 'workshops') x), 'no session offers registration while closed');
  perform pg_temp.ok(not exists (select 1 from miras_private.workshop_registrations), 'nothing was stored');

  -- Panel settings: managers only
  foreach v_role in array array['invitation_operator', 'checkin_staff', 'viewer', 'anon'] loop
    v_u := gen_random_uuid();
    if v_role <> 'anon' then
      insert into auth.users (id, email) values (v_u, v_role || '-s10@example.invalid');
      insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access)
      values (v_u, 'S10 ' || v_role, v_role || '-s10@example.invalid', v_role, true);
    end if;
    foreach k in array array[format('admin_list_sessions(%s)', v_e), format('admin_set_sessions_registration(%s, true)', v_e), format('admin_set_session_capacity(%s, 5)', v_wa)] loop
      perform pg_temp.ok(pg_temp.denied(case when v_role = 'anon' then 'anon' else 'authenticated' end, v_u, 'select public.' || k), v_role || ' refused: ' || k);
    end loop;
  end loop;
  perform pg_temp.ok(pg_temp.call('authenticated', v_mgr, format('public.admin_set_sessions_registration(%s, null)', v_e)) ->> 'code' = 'invalid_value', 'empty value refused');
  perform pg_temp.ok(pg_temp.call('authenticated', v_mgr, format('public.admin_set_sessions_registration(%s, true)', v_e)) ->> 'ok' = 'true', 'manager opens registration');

  -- Any registration changes the total, and the end is always 100%
  r := pg_temp.g(format('register_public_workshop(%L, %s)', a, v_wa));
  perform pg_temp.ok((r #>> '{journey,total}')::int = 75 and (r #>> '{journey,percent}')::int = 13, 'one session: 10 of 75 is 13%');
  perform pg_temp.ok(r #>> '{journey,workshops,0,kind}' = 'workshop' and r #>> '{journey,workshops,0,presenter}' = 'Trainer A'
    and not (r #> '{journey,workshops,0}') ? 'reserved', 'kind and presenter shown, nothing tied to VIP');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, v_wb)) ->> 'code' = 'time_conflict', 'same time refused');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, v_pa)) ->> 'code' = 'time_conflict', 'partial overlap refused');
  r := pg_temp.g(format('register_public_workshop(%L, %s)', a, v_pb));
  perform pg_temp.ok(r ->> 'ok' = 'true' and (r #>> '{journey,total}')::int = 100 and (r #>> '{journey,percent}')::int = 10, 'session starting when the other ends is accepted: 10 of 100');

  -- Withdrawal: share, QR and seat go together
  select pass_hash into v_pass from miras_private.workshop_registrations where invitation_id = v_id[1] and workshop_id = v_pb;
  r := pg_temp.g(format('cancel_public_workshop(%L, %s)', a, v_pb));
  perform pg_temp.ok((r #>> '{journey,total}')::int = 75 and not exists (select 1 from miras_private.workshop_registrations where pass_hash = v_pass), 'withdrawal removes its share and its QR');
  r := pg_temp.g(format('register_public_workshop(%L, %s)', a, v_pb));
  perform pg_temp.ok((select pass_hash <> v_pass from miras_private.workshop_registrations where invitation_id = v_id[1] and workshop_id = v_pb), 'a new registration gets a new QR');

  -- Seats: not decided means no limit, then the panel sets them
  r := pg_temp.call('authenticated', v_mgr, format('public.admin_list_sessions(%s)', v_e));
  perform pg_temp.ok(jsonb_array_length(r -> 'sessions') = 5 and r ->> 'registration_open' = 'true' and r #>> '{sessions,0,capacity}' is null
    and (r #>> '{sessions,0,registered}')::int = 1 and position('ضيف' in r::text) = 0, 'panel list: seats and counts, no guest names');
  foreach k in array array['0', '-1', '5001'] loop
    perform pg_temp.ok(pg_temp.call('authenticated', v_mgr, format('public.admin_set_session_capacity(%s, %s)', v_wa, k)) ->> 'code' = 'invalid_capacity', 'seats refused: ' || k);
  end loop;
  perform pg_temp.call('authenticated', v_mgr, format('public.admin_set_session_capacity(%s, 1)', v_wa));
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', b, v_wa)) ->> 'code' = 'workshop_full', 'a full session refuses a VIP guest too');
  perform pg_temp.call('authenticated', v_mgr, format('public.admin_set_session_capacity(%s, 2)', v_wa));
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', b, v_wa)) ->> 'ok' = 'true', 'more seats from the panel work at once');
  r := pg_temp.call('authenticated', v_mgr, format('public.admin_set_session_capacity(%s, 1)', v_wa));
  perform pg_temp.ok(r ->> 'code' = 'capacity_below_registered' and (r ->> 'registered')::int = 2, 'seats cannot go below the registered guests');
  r := pg_temp.call('authenticated', v_mgr, format('public.admin_set_session_capacity(%s, null)', v_wa));
  perform pg_temp.ok(r ->> 'ok' = 'true' and (select capacity is null from miras_private.workshops where id = v_wa), 'seats can return to not decided');
  perform pg_temp.g(format('cancel_public_workshop(%L, %s)', b, v_wa));
  perform pg_temp.ok((select count(*) = 1 from miras_private.workshop_registrations where workshop_id = v_wa), 'withdrawal frees the seat');

  -- An apology cancels every session, attended or not
  perform pg_temp.g(format('register_public_workshop(%L, %s)', c, v_wb));
  perform pg_temp.g(format('register_public_workshop(%L, %s)', c, v_pb));
  perform pg_temp.attend(v_id[3], v_wb);
  perform pg_temp.g(format('submit_public_rsvp(%L, %L)', c, 'declined'));
  perform pg_temp.ok(not exists (select 1 from miras_private.workshop_registrations where invitation_id = v_id[3]), 'an apology cancels all sessions');
  perform pg_temp.ok(jsonb_typeof(pg_temp.g(format('get_public_journey(%L)', c)) -> 'journey') = 'null', 'and closes the journey');

  -- Progress of one session: 40, 60, 80, 100
  perform pg_temp.hall(v_id[1]);
  perform pg_temp.attend(v_id[1], v_wa);
  perform pg_temp.ok(pg_temp.g(format('cancel_public_workshop(%L, %s)', a, v_wa)) ->> 'code' = 'already_attended', 'no withdrawal after attendance');
  for v_step in 1..4 loop
    r := case v_step
      when 1 then pg_temp.g(format('get_public_journey(%L)', a))
      when 2 then pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, v_wa, 'pre', '{0}'))
      when 3 then pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, v_wa, 'post', '{0}'))
      else pg_temp.g(format('submit_public_evaluation(%L, %L, null, %s)', a, v_sstars, v_wa)) end;
    perform pg_temp.ok((r #>> '{journey,workshops,0,registration,percent}')::int = 20 + 20 * v_step
      and (r #>> '{journey,points}')::int = 35 + 5 * v_step
      and (r #>> '{journey,percent}')::int = 35 + 5 * v_step, 'session progress ' || (20 + 20 * v_step) || '%');
  end loop;

  -- Certificates carry the kind, the title and the presenter
  r := pg_temp.g(format('get_public_certificate(%L, %s)', a, v_wa)) -> 'certificate';
  perform pg_temp.ok(r ->> 'heading' = 'شهادة ورشة عمل' and r ->> 'statement' = '«WA»' and r ->> 'subtitle' = 'تقديم Trainer A، ضمن اللقاء' and r ->> 'session' = 'WA', 'workshop certificate');

  -- A paper follows the same steps
  perform pg_temp.hall(v_id[2]);
  perform pg_temp.g(format('register_public_workshop(%L, %s)', b, v_pc));
  perform pg_temp.attend(v_id[2], v_pc);
  perform pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', b, v_pc, 'pre', '{0}'));
  update miras_private.events set evaluation_opens_at = now() - interval '1 minute' where id = v_e;
  perform pg_temp.ok(pg_temp.g(format('submit_public_evaluation(%L, %L)', b, v_stars)) ->> 'code' = 'workshop_steps_pending', 'general evaluation waits for the attended paper');
  perform pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', b, v_pc, 'post', '{1}'));
  perform pg_temp.g(format('submit_public_evaluation(%L, %L, null, %s)', b, v_sstars, v_pc));
  r := pg_temp.g(format('get_public_certificate(%L, %s)', b, v_pc)) -> 'certificate';
  perform pg_temp.ok(r ->> 'heading' = 'شهادة ورقة علمية' and r ->> 'subtitle' = 'ضمن اللقاء', 'paper certificate, and a missing presenter leaves a clean line');
  r := pg_temp.g(format('submit_public_evaluation(%L, %L)', b, v_stars));
  perform pg_temp.ok((r #>> '{journey,points}')::int = 75 and (r #>> '{journey,percent}')::int = 100, 'hall and one paper end at 100%');

  -- A session that ended without attendance leaves the calculation
  update miras_private.workshops set starts_at = now() - interval '2 hours', ends_at = now() - interval '1 hour' where id = v_pb;
  r := pg_temp.g(format('get_public_journey(%L)', a));
  perform pg_temp.ok((r #>> '{journey,total}')::int = 75, 'missed session leaves the total');
  perform pg_temp.ok(pg_temp.g(format('cancel_public_workshop(%L, %s)', a, v_pb)) ->> 'code' = 'workshop_ended', 'no withdrawal after the session ended');
  r := pg_temp.g(format('submit_public_evaluation(%L, %L)', a, v_stars));
  perform pg_temp.ok((r #>> '{journey,percent}')::int = 100 and (r #>> '{journey,remaining}')::int = 0, 'and the journey still ends at 100%');

  -- Closing again stops new guests and keeps what exists
  perform pg_temp.call('authenticated', v_admin, format('public.admin_set_sessions_registration(%s, false)', v_e));
  perform pg_temp.g(format('submit_public_rsvp(%L, %L)', c, 'confirmed'));
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', c, v_pc)) ->> 'code' = 'registration_closed'
    and (select count(*) = 3 from miras_private.workshop_registrations), 'closing keeps existing registrations');

  perform pg_temp.ok(not exists (
    select 1 from pg_proc p, unnest(array['anon', 'authenticated', 'service_role']) x
    where p.pronamespace = 'miras_private'::regnamespace and has_function_privilege(x, p.oid, 'execute')
      and p.proname in ('register_session_internal', 'withdraw_session_internal', 'build_journey_internal')), 'internal functions are not callable');
end;
$$;

rollback;
