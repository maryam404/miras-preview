-- ============================================================================
-- Tests for the TRIAL-ONLY journey menu and sample data (release 1.02.1).
-- Run ONLY on an isolated local database, after trial_checkin.sql,
-- trial_journey.sql and trial_journey_data.sql.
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
  v_id bigint;
  v_id2 bigint;
  v_tok text;
  v_tok2 text;
  w1 bigint; w2 bigint; w3 bigint;
  r jsonb;
  v_expr text;
  v_denied boolean;
  v_round integer;
begin
  select * into v_e from miras_private.events where season_event_id = 9;
  perform pg_temp.ok(v_e.evaluation_opens_at > now(), 'the real evaluation time is still ahead');
  perform pg_temp.ok((select count(*) = 8 and bool_and(is_sample and capacity is null and presenter is not null) and count(*) filter (where kind = 'paper' and room = 'المسرح') = 4
      from miras_private.workshops)
    and (select count(*) = 2 and bool_and(is_sample) from miras_private.certificate_templates), 'eight sessions, no seat number, samples marked');
  perform pg_temp.ok(not v_e.sessions_registration_open, 'public registration is closed');
  -- w1 paper 10:30 overlaps w2 workshop 10:00. w3 paper 14:00 is free
  select id into w1 from miras_private.workshops where presenter = 'مقدمة الجلسة 5';
  select id into w2 from miras_private.workshops where presenter = 'مقدمة الجلسة 1';
  select id into w3 from miras_private.workshops where presenter = 'مقدمة الجلسة 8';

  insert into auth.users (id, email) values (v_admin, 'journey-admin@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access)
  values (v_admin, 'Journey Admin', 'journey-admin@example.invalid', 'super_admin', true);
  r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e.id, 'ضيفة رحلة', 'vip', '0500000085'));
  v_id := (r ->> 'invitation_id')::bigint; v_tok := r ->> 'invite_token';
  r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e.id, 'ضيفة أخرى', 'vip', '0500000086'));
  v_id2 := (r ->> 'invitation_id')::bigint; v_tok2 := r ->> 'invite_token';
  perform pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L)', v_tok2, 'confirmed'));
  perform pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_checkin(%s)', v_id2));

  -- Main admin only
  foreach v_role in array array['event_manager', 'invitation_operator', 'checkin_staff', 'viewer', 'anon'] loop
    v_other := gen_random_uuid();
    if v_role <> 'anon' then
      insert into auth.users (id, email) values (v_other, v_role || '-journey@example.invalid');
      insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access)
      values (v_other, 'Journey ' || v_role, v_role || '-journey@example.invalid', v_role, true);
    end if;
    foreach v_expr in array array['preview_only_journey_state(%s)', 'preview_only_trial_workshop(%s, 1)', 'preview_only_trial_session(%s, 1, true)', 'preview_only_trial_open_evaluation(%s)', 'preview_only_trial_reset(%s)'] loop
      v_denied := false;
      begin
        perform pg_temp.call(case when v_role = 'anon' then 'anon' else 'authenticated' end, v_other, 'public.' || format(v_expr, v_id2));
      exception when insufficient_privilege then v_denied := true; end;
      perform pg_temp.ok(v_denied, v_role || ' refused: ' || v_expr);
    end loop;
  end loop;

  -- The whole journey twice: the reset brings every window back
  for v_round in 1..2 loop
    r := pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_open_evaluation(%s)', v_id));
    perform pg_temp.ok(r ->> 'code' = 'not_checked_in', 'evaluation needs the hall first');
    perform pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L)', v_tok, 'confirmed'));
    perform pg_temp.ok(pg_temp.call('anon', null, format('public.register_public_workshop(%L, %s)', v_tok, w2)) ->> 'code' = 'registration_closed', 'the guest cannot register while closed');
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_session(%s, %s, true)', v_id, w2)) ->> 'ok' = 'true', 'the admin registers the guest');
    r := pg_temp.call('authenticated', v_admin, format('public.preview_only_journey_state(%s)', v_id));
    perform pg_temp.ok(jsonb_array_length(r -> 'workshops') = 1 and jsonb_array_length(r -> 'available') = 7
      and (select count(*) = 3 from jsonb_array_elements(r -> 'available') x where x ->> 'conflict' is not null), 'the menu shows the three overlapping sessions');
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_session(%s, %s, true)', v_id, w1)) ->> 'code' = 'time_conflict', 'partial overlap refused for the admin too');
    perform pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_session(%s, %s, true)', v_id, w3));
    r := pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_session(%s, %s, false)', v_id, w3));
    perform pg_temp.ok(r ->> 'ok' = 'true' and not exists (select 1 from miras_private.workshop_registrations where invitation_id = v_id and workshop_id = w3), 'the admin withdraws the guest');
    perform pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_session(%s, %s, true)', v_id, w3));
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_workshop(%s, %s)', v_id, w2)) ->> 'code' = 'not_checked_in', 'workshop needs the hall first');
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_checkin(%s)', v_id)) ->> 'ok' = 'true', 'hall attended');
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_workshop(%s, %s)', v_id, w1)) ->> 'code' = 'not_registered', 'only a registered workshop can be attended');
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_workshop(%s, %s)', v_id, w2)) ->> 'ok' = 'true', 'workshop attended');
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_session(%s, %s, false)', v_id, w2)) ->> 'code' = 'already_attended', 'no withdrawal after attendance');
    perform pg_temp.call('anon', null, format('public.submit_public_workshop_test(%L, %s, %L, %L)', v_tok, w2, 'pre', '{0,1}'));
    perform pg_temp.call('anon', null, format('public.submit_public_workshop_test(%L, %s, %L, %L)', v_tok, w2, 'post', '{0,1}'));
    perform pg_temp.call('anon', null, format('public.submit_public_evaluation(%L, %L, null, %s)', v_tok, '{"content":5,"trainer":5}', w2));
    perform pg_temp.ok(pg_temp.call('anon', null, format('public.submit_public_evaluation(%L, %L)', v_tok, '{"organization":5,"content":5,"overall":5}')) ->> 'code' = 'evaluation_not_open', 'evaluation still closed');
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_open_evaluation(%s)', v_id)) ->> 'ok' = 'true', 'evaluation opened for this guest');
    r := pg_temp.call('anon', null, format('public.get_public_journey(%L)', v_tok));
    perform pg_temp.ok(r #>> '{journey,evaluation,available}' = 'true' and (select x #>> '{registration,missed}' = 'true' from jsonb_array_elements(r #> '{journey,workshops}') x where (x ->> 'id')::bigint = w3) and (r #>> '{journey,total}')::int = 75, 'the workshop not attended leaves the calculation');
    r := pg_temp.call('anon', null, format('public.submit_public_evaluation(%L, %L)', v_tok, '{"organization":5,"content":5,"overall":5}'));
    perform pg_temp.ok((r #>> '{journey,percent}')::int = 100 and jsonb_array_length(r #> '{journey,notices}') = 7, 'round ' || v_round || ' complete with its seven windows');
    perform pg_temp.ok(pg_temp.call('anon', null, format('public.get_public_certificate(%L)', v_tok)) #>> '{certificate,is_sample}' = 'true', 'certificate marked as a sample');
    r := pg_temp.call('anon', null, format('public.get_public_certificate(%L, %s)', v_tok, w2)) -> 'certificate';
    perform pg_temp.ok(r ->> 'heading' = 'شهادة ورشة عمل' and r ->> 'statement' = 'أكمل متطلبات «تصميم رحلة الحاج وتحسين نقاط الخدمة»'
      and r ->> 'subtitle' = 'تقديم مقدمة الجلسة 1، ضمن لقاء الخبرات', 'session certificate has its kind, title and presenter');
    perform pg_temp.call('anon', null, format('public.ack_public_notice(%L, %L)', v_tok, 'yes'));
    perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_reset(%s)', v_id)) ->> 'ok' = 'true', 'journey reset');
    r := pg_temp.call('anon', null, format('public.get_public_journey(%L)', v_tok));
    perform pg_temp.ok(r #>> '{invitation,rsvp_status}' = 'pending' and r #>> '{invitation,checked_in}' = 'false'
      and not exists (select 1 from miras_private.workshop_registrations where invitation_id = v_id)
      and not exists (select 1 from miras_private.evaluations where invitation_id = v_id), 'guest is back before the reply');
  end loop;

  -- Other guest and the real times untouched
  r := pg_temp.call('anon', null, format('public.get_public_journey(%L)', v_tok2));
  perform pg_temp.ok(r #>> '{journey,evaluation,state}' = 'before' and (r #>> '{journey,points}')::int = 30, 'opening and reset touch one guest only');
  perform pg_temp.ok((select e.evaluation_opens_at = v_e.evaluation_opens_at and e.checkin_opens_at = v_e.checkin_opens_at
    from miras_private.events e where e.id = v_e.id), 'real times unchanged');

  -- A real scan is never erased
  update miras_private.checkins set device_label = 'gate' where invitation_id = v_id2;
  perform pg_temp.ok(pg_temp.call('authenticated', v_admin, format('public.preview_only_trial_reset(%s)', v_id2)) ->> 'code' = 'real_attendance', 'real attendance is never reset');
end;
$$;

rollback;
