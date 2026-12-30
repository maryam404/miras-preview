-- ============================================================================
-- Migration 06: Invitation launch 1.01 (event 9 details, link lifetime, messages)
-- Status: NOT APPLIED — requires explicit approval.
-- Migrations 01-05 are unchanged. Functions below are re-created from them with
-- the same signatures, so their existing grants stay in force.
--
--  1. Event 9: 09:00-17:00 Riyadh, venue, map, no RSVP deadline, published.
--  2. QR pass works 08:00-17:00 on the day (editable through
--     admin_update_event_details); guest links live until 30 April 2027.
--  3. RSVP can be changed until the event ends.
--  4. Guest page receives a masked phone and the check-in window.
--  5. Saudi mobile numbers only; guest name limited to 60 characters.
--  6. Per-invitation message text and manual email status.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Columns and constraints
-- ----------------------------------------------------------------------------
alter table miras_private.events
  add column if not exists invite_links_expire_at timestamptz;

comment on column miras_private.events.invite_links_expire_at is
  'انتهاء روابط المدعوين لهذه الفعالية. فارغ = يوم بعد نهاية اللقاء. لا يؤثر في صلاحية باركود الدخول.';

-- Message templates keep {الاسم} and {الرابط} placeholders; a raw link never lands here.
alter table miras_private.events
  add constraint events_whatsapp_template_safe_chk check (
    whatsapp_template is null
    or (char_length(whatsapp_template) <= 3000 and whatsapp_template !~ 'inv_[A-Za-z0-9_-]{20,}')
  );

alter table miras_private.invitations
  add column if not exists message_text text,
  add column if not exists email_send_status text not null default 'not_sent',
  add column if not exists email_sent_at timestamptz,
  add column if not exists email_send_count integer not null default 0;

alter table miras_private.invitations
  add constraint invitations_message_text_chk check (
    message_text is null
    or (char_length(message_text) <= 3000 and message_text !~ 'inv_[A-Za-z0-9_-]{20,}')
  ),
  add constraint invitations_email_status_chk check (email_send_status in ('not_sent', 'sent', 'failed')),
  add constraint invitations_email_count_chk check (email_send_count >= 0),
  add constraint invitations_full_name_60_chk check (char_length(btrim(full_name)) <= 60);

-- ----------------------------------------------------------------------------
-- 2. Helpers
-- ----------------------------------------------------------------------------
create or replace function miras_private.normalize_phone(p_raw text)
returns text
language sql
immutable
strict
set search_path = ''
as $$
  -- Saudi mobiles only: 05xxxxxxxx, 5xxxxxxxx, 9665xxxxxxxx, +9665..., 009665...
  -- Anything shorter, longer or foreign returns NULL and is never truncated.
  select '966' || (regexp_match(
    regexp_replace(translate(p_raw, '٠١٢٣٤٥٦٧٨٩', '0123456789'), '[^0-9]', '', 'g'),
    '^(?:0|966|00966)?(5[0-9]{8})$'
  ))[1];
$$;

comment on function miras_private.normalize_phone(text) is
  'تطبيع الجوال السعودي إلى 9665XXXXXXXX. يعيد NULL لأي رقم ناقص أو زائد أو غير سعودي.';

create or replace function miras_private.mask_phone(p_phone_e164 text)
returns text
language sql
immutable
strict
set search_path = ''
as $$
  select '05xxxxx' || right(p_phone_e164, 3);
$$;

revoke all on function miras_private.mask_phone(text) from public, anon, authenticated, service_role;

create or replace function miras_private.invite_link_expiry(p_event_id bigint, p_default timestamptz)
returns timestamptz
language sql
stable
security definer
set search_path = ''
as $$
  -- greatest() ignores NULL, so events without a custom lifetime keep the default.
  select greatest(e.invite_links_expire_at, p_default)
  from miras_private.events e
  where e.id = p_event_id;
$$;

revoke all on function miras_private.invite_link_expiry(bigint, timestamptz)
  from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 3. Token issue and schedule sync honour the event-level link lifetime
-- ----------------------------------------------------------------------------
create or replace function miras_private.issue_invite_token_internal(
  p_invitation_id bigint,
  p_expires_at timestamptz default null,
  p_reason text default 'issued'
)
returns table (
  token_id bigint,
  token_version integer,
  raw_invite_token text
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old_id bigint;
  v_next_version integer;
  v_raw text;
  v_new_vault_secret_id uuid;
  v_new_id bigint;
  v_now timestamptz := now();
  v_expires_at timestamptz;
begin
  -- The event-level link lifetime (when set) wins over the caller's default.
  select miras_private.invite_link_expiry(i.event_id, p_expires_at)
    into v_expires_at
  from miras_private.invitations i
  where i.id = p_invitation_id;

  -- Caller MUST already hold `invitations FOR UPDATE` lock to follow canonical order.
  select t.id
    into v_old_id
  from miras_private.invitation_tokens t
  where t.invitation_id = p_invitation_id
    and t.token_purpose = 'invite'
    and t.revoked_at is null
  for update;

  select coalesce(max(t.token_version), 0) + 1
    into v_next_version
  from miras_private.invitation_tokens t
  where t.invitation_id = p_invitation_id
    and t.token_purpose = 'invite';

  v_raw := miras_private.generate_secure_token('inv', 32);

  v_new_vault_secret_id := vault.create_secret(
    v_raw,
    'miras_invite_' || p_invitation_id::text || '_v' || v_next_version::text,
    'Encrypted active invite token for single-row audited admin recovery'
  );

  if v_old_id is not null then
    update miras_private.invitation_tokens
       set revoked_at = v_now,
           revoked_by = (select auth.uid()),
           revoke_reason = left(coalesce(p_reason, 'reissued'), 300),
           vault_secret_id = null
     where id = v_old_id;
  end if;

  insert into miras_private.invitation_tokens (
    invitation_id,
    token_purpose,
    token_hash,
    token_version,
    vault_secret_id,
    expires_at,
    issued_by
  ) values (
    p_invitation_id,
    'invite',
    miras_private.hash_token(v_raw),
    v_next_version,
    v_new_vault_secret_id,
    v_expires_at,
    (select auth.uid())
  )
  returning id into v_new_id;

  if v_old_id is not null then
    update miras_private.invitation_tokens
       set replaced_by_id = v_new_id
     where id = v_old_id;
  end if;

  -- v3: Delete every old/orphaned Vault secret for this invitation immediately,
  -- keeping ONLY the newly created active secret.
  perform miras_private.purge_invitation_vault_secrets_internal(
    p_invitation_id,
    v_new_vault_secret_id
  );

  return query select v_new_id, v_next_version, v_raw;
end;
$$;

create or replace function miras_private.sync_event_token_expiries_internal(
  p_event_id bigint,
  p_end_at timestamptz,
  p_checkin_closes_at timestamptz
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_invite_expires timestamptz := miras_private.invite_link_expiry(p_event_id, p_end_at + interval '1 day');
  v_qr_expires timestamptz := coalesce(p_checkin_closes_at, p_end_at + interval '30 minutes');
  v_synced_invite integer := 0;
  v_synced_qr integer := 0;
begin
  update miras_private.invitation_tokens t
     set expires_at = v_invite_expires
    from miras_private.invitations i
   where i.id = t.invitation_id
     and i.event_id = p_event_id
     and i.invitation_status = 'active'
     and t.token_purpose = 'invite'
     and t.revoked_at is null;
  get diagnostics v_synced_invite = row_count;

  update miras_private.invitation_tokens t
     set expires_at = v_qr_expires
    from miras_private.invitations i
   where i.id = t.invitation_id
     and i.event_id = p_event_id
     and i.invitation_status = 'active'
     and i.rsvp_status = 'confirmed'
     and t.token_purpose = 'qr'
     and t.revoked_at is null;
  get diagnostics v_synced_qr = row_count;

  return jsonb_build_object(
    'invite_expires_at', v_invite_expires,
    'qr_expires_at', v_qr_expires,
    'synced_invite_tokens', v_synced_invite,
    'synced_qr_tokens', v_synced_qr
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. Guest functions
-- ----------------------------------------------------------------------------
create or replace function public.get_public_invitation(p_invite_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hash bytea;
  v_tok_id bigint;
  v_inv_id bigint;
  v_evt_id bigint;
  v_evt miras_private.events%rowtype;
  v_inv miras_private.invitations%rowtype;
  v_tok miras_private.invitation_tokens%rowtype;
  v_qr_tok miras_private.invitation_tokens%rowtype;
  v_agenda jsonb;
  v_qr_payload text := null;
  v_now timestamptz := now();
begin
  if p_invite_token is null or char_length(btrim(p_invite_token)) < 20 then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  v_hash := miras_private.hash_token(p_invite_token);

  -- Step 0: lock-free lookup to obtain IDs for canonical lock ordering
  select t.id, t.invitation_id, i.event_id
    into v_tok_id, v_inv_id, v_evt_id
  from miras_private.invitation_tokens t
  join miras_private.invitations i on i.id = t.invitation_id
  where t.token_hash = v_hash
    and t.token_purpose = 'invite'
  limit 1;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  -- Step 1: lock event FOR SHARE
  select * into v_evt
  from miras_private.events e
  where e.id = v_evt_id
  for share;

  if not found or v_evt.status <> 'published' then
    return jsonb_build_object('ok', false, 'code', 'event_unavailable');
  end if;

  -- Step 2: lock invitation FOR SHARE
  select * into v_inv
  from miras_private.invitations i
  where i.id = v_inv_id
  for share;

  if not found or v_inv.event_id <> v_evt_id then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  if v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;

  -- Step 3: re-read & lock invite token FOR UPDATE to verify it wasn't revoked mid-flight
  select * into v_tok
  from miras_private.invitation_tokens t
  where t.id = v_tok_id
    and t.invitation_id = v_inv.id
    and t.token_hash = v_hash
    and t.token_purpose = 'invite'
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  if v_tok.revoked_at is not null then
    return jsonb_build_object('ok', false, 'code', 'token_revoked');
  end if;

  if v_tok.expires_at is not null and v_tok.expires_at <= v_now then
    return jsonb_build_object('ok', false, 'code', 'token_expired');
  end if;

  update miras_private.invitation_tokens
     set last_used_at = v_now,
         use_count = use_count + 1
   where id = v_tok.id;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'start_time', to_char(a.start_time, 'HH24:MI'),
        'end_time', case when a.end_time is not null then to_char(a.end_time, 'HH24:MI') else null end,
        'title', a.title,
        'description', a.description,
        'speaker_name', a.speaker_name,
        'location_detail', a.location_detail
      )
      order by a.sort_order asc, a.start_time asc
    ),
    '[]'::jsonb
  )
    into v_agenda
  from miras_private.event_agenda_items a
  where a.event_id = v_evt.id
    and a.is_visible = true;

  -- Return separate QR pass ONLY when event published, invite active, RSVP confirmed,
  -- AND an active non-expired `qr` token exists under the same locked snapshot.
  if v_inv.rsvp_status = 'confirmed' then
    select * into v_qr_tok
    from miras_private.invitation_tokens t
    where t.invitation_id = v_inv.id
      and t.token_purpose = 'qr'
      and t.revoked_at is null
      and (t.expires_at is null or t.expires_at > v_now)
    for share;

    if found then
      v_qr_payload := miras_private.derive_qr_token(v_inv.id, v_qr_tok.token_version);
    end if;
  end if;

  return jsonb_build_object(
    'ok', true,
    'invitation', jsonb_build_object(
      'reference_code', v_inv.reference_code,
      'honorific', v_inv.honorific,
      'full_name', v_inv.full_name,
      'phone_masked', miras_private.mask_phone(v_inv.phone_e164),
      'organization', v_inv.organization,
      'guest_category', v_inv.guest_category,
      'seat_or_group', v_inv.seat_or_group,
      'max_companions', v_inv.max_companions,
      'companions_count', v_inv.companions_count,
      'invitation_status', v_inv.invitation_status,
      'rsvp_status', v_inv.rsvp_status,
      'rsvp_at', v_inv.rsvp_at,
      'rsvp_note', v_inv.rsvp_note,
      'checked_in', (v_inv.checked_in_at is not null),
      'checked_in_at', v_inv.checked_in_at,
      'qr_payload', v_qr_payload
    ),
    'event', jsonb_build_object(
      'title', v_evt.title,
      'subtitle', v_evt.subtitle,
      'event_type', v_evt.event_type,
      'execution_mode', v_evt.execution_mode,
      'description', v_evt.description,
      'hijri_date_label', v_evt.hijri_date_label,
      'gregorian_date_label', v_evt.gregorian_date_label,
      'timezone', v_evt.timezone,
      'start_at', v_evt.start_at,
      'end_at', v_evt.end_at,
      'venue_name', v_evt.venue_name,
      'venue_address', v_evt.venue_address,
      'venue_map_url', v_evt.venue_map_url,
      'dress_code', v_evt.dress_code,
      'invitation_image_path', v_evt.invitation_image_path,
      'invitation_cover_path', v_evt.invitation_cover_path,
      'rsvp_deadline_at', v_evt.rsvp_deadline_at,
      'rsvp_open', (
        v_now < v_evt.end_at
        and (v_evt.rsvp_deadline_at is null or v_now <= v_evt.rsvp_deadline_at)
      ),
      'checkin_opens_at', v_evt.checkin_opens_at,
      'checkin_closes_at', v_evt.checkin_closes_at
    ),
    'agenda', v_agenda
  );
end;
$$;

create or replace function public.submit_public_rsvp(
  p_invite_token text,
  p_rsvp_status text,
  p_note text default null,
  p_companions_count integer default 0
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hash bytea;
  v_tok_id bigint;
  v_inv_id bigint;
  v_evt_id bigint;
  v_evt miras_private.events%rowtype;
  v_inv miras_private.invitations%rowtype;
  v_tok miras_private.invitation_tokens%rowtype;
  v_qr_payload text := null;
  v_qr_expires timestamptz;
  v_now timestamptz := now();
  v_companions integer := coalesce(p_companions_count, 0);
begin
  if p_rsvp_status not in ('confirmed', 'declined') then
    return jsonb_build_object('ok', false, 'code', 'invalid_rsvp_status');
  end if;

  if p_invite_token is null or char_length(btrim(p_invite_token)) < 20 then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  v_hash := miras_private.hash_token(p_invite_token);

  -- Step 0: lock-free lookup
  select t.id, t.invitation_id, i.event_id
    into v_tok_id, v_inv_id, v_evt_id
  from miras_private.invitation_tokens t
  join miras_private.invitations i on i.id = t.invitation_id
  where t.token_hash = v_hash
    and t.token_purpose = 'invite'
  limit 1;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  -- Step 1: lock event FOR SHARE
  select * into v_evt
  from miras_private.events e
  where e.id = v_evt_id
  for share;

  if not found or v_evt.status <> 'published' then
    return jsonb_build_object('ok', false, 'code', 'event_unavailable');
  end if;

  -- Step 2: lock invitation FOR UPDATE
  select * into v_inv
  from miras_private.invitations i
  where i.id = v_inv_id
  for update;

  if not found or v_inv.event_id <> v_evt_id then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  -- Step 3: re-read & lock invite token FOR UPDATE AFTER locking invitation
  select * into v_tok
  from miras_private.invitation_tokens t
  where t.id = v_tok_id
    and t.invitation_id = v_inv.id
    and t.token_hash = v_hash
    and t.token_purpose = 'invite'
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  if v_tok.revoked_at is not null then
    return jsonb_build_object('ok', false, 'code', 'token_revoked');
  end if;

  if v_tok.expires_at is not null and v_tok.expires_at <= v_now then
    return jsonb_build_object('ok', false, 'code', 'token_expired');
  end if;

  if v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;

  -- No separate deadline is required: replies stay open until the event ends.
  if v_now >= v_evt.end_at then
    return jsonb_build_object('ok', false, 'code', 'event_ended');
  end if;

  if v_evt.rsvp_deadline_at is not null and v_now > v_evt.rsvp_deadline_at then
    return jsonb_build_object('ok', false, 'code', 'rsvp_closed');
  end if;

  if v_inv.checked_in_at is not null and p_rsvp_status = 'declined' then
    return jsonb_build_object('ok', false, 'code', 'already_checked_in');
  end if;

  if v_companions < 0 or v_companions > v_inv.max_companions then
    return jsonb_build_object('ok', false, 'code', 'invalid_companions_count');
  end if;

  update miras_private.invitations
     set rsvp_status = p_rsvp_status,
         rsvp_at = v_now,
         rsvp_note = nullif(left(btrim(coalesce(p_note, '')), 500), ''),
         companions_count = case when p_rsvp_status = 'confirmed' then v_companions else 0 end
   where id = v_inv.id;

  if p_rsvp_status = 'confirmed' then
    v_qr_expires := coalesce(v_evt.checkin_closes_at, v_evt.end_at + interval '30 minutes');
    -- Rotates automatically if previous QR token had expired
    select q.raw_qr_token
      into v_qr_payload
    from miras_private.ensure_or_rotate_qr_token_internal(
      v_inv.id,
      false,
      v_qr_expires,
      'rsvp_confirmed'
    ) q;
  else
    update miras_private.invitation_tokens
       set revoked_at = v_now,
           revoke_reason = 'guest_declined'
     where invitation_id = v_inv.id
       and token_purpose = 'qr'
       and revoked_at is null;
  end if;

  perform miras_private.log_audit(
    v_inv.event_id,
    'invitation',
    v_inv.id::text,
    'guest_rsvp_' || p_rsvp_status,
    jsonb_build_object(
      'reference_code', v_inv.reference_code,
      'companions_count', case when p_rsvp_status = 'confirmed' then v_companions else 0 end
    )
  );

  return jsonb_build_object(
    'ok', true,
    'rsvp_status', p_rsvp_status,
    'rsvp_at', v_now,
    'qr_payload', v_qr_payload
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. Admin functions
-- ----------------------------------------------------------------------------
create or replace function public.admin_create_invitation(
  p_event_id bigint,
  p_full_name text,
  p_guest_category text default 'regular',
  p_phone text default null,
  p_email text default null,
  p_organization text default null,
  p_job_title text default null,
  p_honorific text default null,
  p_seat_or_group text default null,
  p_max_companions integer default 0,
  p_admin_notes text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_phone_norm text := null;
  v_ref text;
  v_inv_id bigint;
  v_evt miras_private.events%rowtype;
  v_invite_token text;
  v_token_version integer;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager', 'invitation_operator']
  );

  if nullif(btrim(coalesce(p_full_name, '')), '') is null
     or char_length(btrim(p_full_name)) < 2
     or char_length(btrim(p_full_name)) > 60 then
    return jsonb_build_object('ok', false, 'code', 'invalid_name');
  end if;

  if p_guest_category not in ('regular', 'vip', 'team', 'speaker') then
    return jsonb_build_object('ok', false, 'code', 'invalid_category');
  end if;

  if coalesce(p_max_companions, 0) < 0 or coalesce(p_max_companions, 0) > 10 then
    return jsonb_build_object('ok', false, 'code', 'invalid_max_companions');
  end if;

  -- Step 1: lock event FOR SHARE
  select * into v_evt
  from miras_private.events e
  where e.id = p_event_id
  for share;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'event_not_found');
  end if;

  if p_phone is not null and btrim(p_phone) <> '' then
    v_phone_norm := miras_private.normalize_phone(p_phone);
    if v_phone_norm is null then
      return jsonb_build_object('ok', false, 'code', 'invalid_phone');
    end if;
  end if;

  v_ref := miras_private.next_reference_code(p_event_id);

  begin
    insert into miras_private.invitations (
      event_id, reference_code, honorific, full_name, organization,
      job_title, phone_raw, phone_e164, email, guest_category,
      seat_or_group, max_companions, admin_notes, created_by, updated_by
    ) values (
      p_event_id,
      v_ref,
      nullif(btrim(coalesce(p_honorific, '')), ''),
      btrim(p_full_name),
      nullif(btrim(coalesce(p_organization, '')), ''),
      nullif(btrim(coalesce(p_job_title, '')), ''),
      nullif(btrim(coalesce(p_phone, '')), ''),
      v_phone_norm,
      nullif(btrim(coalesce(p_email, '')), ''),
      p_guest_category,
      nullif(btrim(coalesce(p_seat_or_group, '')), ''),
      coalesce(p_max_companions, 0),
      nullif(btrim(coalesce(p_admin_notes, '')), ''),
      (select auth.uid()),
      (select auth.uid())
    )
    returning id into v_inv_id;
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'code', 'duplicate_active_phone');
  end;

  select t.raw_invite_token, t.token_version
    into v_invite_token, v_token_version
  from miras_private.issue_invite_token_internal(
    v_inv_id,
    v_evt.end_at + interval '1 day',
    'initial_issue'
  ) t;

  perform miras_private.log_audit(
    p_event_id,
    'invitation',
    v_inv_id::text,
    'invitation_created',
    jsonb_build_object('reference_code', v_ref, 'guest_category', p_guest_category, 'token_version', v_token_version)
  );

  return jsonb_build_object(
    'ok', true,
    'invitation_id', v_inv_id,
    'reference_code', v_ref,
    'token_version', v_token_version,
    'invite_token', v_invite_token
  );
end;
$$;

create or replace function public.admin_update_invitation(
  p_invitation_id bigint,
  p_full_name text default null,
  p_guest_category text default null,
  p_phone text default null,
  p_email text default null,
  p_organization text default null,
  p_job_title text default null,
  p_honorific text default null,
  p_seat_or_group text default null,
  p_max_companions integer default null,
  p_admin_notes text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_inv miras_private.invitations%rowtype;
  v_phone_norm text;
begin
  select i.event_id into v_evt_id
  from miras_private.invitations i
  where i.id = p_invitation_id;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  perform miras_private.require_event_access(
    v_evt_id,
    array['super_admin', 'event_manager', 'invitation_operator']
  );

  perform 1 from miras_private.events e where e.id = v_evt_id for share;

  select * into v_inv
  from miras_private.invitations i
  where i.id = p_invitation_id
  for update;

  if nullif(btrim(coalesce(p_full_name, '')), '') is not null
     and char_length(btrim(p_full_name)) not between 2 and 60 then
    return jsonb_build_object('ok', false, 'code', 'invalid_name');
  end if;

  if p_guest_category is not null and p_guest_category not in ('regular', 'vip', 'team', 'speaker') then
    return jsonb_build_object('ok', false, 'code', 'invalid_category');
  end if;

  if p_phone is not null then
    if btrim(p_phone) = '' then
      v_phone_norm := null;
    else
      v_phone_norm := miras_private.normalize_phone(p_phone);
      if v_phone_norm is null then
        return jsonb_build_object('ok', false, 'code', 'invalid_phone');
      end if;
    end if;
  else
    v_phone_norm := v_inv.phone_e164;
  end if;

  begin
    update miras_private.invitations
       set full_name = coalesce(nullif(btrim(p_full_name), ''), full_name),
           guest_category = coalesce(p_guest_category, guest_category),
           phone_raw = case when p_phone is not null then nullif(btrim(p_phone), '') else phone_raw end,
           phone_e164 = v_phone_norm,
           email = case when p_email is not null then nullif(btrim(p_email), '') else email end,
           organization = case when p_organization is not null then nullif(btrim(p_organization), '') else organization end,
           job_title = case when p_job_title is not null then nullif(btrim(p_job_title), '') else job_title end,
           honorific = case when p_honorific is not null then nullif(btrim(p_honorific), '') else honorific end,
           seat_or_group = case when p_seat_or_group is not null then nullif(btrim(p_seat_or_group), '') else seat_or_group end,
           max_companions = coalesce(p_max_companions, max_companions),
           companions_count = least(companions_count, coalesce(p_max_companions, max_companions)),
           admin_notes = case when p_admin_notes is not null then nullif(btrim(p_admin_notes), '') else admin_notes end,
           updated_by = (select auth.uid())
     where id = v_inv.id;
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'code', 'duplicate_active_phone');
  end;

  perform miras_private.log_audit(
    v_inv.event_id,
    'invitation',
    v_inv.id::text,
    'invitation_updated',
    jsonb_build_object('reference_code', v_inv.reference_code)
  );

  return jsonb_build_object('ok', true, 'reference_code', v_inv.reference_code);
end;
$$;

create or replace function public.admin_list_invitations(
  p_event_id bigint,
  p_guest_category text default null,
  p_rsvp_status text default null,
  p_whatsapp_status text default null,
  p_invitation_status text default null,
  p_search text default null,
  p_limit integer default 50,
  p_offset integer default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 200);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_q text := nullif(btrim(coalesce(p_search, '')), '');
  v_total bigint;
  v_rows jsonb;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager', 'invitation_operator']
  );

  select count(*)
    into v_total
  from miras_private.invitations i
  where i.event_id = p_event_id
    and (p_guest_category is null or i.guest_category = p_guest_category)
    and (p_rsvp_status is null or i.rsvp_status = p_rsvp_status)
    and (p_whatsapp_status is null or i.whatsapp_send_status = p_whatsapp_status)
    and (p_invitation_status is null or i.invitation_status = p_invitation_status)
    and (
      v_q is null
      or i.full_name ilike '%' || v_q || '%'
      or i.reference_code ilike '%' || v_q || '%'
      or coalesce(i.organization, '') ilike '%' || v_q || '%'
      or coalesce(i.phone_e164, '') ilike '%' || v_q || '%'
    );

  select coalesce(jsonb_agg(row_data order by created_at desc), '[]'::jsonb)
    into v_rows
  from (
    select
      i.created_at,
      jsonb_build_object(
        'id', i.id,
        'reference_code', i.reference_code,
        'honorific', i.honorific,
        'full_name', i.full_name,
        'organization', i.organization,
        'job_title', i.job_title,
        'phone_e164', i.phone_e164,
        'email', i.email,
        'guest_category', i.guest_category,
        'seat_or_group', i.seat_or_group,
        'max_companions', i.max_companions,
        'companions_count', i.companions_count,
        'invitation_status', i.invitation_status,
        'rsvp_status', i.rsvp_status,
        'rsvp_at', i.rsvp_at,
        'rsvp_note', i.rsvp_note,
        'whatsapp_send_status', i.whatsapp_send_status,
        'whatsapp_sent_at', i.whatsapp_sent_at,
        'whatsapp_send_count', i.whatsapp_send_count,
        'email_send_status', i.email_send_status,
        'email_sent_at', i.email_sent_at,
        'email_send_count', i.email_send_count,
        'message_text', i.message_text,
        'created_at', i.created_at,
        'checked_in_at', i.checked_in_at,
        'cancelled_at', i.cancelled_at,
        'cancel_reason', i.cancel_reason,
        'admin_notes', i.admin_notes,
        'has_active_invite_token', exists (
          select 1 from miras_private.invitation_tokens t
          where t.invitation_id = i.id and t.token_purpose = 'invite' and t.revoked_at is null
            and (t.expires_at is null or t.expires_at > now())
        ),
        'can_reveal_invite_link', (
          i.invitation_status = 'active' and exists (
            select 1 from miras_private.invitation_tokens t
            where t.invitation_id = i.id and t.token_purpose = 'invite' and t.revoked_at is null
              and t.vault_secret_id is not null
              and (t.expires_at is null or t.expires_at > now())
          )
        ),
        'has_active_qr_token', exists (
          select 1 from miras_private.invitation_tokens t
          where t.invitation_id = i.id and t.token_purpose = 'qr' and t.revoked_at is null
            and (t.expires_at is null or t.expires_at > now())
        )
      ) as row_data
    from miras_private.invitations i
    where i.event_id = p_event_id
      and (p_guest_category is null or i.guest_category = p_guest_category)
      and (p_rsvp_status is null or i.rsvp_status = p_rsvp_status)
      and (p_whatsapp_status is null or i.whatsapp_send_status = p_whatsapp_status)
      and (p_invitation_status is null or i.invitation_status = p_invitation_status)
      and (
        v_q is null
        or i.full_name ilike '%' || v_q || '%'
        or i.reference_code ilike '%' || v_q || '%'
        or coalesce(i.organization, '') ilike '%' || v_q || '%'
        or coalesce(i.phone_e164, '') ilike '%' || v_q || '%'
      )
    order by i.created_at desc
    limit v_limit
    offset v_offset
  ) sub;

  return jsonb_build_object(
    'total', v_total,
    'limit', v_limit,
    'offset', v_offset,
    'rows', v_rows
  );
end;
$$;

-- Save the edited message for one guest (NULL or empty restores the shared text).
create or replace function public.admin_save_invitation_message(
  p_invitation_id bigint,
  p_message text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_ref text;
begin
  if char_length(coalesce(p_message, '')) > 3000 then
    return jsonb_build_object('ok', false, 'code', 'message_too_long');
  end if;

  -- The personal link must stay a placeholder, never a stored raw token.
  if p_message ~ 'inv_[A-Za-z0-9_-]{20,}' then
    return jsonb_build_object('ok', false, 'code', 'message_contains_link');
  end if;

  select i.event_id into v_evt_id
  from miras_private.invitations i
  where i.id = p_invitation_id;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  perform miras_private.require_event_access(
    v_evt_id,
    array['super_admin', 'event_manager', 'invitation_operator']
  );

  perform 1 from miras_private.events e where e.id = v_evt_id for share;

  update miras_private.invitations
     set message_text = nullif(btrim(coalesce(p_message, '')), ''),
         updated_by = (select auth.uid())
   where id = p_invitation_id
     and invitation_status = 'active'
  returning reference_code into v_ref;

  if v_ref is null then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;

  perform miras_private.log_audit(
    v_evt_id, 'invitation', p_invitation_id::text,
    'invitation_message_saved',
    jsonb_build_object('reference_code', v_ref)
  );

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.admin_save_invitation_message(bigint, text) from public, anon, service_role;
grant execute on function public.admin_save_invitation_message(bigint, text) to authenticated;

-- Manual email status, mirroring admin_mark_whatsapp_status.
create or replace function public.admin_mark_email_status(
  p_invitation_id bigint,
  p_status text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_ref text;
  v_now timestamptz := now();
begin
  if p_status is null or p_status not in ('not_sent', 'sent', 'failed') then
    return jsonb_build_object('ok', false, 'code', 'invalid_status');
  end if;

  select i.event_id into v_evt_id
  from miras_private.invitations i
  where i.id = p_invitation_id;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  perform miras_private.require_event_access(
    v_evt_id,
    array['super_admin', 'event_manager', 'invitation_operator']
  );

  perform 1 from miras_private.events e where e.id = v_evt_id for share;

  update miras_private.invitations
     set email_send_status = p_status,
         email_sent_at = case when p_status = 'sent' then v_now else email_sent_at end,
         email_send_count = email_send_count + case when p_status = 'sent' then 1 else 0 end,
         updated_by = (select auth.uid())
   where id = p_invitation_id
     and invitation_status = 'active'
  returning reference_code into v_ref;

  if v_ref is null then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;

  perform miras_private.log_audit(
    v_evt_id, 'invitation', p_invitation_id::text,
    'email_status_' || p_status,
    jsonb_build_object('reference_code', v_ref)
  );

  return jsonb_build_object('ok', true, 'email_send_status', p_status);
end;
$$;

revoke all on function public.admin_mark_email_status(bigint, text) from public, anon, service_role;
grant execute on function public.admin_mark_email_status(bigint, text) to authenticated;

-- ----------------------------------------------------------------------------
-- 6. Event 9 as approved on 30 December 2026
-- ----------------------------------------------------------------------------
update miras_private.events
   set start_at = '2027-01-16 09:00:00+03',
       end_at = '2027-01-16 17:00:00+03',
       venue_name = 'مركز الأمل المنشود',
       venue_address = 'مكة المكرمة',
       venue_map_url = 'https://share.google/mC40BEHheWVPmMaGQ',
       rsvp_deadline_at = null,
       checkin_opens_at = '2027-01-16 08:00:00+03',
       checkin_closes_at = '2027-01-16 17:00:00+03',
       invite_links_expire_at = '2027-04-30 23:59:59+03',
       status = 'published'
 where season_event_id = 9;

-- Bring any already issued link in line (none exist on a fresh project).
select miras_private.sync_event_token_expiries_internal(e.id, e.end_at, e.checkin_closes_at)
from miras_private.events e
where e.season_event_id = 9;
