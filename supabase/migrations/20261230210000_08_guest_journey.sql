-- ============================================================================
-- Migration 08 (release 1.02): the guest journey «رحلتي مع مراس».
--   Workshops, registration, pre/post tests, evaluations, points, certificates
--   and one-time achievement notices.
-- Every rule is decided here, not in the page: points, stage gates, seats, time
-- conflicts and certificates. Correct answers never leave the database.
-- No workshop, question or certificate text is inserted by this file.
-- Existing invitations, replies, links and check-ins are not changed.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. General evaluation window (opens 3:00 pm on 16 January, no closing time)
-- ----------------------------------------------------------------------------
alter table miras_private.events
  add column evaluation_opens_at timestamptz,
  add column evaluation_closes_at timestamptz,
  add constraint events_evaluation_window_chk check (
    evaluation_closes_at is null
    or (evaluation_opens_at is not null and evaluation_closes_at > evaluation_opens_at)
  );

update miras_private.events
   set evaluation_opens_at = '2027-01-16 15:00:00+03'
 where season_event_id = 9;

-- ----------------------------------------------------------------------------
-- 2. Tables
-- ----------------------------------------------------------------------------
create table miras_private.workshops (
  id bigint generated always as identity primary key,
  event_id bigint not null references miras_private.events(id) on delete restrict,
  title text not null check (char_length(btrim(title)) between 2 and 120),
  room text not null check (char_length(btrim(room)) between 2 and 120),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  -- NULL = unlimited. 0 = closed to everyone except VIP guests.
  capacity integer check (capacity is null or capacity >= 0),
  is_visible boolean not null default true,
  is_sample boolean not null default false,
  created_at timestamptz not null default now(),
  constraint workshops_time_order_chk check (ends_at > starts_at),
  constraint workshops_id_event_unique unique (id, event_id)
);
create index workshops_event_start_idx on miras_private.workshops (event_id, starts_at);

create table miras_private.workshop_questions (
  id bigint generated always as identity primary key,
  workshop_id bigint not null references miras_private.workshops(id) on delete cascade,
  sort_order integer not null,
  prompt text not null check (char_length(btrim(prompt)) between 2 and 300),
  options text[] not null check (cardinality(options) between 2 and 6),
  correct_index integer not null check (correct_index >= 0),
  constraint workshop_questions_correct_chk check (correct_index < cardinality(options)),
  constraint workshop_questions_order_unique unique (workshop_id, sort_order)
);

create table miras_private.workshop_registrations (
  id bigint generated always as identity primary key,
  invitation_id bigint not null,
  workshop_id bigint not null,
  event_id bigint not null,
  pass_nonce uuid not null unique,
  pass_hash bytea not null unique check (octet_length(pass_hash) = 32),
  attended_at timestamptz,
  attended_by uuid references auth.users(id) on delete set null,
  device_label text check (device_label is null or char_length(device_label) <= 120),
  created_at timestamptz not null default now(),
  constraint workshop_registrations_once_unique unique (invitation_id, workshop_id),
  constraint workshop_registrations_invitation_fkey
    foreign key (invitation_id, event_id) references miras_private.invitations(id, event_id) on delete cascade,
  constraint workshop_registrations_workshop_fkey
    foreign key (workshop_id, event_id) references miras_private.workshops(id, event_id) on delete restrict
);
create index workshop_registrations_workshop_idx on miras_private.workshop_registrations (workshop_id);
create index workshop_registrations_attended_by_idx
  on miras_private.workshop_registrations (attended_by) where attended_by is not null;

create table miras_private.workshop_tests (
  registration_id bigint not null references miras_private.workshop_registrations(id) on delete cascade,
  phase text not null check (phase in ('pre', 'post')),
  answers integer[] not null,
  score integer not null check (score >= 0),
  total integer not null check (total > 0),
  submitted_at timestamptz not null default now(),
  primary key (registration_id, phase),
  constraint workshop_tests_score_chk check (score <= total)
);

create table miras_private.evaluations (
  id bigint generated always as identity primary key,
  invitation_id bigint not null references miras_private.invitations(id) on delete cascade,
  -- NULL = general evaluation of the whole event
  registration_id bigint references miras_private.workshop_registrations(id) on delete cascade,
  ratings jsonb not null check (jsonb_typeof(ratings) = 'object'),
  comment text check (comment is null or char_length(comment) <= 500),
  submitted_at timestamptz not null default now()
);
create unique index evaluations_general_once_uidx
  on miras_private.evaluations (invitation_id) where registration_id is null;
create unique index evaluations_workshop_once_uidx
  on miras_private.evaluations (registration_id) where registration_id is not null;

-- Which achievement windows a guest has already seen
create table miras_private.journey_notices (
  invitation_id bigint not null references miras_private.invitations(id) on delete cascade,
  notice_key text not null check (notice_key ~ '^(yes|hall|ge|(at|pre|post|ev):[0-9]+)$'),
  seen_at timestamptz not null default now(),
  primary key (invitation_id, notice_key)
);

-- Without a row here no certificate is issued
create table miras_private.certificate_templates (
  event_id bigint not null references miras_private.events(id) on delete cascade,
  kind text not null check (kind in ('event', 'workshop')),
  heading text not null,
  intro text not null,
  -- {الورشة} is replaced by the workshop title
  statement text not null,
  subtitle text not null,
  date_line text not null,
  is_sample boolean not null default false,
  primary key (event_id, kind)
);

do $$
declare
  v_table text;
begin
  foreach v_table in array array['workshops', 'workshop_questions', 'workshop_registrations',
    'workshop_tests', 'evaluations', 'journey_notices', 'certificate_templates'] loop
    execute format('alter table miras_private.%I enable row level security', v_table);
    execute format('alter table miras_private.%I force row level security', v_table);
    execute format('revoke all on table miras_private.%I from public, anon, authenticated, service_role', v_table);
  end loop;
end $$;
revoke all on all sequences in schema miras_private from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 3. Internal helpers
-- ----------------------------------------------------------------------------
create function miras_private.derive_workshop_pass(p_nonce uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_secret text;
begin
  select ds.decrypted_secret into v_secret
  from vault.decrypted_secrets ds
  where ds.name = 'miras_qr_hmac_secret'
  limit 1;

  if v_secret is null or char_length(v_secret) < 32 then
    raise exception 'Vault secret miras_qr_hmac_secret is missing or too short (minimum 32 chars).';
  end if;

  return 'wqr_' || replace(replace(replace(rtrim(encode(
    extensions.hmac(convert_to('miras-workshop-v1:' || p_nonce::text, 'UTF8'), convert_to(v_secret, 'UTF8'), 'sha256'),
    'base64'), '='), '+', '-'), '/', '_'), E'\n', '');
end;
$$;

-- The time used by every journey rule for one guest
create function miras_private.journey_now(p_invitation_id bigint)
returns timestamptz
language sql
stable
security definer
set search_path = ''
as $$
  select now();
$$;

create function miras_private.workshops_overlap(
  p_start_a timestamptz, p_end_a timestamptz, p_start_b timestamptz, p_end_b timestamptz
)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select p_start_a < p_end_b and p_start_b < p_end_a;
$$;

create function miras_private.evaluation_state(p_invitation_id bigint)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when e.evaluation_opens_at is null or t.at < e.evaluation_opens_at then 'before'
    when e.evaluation_closes_at is not null and t.at >= e.evaluation_closes_at then 'closed'
    else 'open'
  end
  from miras_private.invitations i
  join miras_private.events e on e.id = i.event_id
  cross join lateral (select miras_private.journey_now(i.id) as at) t
  where i.id = p_invitation_id;
$$;

-- Resolves a guest link and locks its invitation (event, invitation, token order).
-- o_code is NULL only for a valid link of a confirmed guest.
create function miras_private.lock_guest_invitation_internal(
  p_invite_token text,
  out o_code text,
  out o_id bigint,
  out o_event_id bigint,
  out o_category text,
  out o_checked_in boolean
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hash bytea;
  v_tok_id bigint;
  v_evt_status text;
  v_inv miras_private.invitations%rowtype;
  v_tok miras_private.invitation_tokens%rowtype;
begin
  o_code := 'invalid_token';
  if p_invite_token is null or char_length(btrim(p_invite_token)) < 20 then
    return;
  end if;
  v_hash := miras_private.hash_token(p_invite_token);

  select t.id, i.id, i.event_id into v_tok_id, o_id, o_event_id
  from miras_private.invitation_tokens t
  join miras_private.invitations i on i.id = t.invitation_id
  where t.token_hash = v_hash and t.token_purpose = 'invite'
  limit 1;
  if not found then
    return;
  end if;

  select e.status into v_evt_status from miras_private.events e where e.id = o_event_id for share;
  select * into v_inv from miras_private.invitations i where i.id = o_id for update;
  select * into v_tok from miras_private.invitation_tokens t
  where t.id = v_tok_id and t.invitation_id = o_id and t.token_hash = v_hash for update;
  if not found then
    return;
  end if;

  o_category := v_inv.guest_category;
  o_checked_in := v_inv.checked_in_at is not null;
  o_code := case
    when v_evt_status is distinct from 'published' then 'event_unavailable'
    when v_inv.invitation_status <> 'active' then 'invitation_cancelled'
    when v_tok.revoked_at is not null then 'token_revoked'
    when v_tok.expires_at is not null and v_tok.expires_at <= now() then 'token_expired'
    when v_inv.rsvp_status <> 'confirmed' then 'not_confirmed'
  end;
end;
$$;

-- The whole journey of one guest. Points: confirm 10, hall 20, general evaluation 20,
-- each workshop 25 (attendance 10, pre-test 5, post-test 5, evaluation 5).
-- A workshop that ended without attendance leaves the calculation.
create function miras_private.build_journey_internal(p_invitation_id bigint)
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
      'room', w.room,
      'starts_at', w.starts_at,
      'ends_at', w.ends_at,
      'is_sample', w.is_sample,
      'full', v_full,
      'reserved', v_inv.guest_category = 'vip',
      'conflict', v_conflict,
      'can_register', w.reg_id is null and v_conflict is null and v_now < w.ends_at
        and (not v_full or v_inv.guest_category = 'vip'),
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

-- An apology or a cancelled invitation frees the seats
create function miras_private.release_workshop_seats()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.rsvp_status <> 'confirmed' or new.invitation_status <> 'active' then
    delete from miras_private.workshop_registrations r
    where r.invitation_id = new.id and r.attended_at is null;
  end if;
  return null;
end;
$$;

create trigger invitations_release_workshops_trig
  after update of rsvp_status, invitation_status on miras_private.invitations
  for each row execute function miras_private.release_workshop_seats();

-- ----------------------------------------------------------------------------
-- 4. Guest functions. The link token decides whose journey is read or changed;
--    no function accepts an invitation number.
-- ----------------------------------------------------------------------------
create function public.get_public_journey(p_invite_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_out jsonb := public.get_public_invitation(p_invite_token);
  v_id bigint;
begin
  if (v_out ->> 'ok')::boolean is distinct from true then
    return v_out;
  end if;
  select t.invitation_id into v_id
  from miras_private.invitation_tokens t
  where t.token_hash = miras_private.hash_token(p_invite_token) and t.token_purpose = 'invite';
  return v_out || jsonb_build_object('journey', miras_private.build_journey_internal(v_id));
end;
$$;

create function public.ack_public_notice(p_invite_token text, p_key text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;
  -- Only an achievement that really happened can be marked as seen
  if (miras_private.build_journey_internal(g.o_id) -> 'notices') ? coalesce(p_key, '') then
    insert into miras_private.journey_notices (invitation_id, notice_key) values (g.o_id, p_key)
    on conflict do nothing;
  end if;
  return jsonb_build_object('ok', true);
end;
$$;

create function public.register_public_workshop(p_invite_token text, p_workshop_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_w miras_private.workshops%rowtype;
  v_nonce uuid := gen_random_uuid();
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;

  -- The workshop lock makes the seat count exact when two guests press together
  select * into v_w from miras_private.workshops s
  where s.id = p_workshop_id and s.event_id = g.o_event_id and s.is_visible
  for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'workshop_not_found');
  end if;

  if exists (select 1 from miras_private.workshop_registrations r
             where r.invitation_id = g.o_id and r.workshop_id = v_w.id) then
    return public.get_public_journey(p_invite_token) || '{"duplicate": true}'::jsonb;
  end if;

  if miras_private.journey_now(g.o_id) >= v_w.ends_at then
    return jsonb_build_object('ok', false, 'code', 'workshop_ended');
  end if;

  if exists (
    select 1 from miras_private.workshop_registrations r
    join miras_private.workshops s on s.id = r.workshop_id
    where r.invitation_id = g.o_id
      and miras_private.workshops_overlap(s.starts_at, s.ends_at, v_w.starts_at, v_w.ends_at)
  ) then
    return jsonb_build_object('ok', false, 'code', 'time_conflict');
  end if;

  if g.o_category <> 'vip' and v_w.capacity is not null and (
    select count(*) from miras_private.workshop_registrations r where r.workshop_id = v_w.id) >= v_w.capacity then
    return jsonb_build_object('ok', false, 'code', 'workshop_full');
  end if;

  insert into miras_private.workshop_registrations (invitation_id, workshop_id, event_id, pass_nonce, pass_hash)
  values (g.o_id, v_w.id, g.o_event_id, v_nonce,
          miras_private.hash_token(miras_private.derive_workshop_pass(v_nonce)));

  perform miras_private.log_audit(g.o_event_id, 'invitation', g.o_id::text, 'guest_workshop_registered',
    jsonb_build_object('workshop_id', v_w.id));
  return public.get_public_journey(p_invite_token);
end;
$$;

create function public.cancel_public_workshop(p_invite_token text, p_workshop_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_r record;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;

  select r.id, r.attended_at, s.ends_at into v_r
  from miras_private.workshop_registrations r
  join miras_private.workshops s on s.id = r.workshop_id
  where r.invitation_id = g.o_id and r.workshop_id = p_workshop_id
  for update of r;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_registered');
  end if;
  if v_r.attended_at is not null then
    return jsonb_build_object('ok', false, 'code', 'already_attended');
  end if;
  if miras_private.journey_now(g.o_id) >= v_r.ends_at then
    return jsonb_build_object('ok', false, 'code', 'workshop_ended');
  end if;

  delete from miras_private.workshop_registrations r where r.id = v_r.id;
  perform miras_private.log_audit(g.o_event_id, 'invitation', g.o_id::text, 'guest_workshop_cancelled',
    jsonb_build_object('workshop_id', p_workshop_id));
  return public.get_public_journey(p_invite_token);
end;
$$;

-- Questions and choices only. The correct answers are never returned.
create function public.get_public_workshop_test(p_invite_token text, p_workshop_id bigint, p_phase text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_reg miras_private.workshop_registrations%rowtype;
  v_questions jsonb;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;
  if p_phase is null or p_phase not in ('pre', 'post') then
    return jsonb_build_object('ok', false, 'code', 'invalid_phase');
  end if;

  select * into v_reg from miras_private.workshop_registrations r
  where r.invitation_id = g.o_id and r.workshop_id = p_workshop_id;
  if not found or v_reg.attended_at is null then
    return jsonb_build_object('ok', false, 'code', 'workshop_not_attended');
  end if;
  if p_phase = 'post' and not exists (
    select 1 from miras_private.workshop_tests t where t.registration_id = v_reg.id and t.phase = 'pre') then
    return jsonb_build_object('ok', false, 'code', 'pre_test_required');
  end if;
  if exists (select 1 from miras_private.workshop_tests t where t.registration_id = v_reg.id and t.phase = p_phase) then
    return jsonb_build_object('ok', false, 'code', 'already_submitted');
  end if;

  select jsonb_agg(jsonb_build_object('prompt', q.prompt, 'options', to_jsonb(q.options)) order by q.sort_order)
    into v_questions
  from miras_private.workshop_questions q where q.workshop_id = p_workshop_id;
  if v_questions is null then
    return jsonb_build_object('ok', false, 'code', 'test_unavailable');
  end if;
  return jsonb_build_object('ok', true, 'questions', v_questions);
end;
$$;

create function public.submit_public_workshop_test(
  p_invite_token text, p_workshop_id bigint, p_phase text, p_answers integer[]
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_reg miras_private.workshop_registrations%rowtype;
  v_total integer;
  v_score integer;
  v_valid integer;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;
  if p_phase is null or p_phase not in ('pre', 'post') then
    return jsonb_build_object('ok', false, 'code', 'invalid_phase');
  end if;

  select * into v_reg from miras_private.workshop_registrations r
  where r.invitation_id = g.o_id and r.workshop_id = p_workshop_id
  for update;
  if not found or v_reg.attended_at is null then
    return jsonb_build_object('ok', false, 'code', 'workshop_not_attended');
  end if;
  if p_phase = 'post' and not exists (
    select 1 from miras_private.workshop_tests t where t.registration_id = v_reg.id and t.phase = 'pre') then
    return jsonb_build_object('ok', false, 'code', 'pre_test_required');
  end if;
  if exists (select 1 from miras_private.workshop_tests t where t.registration_id = v_reg.id and t.phase = p_phase) then
    return public.get_public_journey(p_invite_token) || '{"duplicate": true}'::jsonb;
  end if;

  select count(*),
         count(*) filter (where a.answer between 0 and cardinality(q.options) - 1),
         count(*) filter (where a.answer = q.correct_index)
    into v_total, v_valid, v_score
  from (select x.*, row_number() over (order by x.sort_order) as n
        from miras_private.workshop_questions x where x.workshop_id = p_workshop_id) q
  left join lateral (select p_answers[q.n::integer] as answer) a on true;

  if v_total = 0 then
    return jsonb_build_object('ok', false, 'code', 'test_unavailable');
  end if;
  if p_answers is null or cardinality(p_answers) <> v_total or v_valid <> v_total then
    return jsonb_build_object('ok', false, 'code', 'invalid_answers');
  end if;

  insert into miras_private.workshop_tests (registration_id, phase, answers, score, total)
  values (v_reg.id, p_phase, p_answers, v_score, v_total);
  perform miras_private.log_audit(g.o_event_id, 'invitation', g.o_id::text, 'guest_test_submitted',
    jsonb_build_object('workshop_id', p_workshop_id, 'phase', p_phase));
  return public.get_public_journey(p_invite_token);
end;
$$;

-- p_workshop_id NULL = general evaluation of the event
create function public.submit_public_evaluation(
  p_invite_token text, p_ratings jsonb, p_comment text default null, p_workshop_id bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_reg miras_private.workshop_registrations%rowtype;
  v_keys text[];
  v_state text;
begin
  select * into g from miras_private.lock_guest_invitation_internal(p_invite_token);
  if g.o_code is not null then
    return jsonb_build_object('ok', false, 'code', g.o_code);
  end if;

  if p_workshop_id is null then
    v_keys := array['content', 'organization', 'overall'];
    if exists (select 1 from miras_private.evaluations x where x.invitation_id = g.o_id and x.registration_id is null) then
      return public.get_public_journey(p_invite_token) || '{"duplicate": true}'::jsonb;
    end if;
    if not g.o_checked_in then
      return jsonb_build_object('ok', false, 'code', 'not_checked_in');
    end if;
    v_state := miras_private.evaluation_state(g.o_id);
    if v_state <> 'open' then
      return jsonb_build_object('ok', false, 'code',
        case v_state when 'closed' then 'evaluation_closed' else 'evaluation_not_open' end);
    end if;
    if exists (
      select 1 from miras_private.workshop_registrations r
      where r.invitation_id = g.o_id and r.attended_at is not null
        and not exists (select 1 from miras_private.evaluations x where x.registration_id = r.id)
    ) then
      return jsonb_build_object('ok', false, 'code', 'workshop_steps_pending');
    end if;
  else
    v_keys := array['content', 'trainer'];
    select * into v_reg from miras_private.workshop_registrations r
    where r.invitation_id = g.o_id and r.workshop_id = p_workshop_id
    for update;
    if not found or v_reg.attended_at is null then
      return jsonb_build_object('ok', false, 'code', 'workshop_not_attended');
    end if;
    if exists (select 1 from miras_private.evaluations x where x.registration_id = v_reg.id) then
      return public.get_public_journey(p_invite_token) || '{"duplicate": true}'::jsonb;
    end if;
    if not exists (select 1 from miras_private.workshop_tests t where t.registration_id = v_reg.id and t.phase = 'post') then
      return jsonb_build_object('ok', false, 'code', 'post_test_required');
    end if;
  end if;

  -- Exactly the expected stars, each a whole number from 1 to 5
  if p_ratings is null or jsonb_typeof(p_ratings) <> 'object' then
    return jsonb_build_object('ok', false, 'code', 'invalid_ratings');
  end if;
  if (select array_agg(k order by k) from jsonb_object_keys(p_ratings) k) is distinct from v_keys
     or exists (select 1 from jsonb_each(p_ratings) r where r.value not in ('1', '2', '3', '4', '5')) then
    return jsonb_build_object('ok', false, 'code', 'invalid_ratings');
  end if;

  insert into miras_private.evaluations (invitation_id, registration_id, ratings, comment)
  values (g.o_id, v_reg.id, p_ratings, nullif(left(btrim(coalesce(p_comment, '')), 500), ''));
  perform miras_private.log_audit(g.o_event_id, 'invitation', g.o_id::text, 'guest_evaluation_submitted',
    jsonb_build_object('workshop_id', p_workshop_id));
  return public.get_public_journey(p_invite_token);
end;
$$;

-- The certificate text is returned only after the matching evaluation is stored
create function public.get_public_certificate(p_invite_token text, p_workshop_id bigint default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  g record;
  v_title text;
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
    select s.title into v_title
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
    'heading', v_c.heading,
    'intro', v_c.intro,
    'statement', replace(v_c.statement, '{الورشة}', coalesce(v_title, '')),
    'subtitle', v_c.subtitle,
    'date_line', v_c.date_line,
    'is_sample', v_c.is_sample
  ));
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. Admin: edit the evaluation window, and read it with the event
-- ----------------------------------------------------------------------------
create function public.admin_set_evaluation_window(
  p_event_id bigint, p_opens_at timestamptz, p_closes_at timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform miras_private.require_event_access(p_event_id, array['super_admin', 'event_manager']);
  if p_opens_at is null or (p_closes_at is not null and p_closes_at <= p_opens_at) then
    return jsonb_build_object('ok', false, 'code', 'invalid_evaluation_window');
  end if;
  update miras_private.events
     set evaluation_opens_at = p_opens_at,
         evaluation_closes_at = p_closes_at,
         updated_by = (select auth.uid())
   where id = p_event_id;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'event_not_found');
  end if;
  perform miras_private.log_audit(p_event_id, 'event', p_event_id::text, 'evaluation_window_updated',
    jsonb_build_object('opens_at', p_opens_at, 'closes_at', p_closes_at));
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.admin_list_events()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_role text := miras_private.current_admin_role();
begin
  if v_role is null or v_role not in ('super_admin', 'event_manager', 'invitation_operator', 'checkin_staff', 'viewer') then
    raise exception 'Insufficient permissions' using errcode = '42501';
  end if;

  return coalesce(
    (
      select jsonb_agg(
        jsonb_build_object(
          'id', e.id,
          'season_event_id', e.season_event_id,
          'slug', e.slug,
          'title', e.title,
          'subtitle', e.subtitle,
          'event_type', e.event_type,
          'execution_mode', e.execution_mode,
          'description', e.description,
          'hijri_date_label', e.hijri_date_label,
          'gregorian_date_label', e.gregorian_date_label,
          'timezone', e.timezone,
          'start_at', e.start_at,
          'end_at', e.end_at,
          'venue_name', e.venue_name,
          'venue_address', e.venue_address,
          'venue_map_url', e.venue_map_url,
          'dress_code', e.dress_code,
          'invitation_image_path', e.invitation_image_path,
          'invitation_cover_path', e.invitation_cover_path,
          'whatsapp_template', case
            when v_role in ('super_admin', 'event_manager', 'invitation_operator') then e.whatsapp_template
            else null
          end,
          'rsvp_deadline_at', e.rsvp_deadline_at,
          'checkin_opens_at', e.checkin_opens_at,
          'checkin_closes_at', e.checkin_closes_at,
          'evaluation_opens_at', e.evaluation_opens_at,
          'evaluation_closes_at', e.evaluation_closes_at,
          'capacity', e.capacity,
          'status', e.status
        )
        order by e.start_at desc
      )
      from miras_private.events e
      where miras_private.can_access_event(
        e.id,
        array['super_admin', 'event_manager', 'invitation_operator', 'checkin_staff', 'viewer']
      )
    ),
    '[]'::jsonb
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- 6. Grants
-- ----------------------------------------------------------------------------
revoke all on function miras_private.derive_workshop_pass(uuid) from public, anon, authenticated, service_role;
revoke all on function miras_private.journey_now(bigint) from public, anon, authenticated, service_role;
revoke all on function miras_private.workshops_overlap(timestamptz, timestamptz, timestamptz, timestamptz) from public, anon, authenticated, service_role;
revoke all on function miras_private.evaluation_state(bigint) from public, anon, authenticated, service_role;
revoke all on function miras_private.lock_guest_invitation_internal(text) from public, anon, authenticated, service_role;
revoke all on function miras_private.build_journey_internal(bigint) from public, anon, authenticated, service_role;
revoke all on function miras_private.release_workshop_seats() from public, anon, authenticated, service_role;

revoke all on function public.get_public_journey(text) from public, service_role;
grant execute on function public.get_public_journey(text) to anon, authenticated;
revoke all on function public.ack_public_notice(text, text) from public, service_role;
grant execute on function public.ack_public_notice(text, text) to anon, authenticated;
revoke all on function public.register_public_workshop(text, bigint) from public, service_role;
grant execute on function public.register_public_workshop(text, bigint) to anon, authenticated;
revoke all on function public.cancel_public_workshop(text, bigint) from public, service_role;
grant execute on function public.cancel_public_workshop(text, bigint) to anon, authenticated;
revoke all on function public.get_public_workshop_test(text, bigint, text) from public, service_role;
grant execute on function public.get_public_workshop_test(text, bigint, text) to anon, authenticated;
revoke all on function public.submit_public_workshop_test(text, bigint, text, integer[]) from public, service_role;
grant execute on function public.submit_public_workshop_test(text, bigint, text, integer[]) to anon, authenticated;
revoke all on function public.submit_public_evaluation(text, jsonb, text, bigint) from public, service_role;
grant execute on function public.submit_public_evaluation(text, jsonb, text, bigint) to anon, authenticated;
revoke all on function public.get_public_certificate(text, bigint) from public, service_role;
grant execute on function public.get_public_certificate(text, bigint) to anon, authenticated;

revoke all on function public.admin_set_evaluation_window(bigint, timestamptz, timestamptz) from public, anon, service_role;
grant execute on function public.admin_set_evaluation_window(bigint, timestamptz, timestamptz) to authenticated;
