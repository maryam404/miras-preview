-- ============================================================================
-- Test Suite 08: the guest journey, release 1.02 (migration 08)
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
  v_op uuid := gen_random_uuid();
  v_e bigint;
  v_id bigint[] := '{}';
  v_t text[] := '{}';
  v_cat text;
  w1 bigint; w2 bigint; w3 bigint; w4 bigint;
  a text; b text; c text; d text;
  r jsonb; j jsonb; k text;
  v_n bigint;
  v_stars constant text := '{"organization":5,"content":4,"overall":5}';
  v_wstars constant text := '{"content":5,"trainer":4}';
begin
  insert into auth.users (id, email) values (v_admin, 's8-admin@example.invalid'), (v_op, 's8-op@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access) values
    (v_admin, 'S8 Admin', 's8-admin@example.invalid', 'super_admin', true),
    (v_op, 'S8 Sender', 's8-op@example.invalid', 'invitation_operator', true);

  select id into v_e from miras_private.events where season_event_id = 9;
  perform pg_temp.ok((select evaluation_opens_at = '2027-01-16 12:00:00+00' and evaluation_closes_at is null
    from miras_private.events where id = v_e), 'evaluation opens 3:00 pm Riyadh on 16 January and has no closing time');
  perform pg_temp.ok((select count(*) from miras_private.workshops) + (select count(*) from miras_private.workshop_questions)
    + (select count(*) from miras_private.certificate_templates) = 0, 'migration ships no workshop, question or certificate');
  perform pg_temp.ok(not exists (select 1 from pg_proc where proname like 'preview\_only\_%'), 'migration ships no trial function');

  -- The event is today: evaluation opens later, workshops are ahead
  update miras_private.events set start_at = now() - interval '1 hour', end_at = now() + interval '9 hours',
    checkin_opens_at = now() - interval '2 hours', checkin_closes_at = now() + interval '9 hours',
    evaluation_opens_at = now() + interval '6 hours', sessions_registration_open = true where id = v_e;

  insert into miras_private.workshops (event_id, title, room, starts_at, ends_at, capacity) values
    (v_e, 'W1', 'R1', now() + interval '1 hour', now() + interval '2 hours', null) returning id into w1;
  insert into miras_private.workshops (event_id, title, room, starts_at, ends_at, capacity) values
    (v_e, 'W2', 'R2', now() + interval '90 minutes', now() + interval '3 hours', 1) returning id into w2;
  insert into miras_private.workshops (event_id, title, room, starts_at, ends_at, capacity) values
    (v_e, 'W3', 'R1', now() + interval '2 hours', now() + interval '3 hours', 1) returning id into w3;
  insert into miras_private.workshops (event_id, title, room, starts_at, ends_at, is_visible) values
    (v_e, 'W4 hidden', 'R4', now() + interval '4 hours', now() + interval '5 hours', false) returning id into w4;
  insert into miras_private.workshop_questions (workshop_id, sort_order, prompt, options, correct_index)
    select w, 1, 'Q1', array['x', 'y', 'z'], 0 from unnest(array[w1, w2, w3]) w
    union all select w, 2, 'Q2', array['x', 'y', 'z'], 1 from unnest(array[w1, w2, w3]) w;

  -- a, b: VIP. c, d: regular
  foreach v_cat in array array['vip', 'vip', 'regular', 'regular'] loop
    r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e,
      'ضيف رقم ' || (cardinality(v_id) + 1), v_cat, '050000009' || cardinality(v_id)));
    v_id := v_id || (r ->> 'invitation_id')::bigint;
    v_t := v_t || (r ->> 'invite_token');
  end loop;
  a := v_t[1]; b := v_t[2]; c := v_t[3]; d := v_t[4];

  -- Before the reply
  r := pg_temp.g(format('get_public_journey(%L)', a));
  perform pg_temp.ok(r ->> 'ok' = 'true' and jsonb_typeof(r -> 'journey') = 'null', 'no journey before confirming');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, w1)) ->> 'code' = 'not_confirmed', 'no registration before confirming');
  perform pg_temp.ok(pg_temp.g(format('get_public_journey(%L)', 'inv_' || repeat('A', 43))) ->> 'code' = 'invalid_token', 'unknown link refused');

  foreach k in array v_t loop
    perform pg_temp.g(format('submit_public_rsvp(%L, %L)', k, 'confirmed'));
  end loop;
  j := pg_temp.g(format('get_public_journey(%L)', a)) -> 'journey';
  perform pg_temp.ok((j ->> 'points')::int = 10 and (j ->> 'total')::int = 50 and (j ->> 'percent')::int = 20, 'confirming gives 10 of 50');
  perform pg_temp.ok(j -> 'notices' = '["yes"]', 'confirmation window waits to be shown');
  perform pg_temp.ok(jsonb_array_length(j -> 'workshops') = 3, 'hidden workshop is not listed');

  -- Notices: once per achievement
  perform pg_temp.g(format('ack_public_notice(%L, %L)', a, 'yes'));
  perform pg_temp.g(format('ack_public_notice(%L, %L)', a, 'yes'));
  perform pg_temp.g(format('ack_public_notice(%L, %L)', a, 'hall'));
  perform pg_temp.ok(pg_temp.g(format('get_public_journey(%L)', a)) #> '{journey,notices}' = '[]', 'window not repeated on refresh');
  perform pg_temp.ok(pg_temp.g(format('get_public_journey(%L)', b)) #> '{journey,notices}' = '["yes"]', 'another guest still has their own window');
  perform pg_temp.g(format('submit_public_rsvp(%L, %L)', a, 'confirmed'));
  perform pg_temp.ok(pg_temp.g(format('get_public_journey(%L)', a)) #> '{journey,notices}' = '[]', 'confirming again does not repeat the window');

  -- Registration: conflict, full, duplicate
  r := pg_temp.g(format('register_public_workshop(%L, %s)', a, w1));
  perform pg_temp.ok(r ->> 'ok' = 'true' and (r #>> '{journey,total}')::int = 75, 'registered workshop adds 25 to the total');
  perform pg_temp.ok(r #>> '{journey,workshops,1,conflict}' = 'W1' and r #>> '{journey,workshops,1,can_register}' = 'false', 'conflict shown');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, w2)) ->> 'code' = 'time_conflict', 'VIP cannot join two overlapping workshops');
  r := pg_temp.g(format('register_public_workshop(%L, %s)', a, w1));
  perform pg_temp.ok(r ->> 'duplicate' = 'true' and (r #>> '{journey,total}')::int = 75
    and (select count(*) from miras_private.workshop_registrations where invitation_id = v_id[1]) = 1, 'repeated registration counted once');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', c, w3)) ->> 'ok' = 'true', 'regular guest takes the last seat');
  r := pg_temp.g(format('get_public_journey(%L)', d));
  perform pg_temp.ok(r #>> '{journey,workshops,2,full}' = 'true' and r #>> '{journey,workshops,2,can_register}' = 'false', 'regular guest sees it full');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', d, w3)) ->> 'code' = 'workshop_full', 'regular guest refused when full');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, w3)) ->> 'code' = 'workshop_full', 'a full session is full for VIP too (migration 09)');
  update miras_private.workshops set capacity = 2 where id = w3;
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, w3)) ->> 'ok' = 'true', 'back to back is no conflict');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', a, w4)) ->> 'code' = 'workshop_not_found', 'hidden workshop refused');

  -- Independent QR per workshop and guest
  j := pg_temp.g(format('get_public_journey(%L)', a));
  perform pg_temp.ok((select count(distinct q) = 3 from unnest(array[j #>> '{invitation,qr_payload}',
    j #>> '{journey,workshops,0,registration,qr_payload}', j #>> '{journey,workshops,2,registration,qr_payload}']) q), 'hall and workshops have different QR codes');
  perform pg_temp.ok((select pass_hash = miras_private.hash_token(j #>> '{journey,workshops,0,registration,qr_payload}')
    from miras_private.workshop_registrations where invitation_id = v_id[1] and workshop_id = w1), 'shown QR matches the stored fingerprint');

  -- Cancelling frees the seat, an apology frees all
  perform pg_temp.ok(pg_temp.g(format('cancel_public_workshop(%L, %s)', b, w1)) ->> 'code' = 'not_registered', 'a guest cannot cancel for someone else');
  perform pg_temp.g(format('cancel_public_workshop(%L, %s)', a, w3));
  perform pg_temp.g(format('submit_public_rsvp(%L, %L)', c, 'declined'));
  perform pg_temp.ok((select count(*) from miras_private.workshop_registrations where workshop_id = w3) = 0, 'cancel and apology free the seats');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', d, w3)) ->> 'ok' = 'true', 'freed seat can be taken');

  -- Nothing opens before attendance
  perform pg_temp.ok(pg_temp.g(format('get_public_workshop_test(%L, %s, %L)', a, w1, 'pre')) ->> 'code' = 'workshop_not_attended', 'questions closed before attendance');
  perform pg_temp.ok(pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, w1, 'pre', '{0,1}')) ->> 'code' = 'workshop_not_attended', 'test refused before attendance');
  perform pg_temp.ok(pg_temp.g(format('submit_public_evaluation(%L, %L)', a, v_stars)) ->> 'code' = 'not_checked_in', 'evaluation refused before the hall');
  perform pg_temp.ok(pg_temp.g(format('get_public_certificate(%L)', a)) ->> 'code' = 'evaluation_required', 'certificate refused before the hall');

  -- Hall
  perform pg_temp.hall(v_id[1]); perform pg_temp.hall(v_id[2]); perform pg_temp.hall(v_id[4]);
  r := pg_temp.g(format('get_public_journey(%L)', a));
  perform pg_temp.ok(r #>> '{invitation,checked_in}' = 'true' and (r #>> '{journey,points}')::int = 30 and r #> '{journey,notices}' = '["hall"]', 'hall adds 20 and its window');
  perform pg_temp.ok(pg_temp.g(format('get_public_journey(%L)', b)) #> '{journey,notices}' = '["yes", "hall"]', 'windows wait for a closed page, in order');
  perform pg_temp.ok(pg_temp.g(format('submit_public_evaluation(%L, %L)', a, v_stars)) ->> 'code' = 'evaluation_not_open', 'general evaluation closed before its time');

  -- Workshop order: pre, post, evaluation, certificate
  perform pg_temp.attend(v_id[1], w1);
  perform pg_temp.ok(pg_temp.g(format('get_public_workshop_test(%L, %s, %L)', a, w1, 'post')) ->> 'code' = 'pre_test_required', 'post-test questions closed before pre-test');
  perform pg_temp.ok(pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, w1, 'post', '{0,1}')) ->> 'code' = 'pre_test_required', 'post-test refused before pre-test');
  perform pg_temp.ok(pg_temp.g(format('submit_public_evaluation(%L, %L, null, %s)', a, v_wstars, w1)) ->> 'code' = 'post_test_required', 'workshop evaluation refused before post-test');
  r := pg_temp.g(format('get_public_workshop_test(%L, %s, %L)', a, w1, 'pre'));
  perform pg_temp.ok(jsonb_array_length(r -> 'questions') = 2 and (select bool_and((select array_agg(x order by x) from jsonb_object_keys(q) x) = array['options', 'prompt'])
    from jsonb_array_elements(r -> 'questions') q), 'questions carry no correct answer');
  foreach k in array array['{0}', '{0,1,2}', '{0,3}', '{0,-1}', '{0,null}', '{}'] loop
    perform pg_temp.ok(pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, w1, 'pre', k)) ->> 'code' = 'invalid_answers', 'invalid answers refused ' || k);
  end loop;
  r := pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, w1, 'pre', '{0,0}'));
  perform pg_temp.ok((r #>> '{journey,points}')::int = 45 and r::text not like '%correct%' and r #>> '{journey,workshops,0,registration,post_score}' is null, 'pre-test gives 5 points and no result');
  r := pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, w1, 'pre', '{0,1}'));
  perform pg_temp.ok(r ->> 'duplicate' = 'true' and (r #>> '{journey,points}')::int = 45
    and (select score = 1 and answers = '{0,0}' from miras_private.workshop_tests where phase = 'pre'), 'repeated test keeps the first answers and points');
  r := pg_temp.g(format('submit_public_workshop_test(%L, %s, %L, %L)', a, w1, 'post', '{0,1}'));
  perform pg_temp.ok(r #>> '{journey,workshops,0,registration,post_score}' = '2' and (r #>> '{journey,points}')::int = 50, 'post-test result computed by the server');
  perform pg_temp.ok(pg_temp.g(format('get_public_certificate(%L, %s)', a, w1)) ->> 'code' = 'evaluation_required', 'workshop certificate refused before evaluation');

  -- 3 pm: the attended workshop must be finished first
  update miras_private.events set evaluation_opens_at = now() - interval '1 minute' where id = v_e;
  r := pg_temp.g(format('get_public_journey(%L)', a)) #> '{journey,evaluation}';
  perform pg_temp.ok(r ->> 'state' = 'open' and r ->> 'available' = 'false' and r ->> 'waits_for_workshop' = 'true', 'open evaluation waits for the attended workshop');
  perform pg_temp.ok(pg_temp.g(format('submit_public_evaluation(%L, %L)', a, v_stars)) ->> 'code' = 'workshop_steps_pending', 'and the server refuses it');
  foreach k in array array['{"content":5}', '{"content":5,"trainer":6}', '{"content":5,"trainer":0}', '{"content":5,"trainer":"5"}', '{"content":5,"trainer":4.5}', '{"content":5,"trainer":4,"x":1}', '[5,4]', '{}'] loop
    perform pg_temp.ok(pg_temp.g(format('submit_public_evaluation(%L, %L, null, %s)', a, k, w1)) ->> 'code' = 'invalid_ratings', 'invalid stars refused ' || k);
  end loop;
  r := pg_temp.g(format('submit_public_evaluation(%L, %L, %L, %s)', a, v_wstars, 'ملاحظة سرية', w1));
  perform pg_temp.ok((r #>> '{journey,points}')::int = 55 and position('ملاحظة سرية' in r::text) = 0, 'workshop complete: 55 of 75');
  perform pg_temp.ok(pg_temp.g(format('get_public_certificate(%L, %s)', a, w1)) ->> 'code' = 'certificate_unavailable', 'no certificate without an approved text');
  insert into miras_private.certificate_templates values
    (v_e, 'event', 'H', 'I', 'S', 'U', 'D', false), (v_e, 'workshop', 'H', 'I', 'S «{الورشة}»', 'U', 'D', false);
  r := pg_temp.g(format('get_public_certificate(%L, %s)', a, w1));
  perform pg_temp.ok(r #>> '{certificate,statement}' = 'S «W1»' and r #>> '{certificate,full_name}' = 'ضيف رقم 1', 'workshop certificate issued');
  perform pg_temp.ok(pg_temp.g(format('get_public_certificate(%L)', a)) ->> 'code' = 'evaluation_required', 'event certificate still needs the general evaluation');
  r := pg_temp.g(format('submit_public_evaluation(%L, %L)', a, v_stars));
  perform pg_temp.ok((r #>> '{journey,points}')::int = 75 and (r #>> '{journey,percent}')::int = 100 and (r #>> '{journey,remaining}')::int = 0, 'hall and workshop journey complete at 75 of 75');
  r := pg_temp.g(format('submit_public_evaluation(%L, %L)', a, '{"organization":1,"content":1,"overall":1}'));
  perform pg_temp.ok(r ->> 'duplicate' = 'true' and (r #>> '{journey,points}')::int = 75
    and (select count(*) = 1 and bool_and(ratings = v_stars::jsonb) from miras_private.evaluations where invitation_id = v_id[1] and registration_id is null), 'repeated evaluation ignored');
  perform pg_temp.ok(pg_temp.g(format('get_public_certificate(%L)', a)) ->> 'ok' = 'true', 'event certificate issued');
  perform pg_temp.ok(r #> '{journey,notices}' = to_jsonb(array['hall', 'at:' || w1, 'pre:' || w1, 'post:' || w1, 'ev:' || w1, 'ge']), 'one window for every achievement');

  -- Hall only: evaluation then certificate
  perform pg_temp.ok(pg_temp.g(format('get_public_certificate(%L)', b)) ->> 'code' = 'evaluation_required', 'hall only: no certificate before evaluation');
  r := pg_temp.g(format('submit_public_evaluation(%L, %L)', b, v_stars));
  perform pg_temp.ok((r #>> '{journey,points}')::int = 50 and (r #>> '{journey,percent}')::int = 100 and pg_temp.g(format('get_public_certificate(%L)', b)) ->> 'ok' = 'true', 'hall only: complete at 50 of 50');

  -- A workshop that was not attended leaves the calculation
  r := pg_temp.g(format('get_public_journey(%L)', d));
  perform pg_temp.ok((r #>> '{journey,total}')::int = 75, 'an upcoming workshop still counts');
  update miras_private.workshops set starts_at = now() - interval '2 hours', ends_at = now() - interval '1 hour' where id = w3;
  r := pg_temp.g(format('get_public_journey(%L)', d));
  perform pg_temp.ok((r #>> '{journey,total}')::int = 50 and r #>> '{journey,workshops,0,registration,missed}' = 'true'
    and r #>> '{journey,workshops,0,registration,qr_payload}' is null, 'missed workshop leaves the calculation');
  r := pg_temp.g(format('submit_public_evaluation(%L, %L)', d, v_stars));
  perform pg_temp.ok((r #>> '{journey,percent}')::int = 100 and pg_temp.g(format('get_public_certificate(%L)', d)) ->> 'ok' = 'true', 'and does not block the event certificate');
  perform pg_temp.ok(pg_temp.g(format('register_public_workshop(%L, %s)', b, w3)) ->> 'code' = 'workshop_ended', 'no registration after the workshop');
  perform pg_temp.ok(pg_temp.g(format('get_public_certificate(%L, %s)', d, w3)) ->> 'code' = 'evaluation_required', 'no certificate for a missed workshop');

  -- Evaluation window is editable, by managers only
  perform pg_temp.ok(pg_temp.denied('authenticated', v_op, format('select public.admin_set_evaluation_window(%s, now())', v_e)), 'sender cannot change the evaluation time');
  perform pg_temp.ok(pg_temp.denied('anon', null, format('select public.admin_set_evaluation_window(%s, now())', v_e)), 'visitor cannot change the evaluation time');
  perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.admin_set_evaluation_window(%s, now(), now())', v_e)) ->> 'code' = 'invalid_evaluation_window', 'closing must be after opening');
  perform pg_temp.g(format('submit_public_rsvp(%L, %L)', c, 'confirmed'));
  perform pg_temp.hall(v_id[3]);
  perform pg_temp.call('authenticated', v_admin, format('public.admin_set_evaluation_window(%s, now() - interval ''2 hours'', now() - interval ''1 hour'')', v_e));
  perform pg_temp.ok(pg_temp.g(format('submit_public_evaluation(%L, %L)', c, v_stars)) ->> 'code' = 'evaluation_closed', 'closed evaluation refused');
  r := pg_temp.call('authenticated', v_admin, format('public.admin_set_evaluation_window(%s, now() - interval ''2 hours'')', v_e));
  perform pg_temp.ok(pg_temp.call('authenticated', v_admin, 'public.admin_list_events()') #>> '{0,evaluation_closes_at}' is null
    and pg_temp.g(format('get_public_journey(%L)', c)) #>> '{journey,evaluation,available}' = 'true', 'empty closing time keeps it open');

  -- Privacy
  r := pg_temp.g(format('get_public_journey(%L)', b));
  perform pg_temp.ok(position('ضيف رقم 1' in r::text) = 0 and r #>> '{journey,workshops,0,registration}' is null, 'a link shows its own guest only');
  foreach k in array array['workshops', 'workshop_questions', 'workshop_registrations', 'workshop_tests', 'evaluations', 'journey_notices', 'certificate_templates'] loop
    perform pg_temp.ok(pg_temp.denied('anon', null, 'select 1 from miras_private.' || k)
      and pg_temp.denied('authenticated', v_admin, 'select 1 from miras_private.' || k)
      and pg_temp.denied('service_role', null, 'select 1 from miras_private.' || k), 'no direct read of ' || k);
    perform pg_temp.ok((select relrowsecurity and relforcerowsecurity from pg_class where oid = ('miras_private.' || k)::regclass), 'row security on ' || k);
  end loop;
  perform pg_temp.ok(not exists (
    select 1 from pg_proc p, unnest(array['anon', 'authenticated', 'service_role']) x
    where p.pronamespace = 'miras_private'::regnamespace and has_function_privilege(x, p.oid, 'execute')
      and p.proname in ('build_journey_internal', 'lock_guest_invitation_internal', 'derive_workshop_pass', 'journey_now', 'evaluation_state')), 'internal functions are not callable');
  r := pg_temp.call('authenticated', v_op, format('public.admin_list_invitations(%s)', v_e))
    || pg_temp.call('authenticated', v_admin, format('public.admin_list_audit_logs(%s)', v_e));
  perform pg_temp.ok(position('ratings' in r::text) = 0 and position('answers' in r::text) = 0 and position('ملاحظة سرية' in r::text) = 0 and position('score' in r::text) = 0, 'answers and ratings do not reach the panel or the log');

  -- A revoked link stops the journey too
  update miras_private.invitation_tokens set revoked_at = now(), vault_secret_id = null where invitation_id = v_id[2] and token_purpose = 'invite';
  perform pg_temp.ok(pg_temp.g(format('get_public_journey(%L)', b)) ->> 'code' = 'token_revoked'
    and pg_temp.g(format('get_public_certificate(%L)', b)) ->> 'code' = 'token_revoked', 'revoked link refused');
end;
$$;

rollback;
