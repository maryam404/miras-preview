-- ============================================================================
-- Migration 09 (release 1.02.1): one system for all sessions.
--   Workshops and papers share registration, tests, evaluation and certificates.
--   Registration stays closed until a manager opens it from the panel.
--   Seats follow the same rule for every guest category.
-- No session, question or certificate text is inserted by this file.
-- Existing invitations, replies, links and check-ins are not changed.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Columns
-- ----------------------------------------------------------------------------
alter table miras_private.workshops
  add column kind text not null default 'workshop' check (kind in ('workshop', 'paper')),
  add column presenter text check (presenter is null or char_length(btrim(presenter)) between 2 and 120);
comment on column miras_private.workshops.capacity is 'NULL = not decided, no limit. Same rule for every guest.';

alter table miras_private.events
  add column sessions_registration_open boolean not null default false;

-- ----------------------------------------------------------------------------
-- 2. Journey: session kind, presenter and progress, closed registration
-- ----------------------------------------------------------------------------
create or replace function miras_private.build_journey_internal(p_invitation_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_inv miras_private.invitations%rowtype;
  v_evt miras_private.events%rowtype;
  v_now timestamptz;
  v_state text;
  v_general boolean;
  v_event_cert boolean;
  v_workshop_cert boolean;
  v_points integer := 10;
  v_total integer := 50;
  v_left integer := 0;
  v_pending boolean := false;
  v_got integer;
  v_missed boolean;
  v_conflict text;
  v_full boolean;
  v_list jsonb := '[]'::jsonb;
  v_keys text[] := array['yes'];
  w record;
begin
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id;
  if not found or v_inv.rsvp_status <> 'confirmed' or v_inv.invitation_status <> 'active' then
    return null;
  end if;
  select * into v_evt from miras_private.events e where e.id = v_inv.event_id;

  v_now := miras_private.journey_now(v_inv.id);
  v_state := miras_private.evaluation_state(v_inv.id);
  v_general := exists (
    select 1 from miras_private.evaluations x where x.invitation_id = v_inv.id and x.registration_id is null);
  v_event_cert := exists (
    select 1 from miras_private.certificate_templates c where c.event_id = v_evt.id and c.kind = 'event');
  v_workshop_cert := exists (
    select 1 from miras_private.certificate_templates c where c.event_id = v_evt.id and c.kind = 'workshop');

  if v_inv.checked_in_at is not null then
    v_points := v_points + 20;
    v_keys := v_keys || 'hall'::text;
  else
    v_left := v_left + 1;
  end if;

  for w in
    select s.*, r.id as reg_id, r.pass_nonce, r.attended_at,
           exists (select 1 from miras_private.workshop_tests t where t.registration_id = r.id and t.phase = 'pre') as pre_done,
           post.score as post_score, post.total as post_total,
           exists (select 1 from miras_private.evaluations x where x.registration_id = r.id) as ev_done
    from miras_private.workshops s
    left join miras_private.workshop_registrations r on r.workshop_id = s.id and r.invitation_id = v_inv.id
    left join miras_private.workshop_tests post on post.registration_id = r.id and post.phase = 'post'
    where s.event_id = v_evt.id and (s.is_visible or r.id is not null)
    order by s.starts_at, s.id
  loop
    v_missed := false;
    v_conflict := null;
    v_got := 0;
    v_full := w.capacity is not null and (
      select count(*) from miras_private.workshop_registrations r where r.workshop_id = w.id) >= w.capacity;

    if w.reg_id is not null then
      v_missed := w.attended_at is null and v_now >= w.ends_at;
      if not v_missed then
        v_got := case when w.attended_at is not null then 10 else 0 end
          + case when w.pre_done then 5 else 0 end
          + case when w.post_score is not null then 5 else 0 end
          + case when w.ev_done then 5 else 0 end;
        v_points := v_points + v_got;
        v_total := v_total + 25;
        v_left := v_left + (w.attended_at is null)::integer + (not w.pre_done)::integer
          + (w.post_score is null)::integer + (not w.ev_done)::integer;
        v_pending := v_pending or (w.attended_at is not null and not w.ev_done);
      end if;
      if w.attended_at is not null then v_keys := v_keys || ('at:' || w.id); end if;
      if w.pre_done then v_keys := v_keys || ('pre:' || w.id); end if;
      if w.post_score is not null then v_keys := v_keys || ('post:' || w.id); end if;
      if w.ev_done then v_keys := v_keys || ('ev:' || w.id); end if;
    else
      select s2.title into v_conflict
      from miras_private.workshop_registrations r2
      join miras_private.workshops s2 on s2.id = r2.workshop_id
      where r2.invitation_id = v_inv.id
        and miras_private.workshops_overlap(s2.starts_at, s2.ends_at, w.starts_at, w.ends_at)
      order by s2.starts_at limit 1;
    end if;

    v_list := v_list || jsonb_build_array(jsonb_build_object(
      'id', w.id,
      'title', w.title,
      'kind', w.kind,
      'presenter', w.presenter,
      'room', w.room,
      'starts_at', w.starts_at,
      'ends_at', w.ends_at,
      'is_sample', w.is_sample,
      'full', v_full,
      'conflict', v_conflict,
      'can_register', v_evt.sessions_registration_open and w.reg_id is null
        and v_conflict is null and v_now < w.ends_at and not v_full,
      'can_cancel', w.reg_id is not null and w.attended_at is null and v_now < w.ends_at,
      'registration', case when w.reg_id is null then null else jsonb_build_object(
        'attended', w.attended_at is not null,
        'missed', v_missed,
        'pre', w.pre_done,
        'post', w.post_score is not null,
        'post_score', w.post_score,
        'post_total', w.post_total,
        'evaluated', w.ev_done,
        'points', v_got,
        'percent', v_got * 4,
        'certificate', w.ev_done and v_workshop_cert,
        'qr_payload', case when v_missed then null else miras_private.derive_workshop_pass(w.pass_nonce) end
      ) end
    ));
  end loop;

  if v_general then
    v_points := v_points + 20;
    v_keys := v_keys || 'ge'::text;
  else
    v_left := v_left + 1;
  end if;

  return jsonb_build_object(
    'points', v_points,
    'total', v_total,
    'percent', round(v_points * 100.0 / v_total)::integer,
    'remaining', v_left,
    'evaluation', jsonb_build_object(
      'state', v_state,
      'opens_at', v_evt.evaluation_opens_at,
      'closes_at', v_evt.evaluation_closes_at,
      'done', v_general,
      'waits_for_workshop', v_pending,
      'available', not v_general and v_state = 'open' and not v_pending and v_inv.checked_in_at is not null
    ),
    'certificate', v_general and v_event_cert,
    'workshops', v_list,
    'notices', coalesce((
      select jsonb_agg(k.key order by k.ord)
      from unnest(v_keys) with ordinality k(key, ord)
      where not exists (
        select 1 from miras_private.journey_notices n
        where n.invitation_id = v_inv.id and n.notice_key = k.key)
    ), '[]'::jsonb)
  );
end;
$$;

-- An apology cancels every session of the guest. A cancelled invitation frees
-- the seats and keeps the attendance that already happened.
create or replace function miras_private.release_workshop_seats()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.rsvp_status <> 'confirmed' or new.invitation_status <> 'active' then
    delete from miras_private.workshop_registrations r
    where r.invitation_id = new.id and (r.attended_at is null or new.rsvp_status <> 'confirmed');
  end if;
  return null;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. Registration and withdrawal. The caller has already locked the invitation.
--    NULL = done, otherwise the reason of the refusal.
-- ----------------------------------------------------------------------------
create function miras_private.register_session_internal(p_invitation_id bigint, p_workshop_id bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_event_id bigint;
  v_w miras_private.workshops%rowtype;
  v_nonce uuid := gen_random_uuid();
begin
  select i.event_id into v_event_id from miras_private.invitations i where i.id = p_invitation_id;

  -- The session lock makes the seat count exact when two guests press together
  select * into v_w from miras_private.workshops s
  where s.id = p_workshop_id and s.event_id = v_event_id and s.is_visible
  for update;
  if not found then
    return 'workshop_not_found';
  end if;
  if exists (select 1 from miras_private.workshop_registrations r
             where r.invitation_id = p_invitation_id and r.workshop_id = v_w.id) then
    return 'duplicate';
  end if;
  if miras_private.journey_now(p_invitation_id) >= v_w.ends_at then
    return 'workshop_ended';
  end if;
  if exists (
    select 1 from miras_private.workshop_registrations r
    join miras_private.workshops s on s.id = r.workshop_id
    where r.invitation_id = p_invitation_id
      and miras_private.workshops_overlap(s.starts_at, s.ends_at, v_w.starts_at, v_w.ends_at)
  ) then
    return 'time_conflict';
  end if;
  if v_w.capacity is not null and (
    select count(*) from miras_private.workshop_registrations r where r.workshop_id = v_w.id) >= v_w.capacity then
    return 'workshop_full';
  end if;

  insert into miras_private.workshop_registrations (invitation_id, workshop_id, event_id, pass_nonce, pass_hash)
  values (p_invitation_id, v_w.id, v_event_id, v_nonce,
          miras_private.hash_token(miras_private.derive_workshop_pass(v_nonce)));
  return null;
end;
$$;

-- The registration row is deleted, so its points, QR and seat go with it
create function miras_private.withdraw_session_internal(p_invitation_id bigint, p_workshop_id bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_r record;
begin
  select r.id, r.attended_at, s.ends_at into v_r
  from miras_private.workshop_registrations r
  join miras_private.workshops s on s.id = r.workshop_id
  where r.invitation_id = p_invitation_id and r.workshop_id = p_workshop_id
  for update of r;
  if not found then
    return 'not_registered';
  end if;
  if v_r.attended_at is not null then
    return 'already_attended';
  end if;
  if miras_private.journey_now(p_invitation_id) >= v_r.ends_at then
    return 'workshop_ended';
  end if;
  delete from miras_private.workshop_registrations r where r.id = v_r.id;
  return null;
end;
$$;

create or replace function public.register_public_workshop(p_invite_token text, p_workshop_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_code text;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;
  if not exists (select 1 from miras_private.events e
                 where e.id = g.o_event_id and e.sessions_registration_open) then
    return jsonb_build_object('ok', false, 'code', 'registration_closed');
  end if;

  v_code := miras_private.register_session_internal(g.o_id, p_workshop_id);
  if v_code = 'duplicate' then
    return public.get_public_journey(p_invite_token) || '{"duplicate": true}'::jsonb;
  elsif v_code is not null then
    return jsonb_build_object('ok', false, 'code', v_code);
  end if;
  perform miras_private.log_audit(g.o_event_id, 'invitation', g.o_id::text, 'guest_workshop_registered',
    jsonb_build_object('workshop_id', p_workshop_id));
  return public.get_public_journey(p_invite_token);
end;
$$;

create or replace function public.cancel_public_workshop(p_invite_token text, p_workshop_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_code text;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;
  v_code := miras_private.withdraw_session_internal(g.o_id, p_workshop_id);
  if v_code is not null then
    return jsonb_build_object('ok', false, 'code', v_code);
  end if;
  perform miras_private.log_audit(g.o_event_id, 'invitation', g.o_id::text, 'guest_workshop_cancelled',
    jsonb_build_object('workshop_id', p_workshop_id));
  return public.get_public_journey(p_invite_token);
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. Certificate: session kind, title and presenter fill the approved text
-- ----------------------------------------------------------------------------
create or replace function public.get_public_certificate(p_invite_token text, p_workshop_id bigint default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_title text;
  v_kind text;
  v_presenter text;
  v_name text;
  v_c miras_private.certificate_templates%rowtype;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;

  if p_workshop_id is null then
    if not g.o_checked_in or not exists (
      select 1 from miras_private.evaluations x where x.invitation_id = g.o_id and x.registration_id is null) then
      return jsonb_build_object('ok', false, 'code', 'evaluation_required');
    end if;
  else
    select s.title, case s.kind when 'paper' then 'ورقة علمية' else 'ورشة عمل' end, s.presenter
      into v_title, v_kind, v_presenter
    from miras_private.workshop_registrations r
    join miras_private.workshops s on s.id = r.workshop_id
    join miras_private.evaluations x on x.registration_id = r.id
    where r.invitation_id = g.o_id and r.workshop_id = p_workshop_id and r.attended_at is not null;
    if not found then
      return jsonb_build_object('ok', false, 'code', 'evaluation_required');
    end if;
  end if;

  select * into v_c from miras_private.certificate_templates c
  where c.event_id = g.o_event_id and c.kind = case when p_workshop_id is null then 'event' else 'workshop' end;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'certificate_unavailable');
  end if;

  select i.full_name into v_name from miras_private.invitations i where i.id = g.o_id;
  return jsonb_build_object('ok', true, 'certificate', jsonb_build_object(
    'full_name', v_name,
    'session', v_title,
    'heading', replace(v_c.heading, '{النوع}', coalesce(v_kind, '')),
    'intro', v_c.intro,
    'statement', replace(replace(v_c.statement, '{الجلسة}', coalesce(v_title, '')), '{الورشة}', coalesce(v_title, '')),
    -- A session without a presenter drops that part of the line
    'subtitle', case when v_presenter is null then replace(v_c.subtitle, 'تقديم {المقدمة}، ', '')
      else replace(v_c.subtitle, '{المقدمة}', v_presenter) end,
    'date_line', v_c.date_line,
    'is_sample', v_c.is_sample
  ));
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. Admin: open or close registration, and edit seats
-- ----------------------------------------------------------------------------
create function public.admin_list_sessions(p_event_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform miras_private.require_event_access(p_event_id, array['super_admin', 'event_manager']);
  return jsonb_build_object(
    'ok', true,
    'registration_open', (select e.sessions_registration_open from miras_private.events e where e.id = p_event_id),
    'sessions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', s.id, 'title', s.title, 'kind', s.kind, 'presenter', s.presenter, 'room', s.room,
        'starts_at', s.starts_at, 'ends_at', s.ends_at, 'capacity', s.capacity,
        'registered', (select count(*) from miras_private.workshop_registrations r where r.workshop_id = s.id)
      ) order by s.kind desc, s.starts_at, s.id)
      from miras_private.workshops s where s.event_id = p_event_id
    ), '[]'::jsonb)
  );
end;
$$;

create function public.admin_set_sessions_registration(p_event_id bigint, p_open boolean)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform miras_private.require_event_access(p_event_id, array['super_admin', 'event_manager']);
  if p_open is null then
    return jsonb_build_object('ok', false, 'code', 'invalid_value');
  end if;
  update miras_private.events
     set sessions_registration_open = p_open, updated_by = (select auth.uid())
   where id = p_event_id;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'event_not_found');
  end if;
  perform miras_private.log_audit(p_event_id, 'event', p_event_id::text, 'sessions_registration_updated',
    jsonb_build_object('open', p_open));
  return jsonb_build_object('ok', true);
end;
$$;

-- p_capacity NULL = not decided yet, no limit
create function public.admin_set_session_capacity(p_session_id bigint, p_capacity integer default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_event_id bigint;
  v_registered integer;
begin
  select s.event_id into v_event_id from miras_private.workshops s where s.id = p_session_id;
  perform miras_private.require_event_access(v_event_id, array['super_admin', 'event_manager']);
  if p_capacity < 1 or p_capacity > 5000 then
    return jsonb_build_object('ok', false, 'code', 'invalid_capacity');
  end if;

  perform 1 from miras_private.workshops s where s.id = p_session_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'session_not_found');
  end if;
  select count(*) into v_registered from miras_private.workshop_registrations r where r.workshop_id = p_session_id;
  if p_capacity < v_registered then
    return jsonb_build_object('ok', false, 'code', 'capacity_below_registered', 'registered', v_registered);
  end if;
  update miras_private.workshops set capacity = p_capacity where id = p_session_id;
  perform miras_private.log_audit(v_event_id, 'event', v_event_id::text, 'session_capacity_updated',
    jsonb_build_object('session_id', p_session_id, 'capacity', p_capacity));
  return jsonb_build_object('ok', true);
end;
$$;

-- ----------------------------------------------------------------------------
-- 6. Grants
-- ----------------------------------------------------------------------------
revoke all on function miras_private.register_session_internal(bigint, bigint) from public, anon, authenticated, service_role;
revoke all on function miras_private.withdraw_session_internal(bigint, bigint) from public, anon, authenticated, service_role;
revoke all on function public.admin_list_sessions(bigint) from public, anon, service_role;
grant execute on function public.admin_list_sessions(bigint) to authenticated;
revoke all on function public.admin_set_sessions_registration(bigint, boolean) from public, anon, service_role;
grant execute on function public.admin_set_sessions_registration(bigint, boolean) to authenticated;
revoke all on function public.admin_set_session_capacity(bigint, integer) from public, anon, service_role;
grant execute on function public.admin_set_session_capacity(bigint, integer) to authenticated;
