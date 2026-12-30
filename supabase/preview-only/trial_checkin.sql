-- ============================================================================
-- TRIAL PROJECT ONLY: «حضور تجريبي» for the preview site.
-- Not a migration. Never move this file into supabase/migrations and never run
-- it on the official project. It lets the main admin simulate a QR scan before
-- the event day, without touching the real QR window.
-- Remove with: trial_checkin_remove.sql
-- ============================================================================

create or replace function public.preview_only_trial_checkin(p_invitation_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_inv miras_private.invitations%rowtype;
  v_tok_id bigint;
  v_now timestamptz := now();
begin
  select i.event_id into v_evt_id
  from miras_private.invitations i
  where i.id = p_invitation_id;

  perform miras_private.require_event_access(v_evt_id, array['super_admin']);

  -- Same lock order as verify_and_checkin_qr: event, invitation, token
  perform 1 from miras_private.events e where e.id = v_evt_id for share;

  select * into v_inv
  from miras_private.invitations i
  where i.id = p_invitation_id
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  if v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;

  if v_inv.rsvp_status <> 'confirmed' then
    return jsonb_build_object('ok', false, 'code', 'not_confirmed');
  end if;

  if v_inv.checked_in_at is not null then
    return jsonb_build_object('ok', false, 'code', 'already_checked_in');
  end if;

  select t.id into v_tok_id
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv.id
    and t.token_purpose = 'qr'
    and t.revoked_at is null
    and (t.expires_at is null or t.expires_at > v_now)
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'qr_unavailable');
  end if;

  insert into miras_private.checkins (
    invitation_id, event_id, token_id, checkin_method, device_label, checked_in_by, checked_in_at
  ) values (
    v_inv.id, v_evt_id, v_tok_id, 'qr', 'preview_only_trial', (select auth.uid()), v_now
  );

  update miras_private.invitations set checked_in_at = v_now where id = v_inv.id;

  perform miras_private.log_audit(
    v_evt_id, 'checkin', v_inv.id::text, 'trial_checkin',
    jsonb_build_object('reference_code', v_inv.reference_code)
  );

  return jsonb_build_object('ok', true, 'checked_in_at', v_now);
end;
$$;

create or replace function public.preview_only_cancel_trial_checkin(p_invitation_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_ref text;
begin
  select i.event_id into v_evt_id
  from miras_private.invitations i
  where i.id = p_invitation_id;

  perform miras_private.require_event_access(v_evt_id, array['super_admin']);

  perform 1 from miras_private.events e where e.id = v_evt_id for share;

  select i.reference_code into v_ref
  from miras_private.invitations i
  where i.id = p_invitation_id
  for update;

  -- Only a trial check-in can be undone; a real scan stays
  delete from miras_private.checkins c
  where c.invitation_id = p_invitation_id
    and c.device_label = 'preview_only_trial';

  if not found then
    return jsonb_build_object('ok', false, 'code', 'no_trial_checkin');
  end if;

  update miras_private.invitations set checked_in_at = null where id = p_invitation_id;

  perform miras_private.log_audit(
    v_evt_id, 'checkin', p_invitation_id::text, 'trial_checkin_cancelled',
    jsonb_build_object('reference_code', v_ref)
  );

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.preview_only_trial_checkin(bigint) from public, anon, service_role;
grant execute on function public.preview_only_trial_checkin(bigint) to authenticated;
revoke all on function public.preview_only_cancel_trial_checkin(bigint) from public, anon, service_role;
grant execute on function public.preview_only_cancel_trial_checkin(bigint) to authenticated;
