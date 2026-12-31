-- ============================================================================
-- TRIAL PROJECT ONLY: «تجربة الرحلة» for the preview site (release 1.02.1).
-- Not a migration. Never move this file into supabase/migrations and never run
-- it on the official project. Needs migration 09 and trial_checkin.sql.
-- Safe to run over the 1.02 version: functions are replaced, nothing is deleted.
-- It lets the main admin move ONE guest through the journey before the event
-- day. The real QR window and evaluation time are never changed.
-- Remove with: trial_journey_remove.sql
-- ============================================================================

create table if not exists miras_private.preview_only_journey (
  invitation_id bigint primary key references miras_private.invitations(id) on delete cascade,
  evaluation_opened_at timestamptz not null default now()
);
alter table miras_private.preview_only_journey enable row level security;
alter table miras_private.preview_only_journey force row level security;
revoke all on table miras_private.preview_only_journey from public, anon, authenticated, service_role;

-- For a guest whose evaluation was opened by the trial menu, the journey rules
-- see the opening time of the evaluation instead of the present time.
create or replace function miras_private.journey_now(p_invitation_id bigint)
returns timestamptz
language sql
stable
security definer
set search_path = ''
as $$
  select greatest(now(), (
    select e.evaluation_opens_at
    from miras_private.preview_only_journey p
    join miras_private.invitations i on i.id = p.invitation_id
    join miras_private.events e on e.id = i.event_id
    where p.invitation_id = p_invitation_id
  ));
$$;

-- What the trial menu can offer for one guest
create or replace function public.preview_only_journey_state(p_invitation_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inv miras_private.invitations%rowtype;
begin
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id;
  perform miras_private.require_event_access(v_inv.event_id, array['super_admin']);
  return jsonb_build_object(
    'ok', true,
    'checked_in', v_inv.checked_in_at is not null,
    'evaluation_open', miras_private.evaluation_state(v_inv.id) = 'open',
    'workshops', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', s.id, 'title', s.title, 'kind', s.kind, 'starts_at', s.starts_at, 'attended', r.attended_at is not null,
        'missed', r.attended_at is null and miras_private.journey_now(v_inv.id) >= s.ends_at
      ) order by s.starts_at, s.id)
      from miras_private.workshop_registrations r
      join miras_private.workshops s on s.id = r.workshop_id
      where r.invitation_id = v_inv.id
    ), '[]'::jsonb),
    -- Sessions the guest can still join, with the registered session each one overlaps
    'available', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', s.id, 'title', s.title, 'kind', s.kind, 'starts_at', s.starts_at,
        'conflict', (
          select s2.title
          from miras_private.workshop_registrations r2
          join miras_private.workshops s2 on s2.id = r2.workshop_id
          where r2.invitation_id = v_inv.id
            and miras_private.workshops_overlap(s2.starts_at, s2.ends_at, s.starts_at, s.ends_at)
          order by s2.starts_at limit 1)
      ) order by s.kind desc, s.starts_at, s.id)
      from miras_private.workshops s
      where s.event_id = v_inv.event_id and s.is_visible
        and miras_private.journey_now(v_inv.id) < s.ends_at
        and not exists (select 1 from miras_private.workshop_registrations r
                        where r.invitation_id = v_inv.id and r.workshop_id = s.id)
    ), '[]'::jsonb)
  );
end;
$$;

-- Registers or withdraws the guest while public registration is still closed.
-- Every other rule is the real one: overlap, seats, ended and attended sessions.
create or replace function public.preview_only_trial_session(p_invitation_id bigint, p_workshop_id bigint, p_register boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inv miras_private.invitations%rowtype;
  v_code text;
begin
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id;
  perform miras_private.require_event_access(v_inv.event_id, array['super_admin']);
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id for update;

  if v_inv.rsvp_status <> 'confirmed' or v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'not_confirmed');
  end if;
  v_code := case when p_register then miras_private.register_session_internal(v_inv.id, p_workshop_id)
                 else miras_private.withdraw_session_internal(v_inv.id, p_workshop_id) end;
  if v_code is not null then
    return jsonb_build_object('ok', false, 'code', v_code);
  end if;
  perform miras_private.log_audit(v_inv.event_id, 'invitation', v_inv.id::text,
    case when p_register then 'trial_session_registered' else 'trial_session_withdrawn' end,
    jsonb_build_object('workshop_id', p_workshop_id));
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.preview_only_trial_workshop(p_invitation_id bigint, p_workshop_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inv miras_private.invitations%rowtype;
  v_r record;
begin
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id;
  perform miras_private.require_event_access(v_inv.event_id, array['super_admin']);
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id for update;

  if v_inv.rsvp_status <> 'confirmed' or v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'not_confirmed');
  end if;
  if v_inv.checked_in_at is null then
    return jsonb_build_object('ok', false, 'code', 'not_checked_in');
  end if;

  select r.id, r.attended_at, s.ends_at into v_r
  from miras_private.workshop_registrations r
  join miras_private.workshops s on s.id = r.workshop_id
  where r.invitation_id = v_inv.id and r.workshop_id = p_workshop_id
  for update of r;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_registered');
  end if;
  if v_r.attended_at is not null then
    return jsonb_build_object('ok', false, 'code', 'already_attended');
  end if;
  if miras_private.journey_now(v_inv.id) >= v_r.ends_at then
    return jsonb_build_object('ok', false, 'code', 'workshop_ended');
  end if;

  update miras_private.workshop_registrations
     set attended_at = now(), attended_by = (select auth.uid()), device_label = 'preview_only_trial'
   where id = v_r.id;
  perform miras_private.log_audit(v_inv.event_id, 'checkin', v_inv.id::text, 'trial_workshop_checkin',
    jsonb_build_object('workshop_id', p_workshop_id));
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.preview_only_trial_open_evaluation(p_invitation_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inv miras_private.invitations%rowtype;
begin
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id;
  perform miras_private.require_event_access(v_inv.event_id, array['super_admin']);
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id for update;

  if v_inv.checked_in_at is null then
    return jsonb_build_object('ok', false, 'code', 'not_checked_in');
  end if;
  insert into miras_private.preview_only_journey (invitation_id) values (v_inv.id) on conflict do nothing;
  perform miras_private.log_audit(v_inv.event_id, 'invitation', v_inv.id::text, 'trial_evaluation_opened', '{}'::jsonb);
  return jsonb_build_object('ok', true);
end;
$$;

-- Back to «before the reply»: the guest confirms again and sees every window again.
-- A guest with a real scan is never reset.
create or replace function public.preview_only_trial_reset(p_invitation_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inv miras_private.invitations%rowtype;
begin
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id;
  perform miras_private.require_event_access(v_inv.event_id, array['super_admin']);
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id for update;

  if v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;
  if exists (select 1 from miras_private.checkins c
             where c.invitation_id = v_inv.id and c.device_label is distinct from 'preview_only_trial')
     or exists (select 1 from miras_private.workshop_registrations r
                where r.invitation_id = v_inv.id and r.attended_at is not null
                  and r.device_label is distinct from 'preview_only_trial') then
    return jsonb_build_object('ok', false, 'code', 'real_attendance');
  end if;

  delete from miras_private.evaluations x where x.invitation_id = v_inv.id;
  delete from miras_private.workshop_registrations r where r.invitation_id = v_inv.id;
  delete from miras_private.journey_notices n where n.invitation_id = v_inv.id;
  delete from miras_private.preview_only_journey p where p.invitation_id = v_inv.id;
  delete from miras_private.checkins c where c.invitation_id = v_inv.id;
  -- Two updates: the attendance must be cleared before the reply can change
  update miras_private.invitations set checked_in_at = null where id = v_inv.id;
  update miras_private.invitations
     set rsvp_status = 'pending', rsvp_at = null, rsvp_note = null, companions_count = 0
   where id = v_inv.id;

  perform miras_private.log_audit(v_inv.event_id, 'invitation', v_inv.id::text, 'trial_journey_reset', '{}'::jsonb);
  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.preview_only_journey_state(bigint) from public, anon, service_role;
grant execute on function public.preview_only_journey_state(bigint) to authenticated;
revoke all on function public.preview_only_trial_session(bigint, bigint, boolean) from public, anon, service_role;
grant execute on function public.preview_only_trial_session(bigint, bigint, boolean) to authenticated;
revoke all on function public.preview_only_trial_workshop(bigint, bigint) from public, anon, service_role;
grant execute on function public.preview_only_trial_workshop(bigint, bigint) to authenticated;
revoke all on function public.preview_only_trial_open_evaluation(bigint) from public, anon, service_role;
grant execute on function public.preview_only_trial_open_evaluation(bigint) to authenticated;
revoke all on function public.preview_only_trial_reset(bigint) from public, anon, service_role;
grant execute on function public.preview_only_trial_reset(bigint) to authenticated;
