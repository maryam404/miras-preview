-- ============================================================================
-- Test Suite 06: Invitation launch 1.01 (migration 06)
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

do $$
declare
  v_admin uuid := gen_random_uuid();
  v_viewer uuid := gen_random_uuid();
  v_e miras_private.events%rowtype;
  v_r jsonb;
  v_id bigint;
  v_tok text;
  v_qr text;
  v_denied boolean;
  v_expr text;
begin
  insert into auth.users (id, email) values
    (v_admin, 'launch-admin@example.invalid'), (v_viewer, 'launch-viewer@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access) values
    (v_admin, 'Launch Admin', 'launch-admin@example.invalid', 'super_admin', true),
    (v_viewer, 'Launch Viewer', 'launch-viewer@example.invalid', 'viewer', true);

  -- Event 9 details
  select * into v_e from miras_private.events where season_event_id = 9;
  perform pg_temp.ok(v_e.start_at = '2027-01-16 06:00:00+00' and v_e.end_at = '2027-01-16 14:00:00+00', 'event is 09:00-17:00 Riyadh');
  perform pg_temp.ok(v_e.venue_name = 'مركز الأمل المنشود' and v_e.venue_address = 'مكة المكرمة'
    and v_e.venue_map_url = 'https://share.google/mC40BEHheWVPmMaGQ', 'venue and map');
  perform pg_temp.ok(v_e.rsvp_deadline_at is null, 'no RSVP deadline');
  perform pg_temp.ok(v_e.checkin_opens_at = '2027-01-16 05:00:00+00' and v_e.checkin_closes_at = v_e.end_at, 'QR window is 08:00 to event end');
  perform pg_temp.ok(v_e.status = 'published', 'event published');

  -- Phone rule
  perform pg_temp.ok((select bool_and(miras_private.normalize_phone(p) = '966500000001') from unnest(array[
    '0500000001', '500000001', '966500000001', '+966 50 000 0001', '00966500000001', '٠٥٠٠٠٠٠٠٠١']) p), 'Saudi formats accepted');
  perform pg_temp.ok((select bool_and(miras_private.normalize_phone(p) is null) from unnest(array[
    '51234567', '050000001', '05000000011', '96650000001', '9660500000001', '0112345678', '+201001234567', '']) p), 'short, long and foreign numbers rejected');

  -- Move the event around "now" so the reply rules can be exercised
  update miras_private.events set start_at = now() + interval '1 day', end_at = now() + interval '1 day 8 hours',
    checkin_opens_at = now() + interval '23 hours', checkin_closes_at = now() + interval '1 day 8 hours'
   where id = v_e.id returning * into v_e;

  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e.id, repeat('س', 61), 'vip', '0500000001'));
  perform pg_temp.ok(v_r ->> 'code' = 'invalid_name', '61-character name rejected');
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e.id, repeat('س', 60), 'vip', '51234567'));
  perform pg_temp.ok(v_r ->> 'code' = 'invalid_phone', 'short phone rejected by the function');
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e.id, repeat('س', 60), 'vip', '0500000001'));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', '60-character name accepted');
  v_id := (v_r ->> 'invitation_id')::bigint;
  v_tok := v_r ->> 'invite_token';
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_update_invitation(%s, %L)', v_id, repeat('س', 61)));
  perform pg_temp.ok(v_r ->> 'code' = 'invalid_name', 'rename to 61 characters rejected');

  -- Link lifetime
  perform pg_temp.ok((select expires_at from miras_private.invitation_tokens where invitation_id = v_id and token_purpose = 'invite')
    = '2027-04-30 23:59:59+03', 'guest link lives until 30 April');

  -- Guest payload
  v_r := pg_temp.call('anon', null, format('public.get_public_invitation(%L)', v_tok));
  perform pg_temp.ok(v_r #>> '{invitation,phone_masked}' = '05xxxxx001', 'phone is masked');
  perform pg_temp.ok(position('966500000001' in v_r::text) = 0, 'full phone never reaches the guest page');
  perform pg_temp.ok((v_r #>> '{event,checkin_opens_at}')::timestamptz = v_e.checkin_opens_at, 'guest sees QR activation time');
  perform pg_temp.ok(v_r #>> '{event,rsvp_open}' = 'true' and v_r #> '{event,rsvp_deadline_at}' = 'null'::jsonb, 'replies open without a deadline');

  -- Reply and change it
  v_r := pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L)', v_tok, 'confirmed'));
  v_qr := v_r ->> 'qr_payload';
  perform pg_temp.ok(v_r ->> 'ok' = 'true' and v_qr like 'qr\_%', 'confirm returns a QR pass');
  perform pg_temp.ok((select expires_at from miras_private.invitation_tokens where invitation_id = v_id and token_purpose = 'qr' and revoked_at is null)
    = v_e.checkin_closes_at, 'QR expires with the event, not with the link');
  v_r := pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L, null, 1)', v_tok, 'confirmed'));
  perform pg_temp.ok(v_r ->> 'code' = 'invalid_companions_count', 'no companions');
  v_r := pg_temp.call('authenticated', v_admin, format('public.verify_and_checkin_qr(%L, %s)', v_qr, v_e.id));
  perform pg_temp.ok(v_r ->> 'code' = 'checkin_not_open_yet', 'QR refused before activation time');
  v_r := pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L, %L)', v_tok, 'declined', 'ظرف طارئ'));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'reply can be changed to an apology');

  -- Editable QR window through the dashboard function
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_update_event_details(p_event_id => %s, p_checkin_opens_at => %L)', v_e.id, now() + interval '20 hours'));
  perform pg_temp.ok(v_r ->> 'ok' = 'true' and (v_r ->> 'checkin_opens_at')::timestamptz = now() + interval '20 hours', 'QR activation time is editable');
  perform pg_temp.ok((v_r ->> 'invite_expires_at')::timestamptz = '2027-04-30 23:59:59+03', 'editing the window keeps the link lifetime');

  -- Reissue keeps the lifetime
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_reissue_invitation_link(%s)', v_id));
  perform pg_temp.ok((select expires_at from miras_private.invitation_tokens where invitation_id = v_id and token_purpose = 'invite' and revoked_at is null)
    = '2027-04-30 23:59:59+03', 'reissued link lives until 30 April');
  perform pg_temp.ok(pg_temp.call('anon', null, format('public.get_public_invitation(%L)', v_tok)) ->> 'code' = 'token_revoked', 'old link refused after reissue');
  v_tok := v_r ->> 'invite_token';

  -- Messages and email status
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_save_invitation_message(%s, %L)', v_id, 'مرحبًا {الاسم} {الرابط}'));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'message saved');
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_save_invitation_message(%s, %L)', v_id, 'رابط ' || v_tok));
  perform pg_temp.ok(v_r ->> 'code' = 'message_contains_link', 'raw link refused in a stored message');
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_mark_email_status(%s, %L)', v_id, 'sent'));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'email marked as sent');
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_list_invitations(%s)', v_e.id)) #> '{rows,0}';
  perform pg_temp.ok(v_r ->> 'message_text' = 'مرحبًا {الاسم} {الرابط}' and v_r ->> 'email_send_status' = 'sent'
    and v_r ->> 'rsvp_note' = 'ظرف طارئ', 'list returns message, email status and apology note');
  perform pg_temp.ok(position(v_tok in v_r::text) = 0, 'list never returns the link');

  -- New functions refuse visitors and viewers
  foreach v_expr in array array[
    format('public.admin_save_invitation_message(%s, null)', v_id),
    format('public.admin_mark_email_status(%s, %L)', v_id, 'sent')] loop
    v_denied := false;
    begin perform pg_temp.call('anon', null, v_expr); exception when insufficient_privilege then v_denied := true; end;
    perform pg_temp.ok(v_denied, 'anon refused: ' || split_part(v_expr, '(', 1));
    v_denied := false;
    begin perform pg_temp.call('authenticated', v_viewer, v_expr); exception when insufficient_privilege then v_denied := true; end;
    perform pg_temp.ok(v_denied, 'viewer refused: ' || split_part(v_expr, '(', 1));
  end loop;
  v_denied := false;
  begin perform pg_temp.call('anon', null, format('miras_private.mask_phone(%L)', '966500000001')); exception when insufficient_privilege then v_denied := true; end;
  perform pg_temp.ok(v_denied, 'internal helpers closed to visitors');

  -- After the event: link opens, replies are closed
  update miras_private.events set start_at = now() - interval '9 hours', end_at = now() - interval '1 hour',
    checkin_opens_at = now() - interval '10 hours', checkin_closes_at = now() - interval '1 hour' where id = v_e.id;
  v_r := pg_temp.call('anon', null, format('public.submit_public_rsvp(%L, %L)', v_tok, 'confirmed'));
  perform pg_temp.ok(v_r ->> 'code' = 'event_ended', 'replies close when the event ends');
  v_r := pg_temp.call('anon', null, format('public.get_public_invitation(%L)', v_tok));
  perform pg_temp.ok(v_r ->> 'ok' = 'true' and v_r #>> '{event,rsvp_open}' = 'false', 'guest link still opens after the event');
end;
$$;

rollback;
