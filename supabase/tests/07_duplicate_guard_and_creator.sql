-- ============================================================================
-- Test Suite 07: release 1.01.1 (migration 07)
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
  v_op uuid := gen_random_uuid();
  v_op2 uuid := gen_random_uuid();
  v_viewer uuid := gen_random_uuid();
  v_e bigint;
  v_r jsonb;
  v_id bigint;
  v_before jsonb;
  v_denied boolean;
begin
  insert into auth.users (id, email) values
    (v_admin, 's7-admin@example.invalid'), (v_op, 's7-op@example.invalid'),
    (v_op2, 's7-op2@example.invalid'), (v_viewer, 's7-viewer@example.invalid');
  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access) values
    (v_admin, 'S7 Admin', 's7-admin@example.invalid', 'super_admin', true),
    (v_op, 'S7 Sender One', 's7-op@example.invalid', 'invitation_operator', true),
    (v_op2, 'S7 Sender Two', 's7-op2@example.invalid', 'invitation_operator', true),
    (v_viewer, 'S7 Viewer', 's7-viewer@example.invalid', 'viewer', true);
  select id into v_e from miras_private.events where season_event_id = 9;

  perform pg_temp.ok((select count(*) from pg_proc where proname = 'admin_update_invitation' and pronamespace = 'public'::regnamespace) = 1,
    'only one version of the update function exists');
  perform pg_temp.ok(not exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace and proname like 'preview\_only\_%'),
    'official migrations contain no trial function');

  v_r := pg_temp.call('authenticated', v_op, format('public.admin_create_invitation(%s, %L, %L, %L, %L)', v_e, 'ضيفة أولى', 'vip', '0500000071', 'one@example.invalid'));
  v_id := (v_r ->> 'invitation_id')::bigint;
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'sender creates an invitation');
  select to_jsonb(i) into v_before from miras_private.invitations i where id = v_id;

  -- A second sender enters the same number
  v_r := pg_temp.call('authenticated', v_op2, format('public.admin_create_invitation(%s, %L, %L, %L)', v_e, 'اسم آخر', 'vip', '+966 50 000 0071'));
  perform pg_temp.ok(v_r ->> 'code' = 'duplicate_active_phone', 'registered number refused as a new invitation');
  v_r := pg_temp.call('authenticated', v_op2, format('public.admin_update_invitation(%s, %L)', v_id, 'اسم آخر'));
  perform pg_temp.ok(v_r ->> 'code' = 'confirm_replace_required', 'name not replaced without confirmation');
  v_r := pg_temp.call('authenticated', v_op2, format('public.admin_update_invitation(p_invitation_id => %s, p_email => %L)', v_id, 'two@example.invalid'));
  perform pg_temp.ok(v_r ->> 'code' = 'confirm_replace_required', 'email not replaced without confirmation');
  v_r := pg_temp.call('authenticated', v_op2, format('public.admin_update_invitation(p_invitation_id => %s, p_email => %L)', v_id, ''));
  perform pg_temp.ok(v_r ->> 'code' = 'confirm_replace_required', 'email not erased without confirmation');
  v_r := pg_temp.call('authenticated', v_admin, format('public.admin_update_invitation(p_invitation_id => %s, p_full_name => %L, p_confirm_replace => null)', v_id, 'اسم آخر'));
  perform pg_temp.ok(v_r ->> 'code' = 'confirm_replace_required', 'the rule also covers the main admin and a null confirmation');
  perform pg_temp.ok((select to_jsonb(i) from miras_private.invitations i where id = v_id) = v_before, 'refused attempts change nothing');

  v_r := pg_temp.call('authenticated', v_op2, format('public.admin_update_invitation(p_invitation_id => %s, p_full_name => %L, p_email => %L)', v_id, ' ضيفة أولى ', 'one@example.invalid'));
  perform pg_temp.ok(v_r ->> 'ok' = 'true', 'same data needs no confirmation');
  v_r := pg_temp.call('authenticated', v_op2, format('public.admin_update_invitation(p_invitation_id => %s, p_full_name => %L, p_confirm_replace => true)', v_id, 'اسم مؤكد'));
  perform pg_temp.ok(v_r ->> 'ok' = 'true' and (select full_name || '|' || email from miras_private.invitations where id = v_id) = 'اسم مؤكد|one@example.invalid', 'confirmed name replaced, email kept');

  -- Creator name
  v_r := pg_temp.call('authenticated', v_op2, format('public.admin_list_invitations(%s)', v_e)) #> '{rows,0}';
  perform pg_temp.ok(v_r ->> 'created_by_name' = 'S7 Sender One', 'list shows who created the invitation, not who edited it');
  perform pg_temp.ok(position('s7-op@example.invalid' in v_r::text) = 0 and position(v_op::text in v_r::text) = 0, 'creator email and id are not returned');

  -- Access unchanged
  v_denied := false;
  begin perform pg_temp.call('anon', null, format('public.admin_update_invitation(%s, %L)', v_id, 'x')); exception when insufficient_privilege then v_denied := true; end;
  perform pg_temp.ok(v_denied, 'visitor refused');
  v_denied := false;
  begin perform pg_temp.call('authenticated', v_viewer, format('public.admin_update_invitation(p_invitation_id => %s, p_full_name => %L, p_confirm_replace => true)', v_id, 'xx')); exception when insufficient_privilege then v_denied := true; end;
  perform pg_temp.ok(v_denied, 'viewer refused even with confirmation');
end;
$$;

rollback;
