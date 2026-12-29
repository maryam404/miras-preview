-- ============================================================================
-- Migration 04: Scoped Public RPC Facade & Explicit Function Grants (v3)
-- Project: مراس أثر الموسم — نظام الدعوات الإلكترونية ولوحة الإدارة والتحقق من الحضور
-- Branch: feature/miras-invitations (isolated worktree)
-- Version: v3 DRAFT — DO NOT APPLY WITHOUT EXPLICIT APPROVAL
-- ============================================================================
-- Key v3 changes (all v2 fixes preserved):
--   - `admin_update_event_details` delegates token expiry synchronization to
--     `miras_private.sync_event_token_expiries_internal` and explicitly reports
--     `invite_links_preserved: true` (token hashes/versions never rotate).
--   - `admin_cancel_invitation` blocks cancellation after check-in (RPC + DB
--     trigger) and sweeps/deletes ALL Vault secrets of the invitation.
--   - `admin_reissue_invitation_link` rotation deletes every superseded Vault
--     secret via `purge_invitation_vault_secrets_internal`.
--   - `submit_public_rsvp` cannot decline after check-in.
-- ============================================================================
-- Canonical Lock Order (deadlock-free across ALL mutating RPCs):
--   1) miras_private.events            (FOR SHARE on read / FOR UPDATE on edit)
--   2) miras_private.invitations       (FOR UPDATE)
--   3) miras_private.invitation_tokens (FOR UPDATE — ALWAYS re-read & re-validate!)
--   4) miras_private.checkins          (INSERT guarded by UNIQUE(invitation_id))
--
-- Key v2 fixes:
--   - Re-reads & re-validates token state/expiry AFTER locking `invitations`.
--   - `get_public_invitation` blocks revoked/cancelled links from seeing QR/data.
--   - `admin_reveal_invitation_link` locks in order, re-validates active Vault ref,
--     and cross-checks SHA-256 hash integrity before returning.
--   - Removed `manual_checkin_by_reference` (QR ONLY for check-in staff).
--   - `preview_qr_ticket` clearly marks `preview_only: true`,
--     `eligible_for_checkin`, `requires_atomic_checkin: true`.
--   - `admin_reissue_invitation_link` ALWAYS revokes BOTH old `invite` and `qr`
--     (and rotates QR if guest is confirmed).
--   - `admin_update_event_details` supports editing start/end dates & times and
--     syncs `expires_at` on active tokens WITHOUT mass reissuing links.
--   - `admin_upsert_admin_user` uses transaction-level advisory lock for atomic
--     last-`super_admin` protection under concurrent updates.
--   - Added: `admin_create_event`, `admin_list_agenda_items`,
--     `admin_list_checkins`, `admin_list_admin_users`, explicit rate formulas.
--   - All timestamps use `now()` directly (pure TIMESTAMPTZ).
-- ============================================================================

-- ============================================================================
-- A. GUEST-FACING RPCs (callable by `anon` and `authenticated`)
-- ============================================================================

-- 1. Fetch a single guest's own invitation view by `invite` token (re-validated under lock)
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
      'rsvp_deadline_at', v_evt.rsvp_deadline_at
    ),
    'agenda', v_agenda
  );
end;
$$;

revoke all on function public.get_public_invitation(text) from public, service_role;
grant execute on function public.get_public_invitation(text) to anon, authenticated;

-- 2. Submit RSVP (confirmed / declined) — canonical lock order + post-lock token re-validation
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

revoke all on function public.submit_public_rsvp(text, text, text, integer) from public, service_role;
grant execute on function public.submit_public_rsvp(text, text, text, integer) to anon, authenticated;

-- ============================================================================
-- B. CHECK-IN STAFF RPCs (QR ONLY — NO `reference_code` check-in allowed)
-- ============================================================================

-- 3. Read-only QR ticket preview (NEVER grants entry; caller must run atomic check-in)
create or replace function public.preview_qr_ticket(
  p_qr_token text,
  p_event_id bigint
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_hash bytea;
  v_tok_id bigint;
  v_inv_id bigint;
  v_evt miras_private.events%rowtype;
  v_inv miras_private.invitations%rowtype;
  v_tok miras_private.invitation_tokens%rowtype;
  v_chk miras_private.checkins%rowtype;
  v_now timestamptz := now();
  v_eligible boolean := false;
  v_code text;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager', 'checkin_staff']
  );

  if p_qr_token is null or char_length(btrim(p_qr_token)) < 20 then
    return jsonb_build_object(
      'ok', false, 'preview_only', true, 'eligible_for_checkin', false,
      'checked_in', false, 'requires_atomic_checkin', true, 'code', 'invalid_token'
    );
  end if;

  v_hash := miras_private.hash_token(p_qr_token);

  select t.id, t.invitation_id
    into v_tok_id, v_inv_id
  from miras_private.invitation_tokens t
  where t.token_hash = v_hash
    and t.token_purpose = 'qr'
  limit 1;

  if not found then
    return jsonb_build_object(
      'ok', false, 'preview_only', true, 'eligible_for_checkin', false,
      'checked_in', false, 'requires_atomic_checkin', true, 'code', 'invalid_token'
    );
  end if;

  select * into v_evt from miras_private.events e where e.id = p_event_id;
  if not found or v_evt.status <> 'published' then
    return jsonb_build_object(
      'ok', false, 'preview_only', true, 'eligible_for_checkin', false,
      'checked_in', false, 'requires_atomic_checkin', true, 'code', 'event_unavailable'
    );
  end if;

  select * into v_inv from miras_private.invitations i where i.id = v_inv_id;
  if not found or v_inv.event_id <> p_event_id then
    return jsonb_build_object(
      'ok', false, 'preview_only', true, 'eligible_for_checkin', false,
      'checked_in', false, 'requires_atomic_checkin', true, 'code', 'wrong_event'
    );
  end if;

  select * into v_tok
  from miras_private.invitation_tokens t
  where t.id = v_tok_id
    and t.invitation_id = v_inv.id
    and t.token_hash = v_hash
    and t.token_purpose = 'qr';

  select * into v_chk from miras_private.checkins c where c.invitation_id = v_inv.id;

  if v_tok.revoked_at is not null then
    v_code := 'token_revoked';
  elsif v_tok.expires_at is not null and v_tok.expires_at <= v_now then
    v_code := 'token_expired';
  elsif v_evt.checkin_opens_at is not null and v_now < v_evt.checkin_opens_at then
    v_code := 'checkin_not_open_yet';
  elsif v_evt.checkin_closes_at is not null and v_now > v_evt.checkin_closes_at then
    v_code := 'checkin_closed';
  elsif v_inv.invitation_status <> 'active' then
    v_code := 'invitation_cancelled';
  elsif v_inv.rsvp_status <> 'confirmed' then
    v_code := 'not_confirmed';
  elsif v_chk.id is not null then
    v_code := 'already_checked_in';
  else
    v_eligible := true;
    v_code := 'preview_eligible';
  end if;

  return jsonb_build_object(
    'ok', false, -- Never signals admission granted; check-in requires verify_and_checkin_qr()
    'preview_only', true,
    'eligible_for_checkin', v_eligible,
    'requires_atomic_checkin', true,
    'checked_in', (v_chk.id is not null),
    'code', v_code,
    'checked_in_at', v_chk.checked_in_at,
    'gate_label', v_chk.gate_label,
    'guest', jsonb_build_object(
      'reference_code', v_inv.reference_code,
      'honorific', v_inv.honorific,
      'full_name', v_inv.full_name,
      'organization', v_inv.organization,
      'guest_category', v_inv.guest_category,
      'seat_or_group', v_inv.seat_or_group,
      'companions_count', v_inv.companions_count
    )
  );
end;
$$;

revoke all on function public.preview_qr_ticket(text, bigint) from public, anon, service_role;
grant execute on function public.preview_qr_ticket(text, bigint) to authenticated;

-- 4. Atomic verify & check-in by QR token (canonical lock order + post-lock re-validation)
create or replace function public.verify_and_checkin_qr(
  p_qr_token text,
  p_event_id bigint,
  p_gate_label text default null,
  p_device_label text default null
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
  v_evt miras_private.events%rowtype;
  v_inv miras_private.invitations%rowtype;
  v_tok miras_private.invitation_tokens%rowtype;
  v_existing miras_private.checkins%rowtype;
  v_now timestamptz := now();
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager', 'checkin_staff']
  );

  if p_qr_token is null or char_length(btrim(p_qr_token)) < 20 then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  v_hash := miras_private.hash_token(p_qr_token);

  -- Step 0: lock-free lookup (QR purpose ONLY)
  select t.id, t.invitation_id
    into v_tok_id, v_inv_id
  from miras_private.invitation_tokens t
  where t.token_hash = v_hash
    and t.token_purpose = 'qr'
  limit 1;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'invalid_token');
  end if;

  -- Step 1: lock event FOR SHARE & verify published + window
  select * into v_evt
  from miras_private.events e
  where e.id = p_event_id
  for share;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'event_not_found');
  end if;

  if v_evt.status <> 'published' then
    return jsonb_build_object('ok', false, 'code', 'event_unavailable');
  end if;

  if v_evt.checkin_opens_at is not null and v_now < v_evt.checkin_opens_at then
    return jsonb_build_object('ok', false, 'code', 'checkin_not_open_yet');
  end if;

  if v_evt.checkin_closes_at is not null and v_now > v_evt.checkin_closes_at then
    return jsonb_build_object('ok', false, 'code', 'checkin_closed');
  end if;

  -- Step 2: lock invitation FOR UPDATE
  select * into v_inv
  from miras_private.invitations i
  where i.id = v_inv_id
  for update;

  if not found or v_inv.event_id <> p_event_id then
    return jsonb_build_object('ok', false, 'code', 'wrong_event');
  end if;

  -- Step 3: re-read & lock QR token FOR UPDATE AFTER locking invitation
  select * into v_tok
  from miras_private.invitation_tokens t
  where t.id = v_tok_id
    and t.invitation_id = v_inv.id
    and t.token_hash = v_hash
    and t.token_purpose = 'qr'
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

  if v_inv.rsvp_status <> 'confirmed' then
    return jsonb_build_object('ok', false, 'code', 'not_confirmed');
  end if;

  -- Step 4: check existing check-in under lock
  select * into v_existing
  from miras_private.checkins c
  where c.invitation_id = v_inv.id;

  if found then
    perform miras_private.log_audit(
      p_event_id,
      'checkin',
      v_inv.id::text,
      'checkin_qr_duplicate_blocked',
      jsonb_build_object(
        'reference_code', v_inv.reference_code,
        'gate_label', nullif(left(btrim(coalesce(p_gate_label, '')), 80), '')
      )
    );

    return jsonb_build_object(
      'ok', false,
      'code', 'already_checked_in',
      'checked_in_at', v_existing.checked_in_at,
      'gate_label', v_existing.gate_label,
      'guest', jsonb_build_object(
        'reference_code', v_inv.reference_code,
        'honorific', v_inv.honorific,
        'full_name', v_inv.full_name,
        'organization', v_inv.organization,
        'guest_category', v_inv.guest_category,
        'seat_or_group', v_inv.seat_or_group,
        'companions_count', v_inv.companions_count
      )
    );
  end if;

  begin
    insert into miras_private.checkins (
      invitation_id,
      event_id,
      token_id,
      checkin_method,
      gate_label,
      device_label,
      checked_in_by,
      checked_in_at
    ) values (
      v_inv.id,
      p_event_id,
      v_tok.id,
      'qr',
      nullif(left(btrim(coalesce(p_gate_label, '')), 80), ''),
      nullif(left(btrim(coalesce(p_device_label, '')), 120), ''),
      (select auth.uid()),
      v_now
    );
  exception when unique_violation then
    select * into v_existing
    from miras_private.checkins c
    where c.invitation_id = v_inv.id;

    return jsonb_build_object(
      'ok', false,
      'code', 'already_checked_in',
      'checked_in_at', v_existing.checked_in_at,
      'gate_label', v_existing.gate_label,
      'guest', jsonb_build_object(
        'reference_code', v_inv.reference_code,
        'honorific', v_inv.honorific,
        'full_name', v_inv.full_name,
        'organization', v_inv.organization,
        'guest_category', v_inv.guest_category,
        'seat_or_group', v_inv.seat_or_group,
        'companions_count', v_inv.companions_count
      )
    );
  end;

  update miras_private.invitations
     set checked_in_at = v_now
   where id = v_inv.id;

  update miras_private.invitation_tokens
     set last_used_at = v_now,
         use_count = use_count + 1
   where id = v_tok.id;

  perform miras_private.log_audit(
    p_event_id,
    'checkin',
    v_inv.id::text,
    'checkin_qr_verified',
    jsonb_build_object(
      'reference_code', v_inv.reference_code,
      'gate_label', nullif(left(btrim(coalesce(p_gate_label, '')), 80), '')
    )
  );

  return jsonb_build_object(
    'ok', true,
    'code', 'checked_in',
    'checked_in_at', v_now,
    'guest', jsonb_build_object(
      'reference_code', v_inv.reference_code,
      'honorific', v_inv.honorific,
      'full_name', v_inv.full_name,
      'organization', v_inv.organization,
      'guest_category', v_inv.guest_category,
      'seat_or_group', v_inv.seat_or_group,
      'companions_count', v_inv.companions_count
    )
  );
end;
$$;

revoke all on function public.verify_and_checkin_qr(text, bigint, text, text) from public, anon, service_role;
grant execute on function public.verify_and_checkin_qr(text, bigint, text, text) to authenticated;

-- ============================================================================
-- C. ADMIN DASHBOARD RPCs (`authenticated` only; strict role + event checks)
-- ============================================================================

-- 5. Current admin profile
create or replace function public.admin_get_my_profile()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_admin miras_private.admin_users%rowtype;
  v_event_ids jsonb;
begin
  if (select auth.uid()) is null
     or coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false) = true then
    raise exception 'Authentication required' using errcode = '42501';
  end if;

  select * into v_admin
  from miras_private.admin_users a
  where a.user_id = (select auth.uid())
    and a.is_active = true;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_admin');
  end if;

  if v_admin.role = 'super_admin' or v_admin.all_events_access then
    select coalesce(jsonb_agg(e.id order by e.start_at desc), '[]'::jsonb)
      into v_event_ids
    from miras_private.events e;
  else
    select coalesce(jsonb_agg(s.event_id order by s.event_id), '[]'::jsonb)
      into v_event_ids
    from miras_private.admin_event_scopes s
    where s.user_id = v_admin.user_id;
  end if;

  return jsonb_build_object(
    'ok', true,
    'admin', jsonb_build_object(
      'user_id', v_admin.user_id,
      'full_name', v_admin.full_name,
      'email', v_admin.email,
      'role', v_admin.role,
      'all_events_access', v_admin.all_events_access,
      'event_ids', v_event_ids
    )
  );
end;
$$;

revoke all on function public.admin_get_my_profile() from public, anon, service_role;
grant execute on function public.admin_get_my_profile() to authenticated;

-- 6. List events accessible to current admin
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

revoke all on function public.admin_list_events() from public, anon, service_role;
grant execute on function public.admin_list_events() to authenticated;

-- 7. Create future event (`super_admin` or global `event_manager`)
create or replace function public.admin_create_event(
  p_slug text,
  p_title text,
  p_start_at timestamptz,
  p_end_at timestamptz,
  p_event_type text default 'لقاء',
  p_execution_mode text default 'حضوري',
  p_season_event_id integer default null,
  p_subtitle text default null,
  p_description text default null,
  p_hijri_date_label text default null,
  p_gregorian_date_label text default null,
  p_timezone text default 'Asia/Riyadh',
  p_venue_name text default null,
  p_venue_address text default null,
  p_venue_map_url text default null,
  p_dress_code text default null,
  p_rsvp_deadline_at timestamptz default null,
  p_checkin_opens_at timestamptz default null,
  p_checkin_closes_at timestamptz default null,
  p_capacity integer default null,
  p_status text default 'draft'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_can_create boolean := false;
  v_event_id bigint;
begin
  if (select auth.uid()) is null
     or coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false) = true then
    raise exception 'Authentication required' using errcode = '42501';
  end if;

  select exists (
    select 1 from miras_private.admin_users a
    where a.user_id = (select auth.uid())
      and a.is_active = true
      and (a.role = 'super_admin' or (a.role = 'event_manager' and a.all_events_access = true))
  ) into v_can_create;

  if not v_can_create then
    raise exception 'Insufficient permissions to create events' using errcode = '42501';
  end if;

  if p_end_at <= p_start_at then
    return jsonb_build_object('ok', false, 'code', 'invalid_time_range');
  end if;

  if p_status not in ('draft', 'published', 'archived') then
    return jsonb_build_object('ok', false, 'code', 'invalid_status');
  end if;

  begin
    insert into miras_private.events (
      season_event_id, slug, title, subtitle, event_type, execution_mode,
      description, hijri_date_label, gregorian_date_label, timezone,
      start_at, end_at, venue_name, venue_address, venue_map_url,
      dress_code, rsvp_deadline_at, checkin_opens_at, checkin_closes_at,
      capacity, status, created_by, updated_by
    ) values (
      p_season_event_id,
      lower(btrim(p_slug)),
      btrim(p_title),
      nullif(btrim(coalesce(p_subtitle, '')), ''),
      coalesce(nullif(btrim(p_event_type), ''), 'لقاء'),
      coalesce(p_execution_mode, 'حضوري'),
      nullif(btrim(coalesce(p_description, '')), ''),
      nullif(btrim(coalesce(p_hijri_date_label, '')), ''),
      nullif(btrim(coalesce(p_gregorian_date_label, '')), ''),
      coalesce(nullif(btrim(p_timezone), ''), 'Asia/Riyadh'),
      p_start_at,
      p_end_at,
      nullif(btrim(coalesce(p_venue_name, '')), ''),
      nullif(btrim(coalesce(p_venue_address, '')), ''),
      nullif(btrim(coalesce(p_venue_map_url, '')), ''),
      nullif(btrim(coalesce(p_dress_code, '')), ''),
      p_rsvp_deadline_at,
      p_checkin_opens_at,
      p_checkin_closes_at,
      p_capacity,
      p_status,
      (select auth.uid()),
      (select auth.uid())
    )
    returning id into v_event_id;
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'code', 'duplicate_slug_or_season_event_id');
  end;

  perform miras_private.log_audit(
    v_event_id,
    'event',
    v_event_id::text,
    'event_created',
    jsonb_build_object('slug', lower(btrim(p_slug)), 'status', p_status)
  );

  return jsonb_build_object('ok', true, 'event_id', v_event_id);
end;
$$;

revoke all on function public.admin_create_event(text, text, timestamptz, timestamptz, text, text, integer, text, text, text, text, text, text, text, text, text, timestamptz, timestamptz, timestamptz, integer, text)
  from public, anon, service_role;
grant execute on function public.admin_create_event(text, text, timestamptz, timestamptz, text, text, integer, text, text, text, text, text, text, text, text, text, timestamptz, timestamptz, timestamptz, integer, text)
  to authenticated;

-- 8. Update event details INCLUDING start/end date & time.
--    When start/end shifts, shifts `rsvp_deadline_at`, `checkin_opens_at`, and
--    `checkin_closes_at` by the matching delta (unless explicitly overridden),
--    and syncs `expires_at` on active tokens WITHOUT changing guest links!
create or replace function public.admin_update_event_details(
  p_event_id bigint,
  p_title text default null,
  p_subtitle text default null,
  p_event_type text default null,
  p_execution_mode text default null,
  p_description text default null,
  p_hijri_date_label text default null,
  p_gregorian_date_label text default null,
  p_timezone text default null,
  p_start_at timestamptz default null,
  p_end_at timestamptz default null,
  p_venue_name text default null,
  p_venue_address text default null,
  p_venue_map_url text default null,
  p_dress_code text default null,
  p_invitation_image_path text default null,
  p_invitation_cover_path text default null,
  p_whatsapp_template text default null,
  p_rsvp_deadline_at timestamptz default null,
  p_checkin_opens_at timestamptz default null,
  p_checkin_closes_at timestamptz default null,
  p_capacity integer default null,
  p_status text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt miras_private.events%rowtype;
  v_new_start timestamptz;
  v_new_end timestamptz;
  v_start_delta interval;
  v_end_delta interval;
  v_new_rsvp_deadline timestamptz;
  v_new_ci_open timestamptz;
  v_new_ci_close timestamptz;
  v_schedule_changed boolean := false;
  v_token_sync jsonb := '{}'::jsonb;
  v_synced_invite_count integer := 0;
  v_synced_qr_count integer := 0;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager']
  );

  -- Lock event FOR UPDATE (canonical lock level 1)
  select * into v_evt
  from miras_private.events e
  where e.id = p_event_id
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'event_not_found');
  end if;

  v_new_start := coalesce(p_start_at, v_evt.start_at);
  v_new_end := coalesce(p_end_at, v_evt.end_at);

  if v_new_end <= v_new_start then
    return jsonb_build_object('ok', false, 'code', 'invalid_time_range');
  end if;

  -- Compute relative deltas so moving an event automatically moves its windows
  -- unless caller explicitly passes a new window timestamp.
  v_start_delta := v_new_start - v_evt.start_at;
  v_end_delta := v_new_end - v_evt.end_at;

  if p_rsvp_deadline_at is not null then
    v_new_rsvp_deadline := p_rsvp_deadline_at;
  elsif v_evt.rsvp_deadline_at is not null and v_new_start is distinct from v_evt.start_at then
    v_new_rsvp_deadline := v_evt.rsvp_deadline_at + v_start_delta;
  else
    v_new_rsvp_deadline := v_evt.rsvp_deadline_at;
  end if;

  if p_checkin_opens_at is not null then
    v_new_ci_open := p_checkin_opens_at;
  elsif v_evt.checkin_opens_at is not null and v_new_start is distinct from v_evt.start_at then
    v_new_ci_open := v_evt.checkin_opens_at + v_start_delta;
  else
    v_new_ci_open := v_evt.checkin_opens_at;
  end if;

  if p_checkin_closes_at is not null then
    v_new_ci_close := p_checkin_closes_at;
  elsif v_evt.checkin_closes_at is not null and v_new_end is distinct from v_evt.end_at then
    v_new_ci_close := v_evt.checkin_closes_at + v_end_delta;
  else
    v_new_ci_close := v_evt.checkin_closes_at;
  end if;

  if v_new_ci_open is not null and v_new_ci_close is not null and v_new_ci_close <= v_new_ci_open then
    return jsonb_build_object('ok', false, 'code', 'invalid_checkin_window');
  end if;

  if v_new_rsvp_deadline is not null and v_new_rsvp_deadline > v_new_end then
    return jsonb_build_object('ok', false, 'code', 'invalid_rsvp_deadline');
  end if;

  v_schedule_changed := (
    v_new_start is distinct from v_evt.start_at
    or v_new_end is distinct from v_evt.end_at
    or v_new_rsvp_deadline is distinct from v_evt.rsvp_deadline_at
    or v_new_ci_open is distinct from v_evt.checkin_opens_at
    or v_new_ci_close is distinct from v_evt.checkin_closes_at
  );

  update miras_private.events
     set title = coalesce(nullif(btrim(p_title), ''), title),
         subtitle = case when p_subtitle is not null then nullif(btrim(p_subtitle), '') else subtitle end,
         event_type = coalesce(nullif(btrim(p_event_type), ''), event_type),
         execution_mode = coalesce(p_execution_mode, execution_mode),
         description = case when p_description is not null then nullif(btrim(p_description), '') else description end,
         hijri_date_label = case when p_hijri_date_label is not null then nullif(btrim(p_hijri_date_label), '') else hijri_date_label end,
         gregorian_date_label = case when p_gregorian_date_label is not null then nullif(btrim(p_gregorian_date_label), '') else gregorian_date_label end,
         timezone = coalesce(nullif(btrim(p_timezone), ''), timezone),
         start_at = v_new_start,
         end_at = v_new_end,
         venue_name = case when p_venue_name is not null then nullif(btrim(p_venue_name), '') else venue_name end,
         venue_address = case when p_venue_address is not null then nullif(btrim(p_venue_address), '') else venue_address end,
         venue_map_url = case when p_venue_map_url is not null then nullif(btrim(p_venue_map_url), '') else venue_map_url end,
         dress_code = case when p_dress_code is not null then nullif(btrim(p_dress_code), '') else dress_code end,
         invitation_image_path = case when p_invitation_image_path is not null then nullif(btrim(p_invitation_image_path), '') else invitation_image_path end,
         invitation_cover_path = case when p_invitation_cover_path is not null then nullif(btrim(p_invitation_cover_path), '') else invitation_cover_path end,
         whatsapp_template = case when p_whatsapp_template is not null then nullif(btrim(p_whatsapp_template), '') else whatsapp_template end,
         rsvp_deadline_at = v_new_rsvp_deadline,
         checkin_opens_at = v_new_ci_open,
         checkin_closes_at = v_new_ci_close,
         capacity = coalesce(p_capacity, capacity),
         status = coalesce(p_status, status),
         updated_by = (select auth.uid())
   where id = p_event_id;

  -- Sync active non-revoked token expiries when schedule shifts (ZERO link changes!)
  -- v3: central helper updates expires_at ONLY; token_hash/token_version are never touched.
  if v_schedule_changed then
    v_token_sync := miras_private.sync_event_token_expiries_internal(
      p_event_id,
      v_new_end,
      v_new_ci_close
    );
    v_synced_invite_count := coalesce((v_token_sync ->> 'synced_invite_tokens')::integer, 0);
    v_synced_qr_count := coalesce((v_token_sync ->> 'synced_qr_tokens')::integer, 0);
  end if;

  perform miras_private.log_audit(
    p_event_id,
    'event',
    p_event_id::text,
    'event_updated',
    jsonb_build_object(
      'status', coalesce(p_status, v_evt.status),
      'schedule_changed', v_schedule_changed,
      'rsvp_deadline_at', v_new_rsvp_deadline,
      'checkin_opens_at', v_new_ci_open,
      'checkin_closes_at', v_new_ci_close,
      'synced_invite_tokens', v_synced_invite_count,
      'synced_qr_tokens', v_synced_qr_count
    )
  );

  return jsonb_build_object(
    'ok', true,
    'event_id', p_event_id,
    'schedule_changed', v_schedule_changed,
    'invite_links_preserved', true,
    'rsvp_deadline_at', v_new_rsvp_deadline,
    'checkin_opens_at', v_new_ci_open,
    'checkin_closes_at', v_new_ci_close,
    'invite_expires_at', v_token_sync -> 'invite_expires_at',
    'qr_expires_at', v_token_sync -> 'qr_expires_at',
    'synced_invite_tokens', v_synced_invite_count,
    'synced_qr_tokens', v_synced_qr_count
  );
end;
$$;

revoke all on function public.admin_update_event_details(bigint, text, text, text, text, text, text, text, text, timestamptz, timestamptz, text, text, text, text, text, text, text, timestamptz, timestamptz, timestamptz, integer, text)
  from public, anon, service_role;
grant execute on function public.admin_update_event_details(bigint, text, text, text, text, text, text, text, text, timestamptz, timestamptz, text, text, text, text, text, text, text, timestamptz, timestamptz, timestamptz, integer, text)
  to authenticated;

-- 9. Aggregated stats & detailed report (explicit rate definitions; ZERO PII/tokens)
create or replace function public.admin_get_event_stats(p_event_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager', 'invitation_operator', 'checkin_staff', 'viewer']
  );

  return miras_private.compute_event_stats(p_event_id);
end;
$$;

revoke all on function public.admin_get_event_stats(bigint) from public, anon, service_role;
grant execute on function public.admin_get_event_stats(bigint) to authenticated;

create or replace function public.admin_get_event_report(p_event_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_summary jsonb;
  v_by_category_rsvp jsonb;
  v_by_gate jsonb;
  v_hourly_checkins jsonb;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager', 'viewer']
  );

  v_summary := miras_private.compute_event_stats(p_event_id);

  select coalesce(jsonb_agg(row_data order by guest_category, rsvp_status), '[]'::jsonb)
    into v_by_category_rsvp
  from (
    select
      guest_category,
      rsvp_status,
      jsonb_build_object(
        'guest_category', guest_category,
        'rsvp_status', rsvp_status,
        'count', count(*),
        'checked_in_count', count(*) filter (where checked_in_at is not null),
        'whatsapp_sent_count', count(*) filter (where whatsapp_send_status = 'sent')
      ) as row_data
    from miras_private.invitations
    where event_id = p_event_id
      and invitation_status = 'active'
    group by guest_category, rsvp_status
  ) sub;

  select coalesce(jsonb_agg(jsonb_build_object('gate_label', gate_label, 'count', cnt)), '[]'::jsonb)
    into v_by_gate
  from (
    select coalesce(gate_label, 'غير محدد') as gate_label, count(*) as cnt
    from miras_private.checkins
    where event_id = p_event_id
    group by coalesce(gate_label, 'غير محدد')
  ) sub;

  select coalesce(jsonb_agg(jsonb_build_object('hour_riyadh', hr, 'count', cnt) order by hr), '[]'::jsonb)
    into v_hourly_checkins
  from (
    select to_char(checked_in_at at time zone 'Asia/Riyadh', 'YYYY-MM-DD HH24:00') as hr, count(*) as cnt
    from miras_private.checkins
    where event_id = p_event_id
    group by 1
  ) sub;

  return jsonb_build_object(
    'summary', v_summary,
    'rate_definitions', jsonb_build_object(
      'confirmation_rate_pct', 'نسبة المؤكدين من الدعوات النشطة (المستبعد: الملغاة): confirmed / active_invitations * 100',
      'decline_rate_pct', 'نسبة المعتذرين من الدعوات النشطة: declined / active_invitations * 100',
      'response_rate_pct', 'نسبة الاستجابة الكلية (مؤكد + معتذر) من الدعوات النشطة: (confirmed + declined) / active_invitations * 100',
      'cancellation_rate_pct', 'نسبة الدعوات الملغاة من إجمالي الدعوات المُصدَرة: cancelled / total_invitations * 100',
      'attendance_rate_of_confirmed_pct', 'نسبة الحضور الفعلي من المؤكدين فقط: checked_in / confirmed * 100'
    ),
    'by_category_rsvp', v_by_category_rsvp,
    'by_gate', v_by_gate,
    'hourly_checkins', v_hourly_checkins
  );
end;
$$;

revoke all on function public.admin_get_event_report(bigint) from public, anon, service_role;
grant execute on function public.admin_get_event_report(bigint) to authenticated;

-- 10. Full agenda list for admins (INCLUDING hidden `is_visible = false` items)
create or replace function public.admin_list_agenda_items(p_event_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager', 'invitation_operator', 'checkin_staff']
  );

  return coalesce(
    (
      select jsonb_agg(
        jsonb_build_object(
          'id', a.id,
          'event_id', a.event_id,
          'sort_order', a.sort_order,
          'start_time', to_char(a.start_time, 'HH24:MI'),
          'end_time', case when a.end_time is not null then to_char(a.end_time, 'HH24:MI') else null end,
          'title', a.title,
          'description', a.description,
          'speaker_name', a.speaker_name,
          'location_detail', a.location_detail,
          'is_visible', a.is_visible,
          'updated_at', a.updated_at
        )
        order by a.sort_order asc, a.start_time asc
      )
      from miras_private.event_agenda_items a
      where a.event_id = p_event_id
    ),
    '[]'::jsonb
  );
end;
$$;

revoke all on function public.admin_list_agenda_items(bigint) from public, anon, service_role;
grant execute on function public.admin_list_agenda_items(bigint) to authenticated;

-- 11. Upsert / delete agenda items
create or replace function public.admin_upsert_agenda_item(
  p_event_id bigint,
  p_item_id bigint default null,
  p_sort_order integer default 0,
  p_start_time time default null,
  p_end_time time default null,
  p_title text default null,
  p_description text default null,
  p_speaker_name text default null,
  p_location_detail text default null,
  p_is_visible boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager']
  );

  if p_item_id is null then
    if p_start_time is null or nullif(btrim(coalesce(p_title, '')), '') is null then
      return jsonb_build_object('ok', false, 'code', 'missing_required_fields');
    end if;

    insert into miras_private.event_agenda_items (
      event_id, sort_order, start_time, end_time, title,
      description, speaker_name, location_detail, is_visible,
      created_by, updated_by
    ) values (
      p_event_id, coalesce(p_sort_order, 0), p_start_time, p_end_time, btrim(p_title),
      nullif(btrim(coalesce(p_description, '')), ''),
      nullif(btrim(coalesce(p_speaker_name, '')), ''),
      nullif(btrim(coalesce(p_location_detail, '')), ''),
      coalesce(p_is_visible, true),
      (select auth.uid()),
      (select auth.uid())
    )
    returning id into v_id;
  else
    update miras_private.event_agenda_items
       set sort_order = coalesce(p_sort_order, sort_order),
           start_time = coalesce(p_start_time, start_time),
           end_time = p_end_time,
           title = coalesce(nullif(btrim(p_title), ''), title),
           description = nullif(btrim(coalesce(p_description, '')), ''),
           speaker_name = nullif(btrim(coalesce(p_speaker_name, '')), ''),
           location_detail = nullif(btrim(coalesce(p_location_detail, '')), ''),
           is_visible = coalesce(p_is_visible, is_visible),
           updated_by = (select auth.uid())
     where id = p_item_id
       and event_id = p_event_id
    returning id into v_id;

    if v_id is null then
      return jsonb_build_object('ok', false, 'code', 'not_found');
    end if;
  end if;

  perform miras_private.log_audit(
    p_event_id,
    'agenda',
    v_id::text,
    case when p_item_id is null then 'agenda_created' else 'agenda_updated' end,
    jsonb_build_object('sort_order', p_sort_order)
  );

  return jsonb_build_object('ok', true, 'item_id', v_id);
end;
$$;

revoke all on function public.admin_upsert_agenda_item(bigint, bigint, integer, time, time, text, text, text, text, boolean)
  from public, anon, service_role;
grant execute on function public.admin_upsert_agenda_item(bigint, bigint, integer, time, time, text, text, text, text, boolean)
  to authenticated;

create or replace function public.admin_delete_agenda_item(
  p_event_id bigint,
  p_item_id bigint
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_deleted_id bigint;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager']
  );

  delete from miras_private.event_agenda_items
   where id = p_item_id
     and event_id = p_event_id
  returning id into v_deleted_id;

  if v_deleted_id is null then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  perform miras_private.log_audit(p_event_id, 'agenda', v_deleted_id::text, 'agenda_deleted', '{}'::jsonb);

  return jsonb_build_object('ok', true, 'item_id', v_deleted_id);
end;
$$;

revoke all on function public.admin_delete_agenda_item(bigint, bigint) from public, anon, service_role;
grant execute on function public.admin_delete_agenda_item(bigint, bigint) to authenticated;

-- 12. Filterable & exportable actual check-ins log (`super_admin`, `event_manager` only)
--     ZERO tokens, ZERO hashes, ZERO vault refs.
create or replace function public.admin_list_checkins(
  p_event_id bigint,
  p_guest_category text default null,
  p_gate_label text default null,
  p_search text default null,
  p_from timestamptz default null,
  p_to timestamptz default null,
  p_limit integer default 100,
  p_offset integer default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_limit integer := least(greatest(coalesce(p_limit, 100), 1), 500);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_q text := nullif(btrim(coalesce(p_search, '')), '');
  v_gate text := nullif(btrim(coalesce(p_gate_label, '')), '');
  v_total bigint;
  v_rows jsonb;
begin
  perform miras_private.require_event_access(
    p_event_id,
    array['super_admin', 'event_manager']
  );

  select count(*)
    into v_total
  from miras_private.checkins c
  join miras_private.invitations i on i.id = c.invitation_id
  where c.event_id = p_event_id
    and (p_guest_category is null or i.guest_category = p_guest_category)
    and (v_gate is null or coalesce(c.gate_label, '') = v_gate)
    and (p_from is null or c.checked_in_at >= p_from)
    and (p_to is null or c.checked_in_at <= p_to)
    and (
      v_q is null
      or i.full_name ilike '%' || v_q || '%'
      or i.reference_code ilike '%' || v_q || '%'
      or coalesce(i.organization, '') ilike '%' || v_q || '%'
    );

  select coalesce(jsonb_agg(row_data order by checked_in_at desc), '[]'::jsonb)
    into v_rows
  from (
    select
      c.checked_in_at,
      jsonb_build_object(
        'checkin_id', c.id,
        'reference_code', i.reference_code,
        'honorific', i.honorific,
        'full_name', i.full_name,
        'organization', i.organization,
        'guest_category', i.guest_category,
        'seat_or_group', i.seat_or_group,
        'companions_count', i.companions_count,
        'checkin_method', c.checkin_method,
        'gate_label', c.gate_label,
        'device_label', c.device_label,
        'checked_in_at', c.checked_in_at,
        'checked_in_by_name', a.full_name
      ) as row_data
    from miras_private.checkins c
    join miras_private.invitations i on i.id = c.invitation_id
    left join miras_private.admin_users a on a.user_id = c.checked_in_by
    where c.event_id = p_event_id
      and (p_guest_category is null or i.guest_category = p_guest_category)
      and (v_gate is null or coalesce(c.gate_label, '') = v_gate)
      and (p_from is null or c.checked_in_at >= p_from)
      and (p_to is null or c.checked_in_at <= p_to)
      and (
        v_q is null
        or i.full_name ilike '%' || v_q || '%'
        or i.reference_code ilike '%' || v_q || '%'
        or coalesce(i.organization, '') ilike '%' || v_q || '%'
      )
    order by c.checked_in_at desc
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

revoke all on function public.admin_list_checkins(bigint, text, text, text, timestamptz, timestamptz, integer, integer)
  from public, anon, service_role;
grant execute on function public.admin_list_checkins(bigint, text, text, text, timestamptz, timestamptz, integer, integer)
  to authenticated;

-- 13. Paginated invitations list (ZERO raw tokens, ZERO hashes, ZERO vault refs;
--     EXCLUDES `viewer` and `checkin_staff`)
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
        'whatsapp_send_status', i.whatsapp_send_status,
        'whatsapp_sent_at', i.whatsapp_sent_at,
        'whatsapp_send_count', i.whatsapp_send_count,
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

revoke all on function public.admin_list_invitations(bigint, text, text, text, text, text, integer, integer)
  from public, anon, service_role;
grant execute on function public.admin_list_invitations(bigint, text, text, text, text, text, integer, integer)
  to authenticated;

-- 14. Create invitation (UI passes ONLY `p_event_id`, `p_full_name`, `p_guest_category`)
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
     or char_length(btrim(p_full_name)) > 140 then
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

revoke all on function public.admin_create_invitation(bigint, text, text, text, text, text, text, text, text, integer, text)
  from public, anon, service_role;
grant execute on function public.admin_create_invitation(bigint, text, text, text, text, text, text, text, text, integer, text)
  to authenticated;

-- 15. Option B: Reveal active invite link from Vault (canonical lock + hash check + audit)
create or replace function public.admin_reveal_invitation_link(
  p_invitation_id bigint
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_evt miras_private.events%rowtype;
  v_inv miras_private.invitations%rowtype;
  v_tok miras_private.invitation_tokens%rowtype;
  v_secret text;
  v_now timestamptz := now();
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

  -- Step 1: lock event FOR SHARE
  select * into v_evt
  from miras_private.events e
  where e.id = v_evt_id
  for share;

  -- Step 2: lock invitation FOR SHARE
  select * into v_inv
  from miras_private.invitations i
  where i.id = p_invitation_id
  for share;

  if not found or v_inv.event_id <> v_evt_id then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  if v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;

  -- Step 3: lock active invite token row FOR SHARE & verify state
  select * into v_tok
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv.id
    and t.token_purpose = 'invite'
    and t.revoked_at is null
  for share;

  if not found or v_tok.vault_secret_id is null then
    return jsonb_build_object('ok', false, 'code', 'active_link_unavailable');
  end if;

  if v_tok.expires_at is not null and v_tok.expires_at <= v_now then
    return jsonb_build_object('ok', false, 'code', 'token_expired');
  end if;

  select ds.decrypted_secret into v_secret
  from vault.decrypted_secrets ds
  where ds.id = v_tok.vault_secret_id
  limit 1;

  if v_secret is null or miras_private.hash_token(v_secret) <> v_tok.token_hash then
    return jsonb_build_object('ok', false, 'code', 'integrity_check_failed');
  end if;

  perform miras_private.log_audit(
    v_inv.event_id,
    'token',
    v_inv.id::text,
    'invite_link_revealed',
    jsonb_build_object('reference_code', v_inv.reference_code, 'token_version', v_tok.token_version)
  );

  return jsonb_build_object(
    'ok', true,
    'reference_code', v_inv.reference_code,
    'token_version', v_tok.token_version,
    'whatsapp_send_status', v_inv.whatsapp_send_status,
    'invite_token', v_secret
  );
end;
$$;

revoke all on function public.admin_reveal_invitation_link(bigint) from public, anon, service_role;
grant execute on function public.admin_reveal_invitation_link(bigint) to authenticated;

-- 16. Reissue leaked link — ALWAYS revokes BOTH previous `invite` AND previous `qr`!
create or replace function public.admin_reissue_invitation_link(
  p_invitation_id bigint,
  p_reason text default 'reissued_due_to_leak_or_resend'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_evt miras_private.events%rowtype;
  v_inv miras_private.invitations%rowtype;
  v_new_invite_token text;
  v_new_version integer;
  v_qr_revoked boolean := false;
  v_qr_rotated_version integer := null;
  v_now timestamptz := now();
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

  -- Step 1: lock event FOR SHARE
  select * into v_evt
  from miras_private.events e
  where e.id = v_evt_id
  for share;

  -- Step 2: lock invitation FOR UPDATE
  select * into v_inv
  from miras_private.invitations i
  where i.id = p_invitation_id
  for update;

  if not found or v_inv.event_id <> v_evt_id then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  if v_inv.invitation_status <> 'active' then
    return jsonb_build_object('ok', false, 'code', 'invitation_cancelled');
  end if;

  -- Step 3: rotate invite token (revokes old hash & purges old Vault secret)
  select t.raw_invite_token, t.token_version
    into v_new_invite_token, v_new_version
  from miras_private.issue_invite_token_internal(
    v_inv.id,
    v_evt.end_at + interval '1 day',
    p_reason
  ) t;

  -- ALWAYS revoke previous QR token too so leaked QR screenshots cannot be reused!
  if v_inv.rsvp_status = 'confirmed' and v_inv.checked_in_at is null then
    select q.token_version into v_qr_rotated_version
    from miras_private.ensure_or_rotate_qr_token_internal(
      v_inv.id,
      true,
      coalesce(v_evt.checkin_closes_at, v_evt.end_at + interval '30 minutes'),
      coalesce(p_reason, 'reissued_with_invite')
    ) q;
    v_qr_revoked := true;
  else
    update miras_private.invitation_tokens
       set revoked_at = v_now,
           revoked_by = (select auth.uid()),
           revoke_reason = left(coalesce(p_reason, 'reissued_with_invite'), 300)
     where invitation_id = v_inv.id
       and token_purpose = 'qr'
       and revoked_at is null;
    if found then
      v_qr_revoked := true;
    end if;
  end if;

  perform miras_private.log_audit(
    v_inv.event_id,
    'token',
    v_inv.id::text,
    'invite_link_reissued',
    jsonb_build_object(
      'reference_code', v_inv.reference_code,
      'reason', left(coalesce(p_reason, ''), 200),
      'new_token_version', v_new_version,
      'previous_qr_revoked', v_qr_revoked,
      'new_qr_version', v_qr_rotated_version
    )
  );

  return jsonb_build_object(
    'ok', true,
    'reference_code', v_inv.reference_code,
    'token_version', v_new_version,
    'previous_qr_revoked', v_qr_revoked,
    'new_qr_version', v_qr_rotated_version,
    'invite_token', v_new_invite_token
  );
end;
$$;

revoke all on function public.admin_reissue_invitation_link(bigint, text) from public, anon, service_role;
grant execute on function public.admin_reissue_invitation_link(bigint, text) to authenticated;

-- 17. Reissue QR pass only
create or replace function public.admin_reissue_qr_token(
  p_invitation_id bigint,
  p_reason text default 'qr_rotated_by_admin'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_evt miras_private.events%rowtype;
  v_inv miras_private.invitations%rowtype;
  v_version integer;
begin
  select i.event_id into v_evt_id
  from miras_private.invitations i
  where i.id = p_invitation_id;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  perform miras_private.require_event_access(
    v_evt_id,
    array['super_admin', 'event_manager']
  );

  select * into v_evt from miras_private.events e where e.id = v_evt_id for share;
  select * into v_inv from miras_private.invitations i where i.id = p_invitation_id for update;

  if not found or v_inv.event_id <> v_evt_id then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  if v_inv.invitation_status <> 'active' or v_inv.rsvp_status <> 'confirmed' then
    return jsonb_build_object('ok', false, 'code', 'not_eligible_for_qr');
  end if;

  if v_inv.checked_in_at is not null then
    return jsonb_build_object('ok', false, 'code', 'already_checked_in');
  end if;

  select q.token_version into v_version
  from miras_private.ensure_or_rotate_qr_token_internal(
    v_inv.id,
    true,
    coalesce(v_evt.checkin_closes_at, v_evt.end_at + interval '30 minutes'),
    p_reason
  ) q;

  perform miras_private.log_audit(
    v_inv.event_id,
    'token',
    v_inv.id::text,
    'qr_token_rotated',
    jsonb_build_object('reference_code', v_inv.reference_code, 'new_qr_version', v_version, 'reason', left(coalesce(p_reason, ''), 200))
  );

  return jsonb_build_object('ok', true, 'reference_code', v_inv.reference_code, 'qr_token_version', v_version);
end;
$$;

revoke all on function public.admin_reissue_qr_token(bigint, text) from public, anon, service_role;
grant execute on function public.admin_reissue_qr_token(bigint, text) to authenticated;

-- 18. Cancel invitation (canonical lock order + purge Vault secrets)
create or replace function public.admin_cancel_invitation(
  p_invitation_id bigint,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_inv miras_private.invitations%rowtype;
  v_purged_secrets integer := 0;
  v_now timestamptz := now();
begin
  select i.event_id into v_evt_id
  from miras_private.invitations i
  where i.id = p_invitation_id;

  if not found then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  perform miras_private.require_event_access(
    v_evt_id,
    array['super_admin', 'event_manager']
  );

  perform 1 from miras_private.events e where e.id = v_evt_id for share;

  select * into v_inv
  from miras_private.invitations i
  where i.id = p_invitation_id
  for update;

  if not found or v_inv.event_id <> v_evt_id then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  if v_inv.invitation_status = 'cancelled' then
    -- Idempotent cleanup: make sure no stale Vault secret/reference survives.
    v_purged_secrets := miras_private.purge_invitation_vault_secrets_internal(v_inv.id, null);
    update miras_private.invitation_tokens
       set vault_secret_id = null
     where invitation_id = v_inv.id
       and vault_secret_id is not null;
    return jsonb_build_object(
      'ok', true,
      'already_cancelled', true,
      'purged_vault_secrets', v_purged_secrets
    );
  end if;

  -- Prevent cancelling an invitation after actual check-in (preserves ledger & attendance <= 100%)
  if v_inv.checked_in_at is not null
     or exists (select 1 from miras_private.checkins c where c.invitation_id = v_inv.id) then
    return jsonb_build_object('ok', false, 'code', 'cannot_cancel_checked_in_invitation');
  end if;

  -- v3: Physically delete ALL Vault secrets of this invitation (by id and name pattern)
  -- BEFORE clearing references. The transaction stays atomic with the cancellation.
  v_purged_secrets := miras_private.purge_invitation_vault_secrets_internal(v_inv.id, null);

  update miras_private.invitations
     set invitation_status = 'cancelled',
         cancelled_at = v_now,
         cancelled_by = (select auth.uid()),
         cancel_reason = nullif(left(btrim(coalesce(p_reason, '')), 300), ''),
         updated_by = (select auth.uid())
   where id = v_inv.id;

  update miras_private.invitation_tokens
     set revoked_at = v_now,
         revoked_by = (select auth.uid()),
         revoke_reason = left(coalesce(p_reason, 'invitation_cancelled'), 300),
         vault_secret_id = null
   where invitation_id = v_inv.id
     and (revoked_at is null or vault_secret_id is not null);

  perform miras_private.log_audit(
    v_inv.event_id,
    'invitation',
    v_inv.id::text,
    'invitation_cancelled',
    jsonb_build_object(
      'reference_code', v_inv.reference_code,
      'reason', left(coalesce(p_reason, ''), 200),
      'purged_vault_secrets', v_purged_secrets
    )
  );

  return jsonb_build_object(
    'ok', true,
    'reference_code', v_inv.reference_code,
    'purged_vault_secrets', v_purged_secrets
  );
end;
$$;

revoke all on function public.admin_cancel_invitation(bigint, text) from public, anon, service_role;
grant execute on function public.admin_cancel_invitation(bigint, text) to authenticated;

-- 19. Update editable invitation metadata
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

revoke all on function public.admin_update_invitation(bigint, text, text, text, text, text, text, text, text, integer, text)
  from public, anon, service_role;
grant execute on function public.admin_update_invitation(bigint, text, text, text, text, text, text, text, text, integer, text)
  to authenticated;

-- 20. Track MANUAL WhatsApp send status (`not_sent | sent | failed` — no queue/automation)
create or replace function public.admin_mark_whatsapp_status(
  p_invitation_id bigint,
  p_status text,
  p_error text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_evt_id bigint;
  v_inv miras_private.invitations%rowtype;
  v_now timestamptz := now();
begin
  if p_status not in ('not_sent', 'sent', 'failed') then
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

  select * into v_inv
  from miras_private.invitations i
  where i.id = p_invitation_id
  for update;

  update miras_private.invitations
     set whatsapp_send_status = p_status,
         whatsapp_sent_at = case when p_status = 'sent' then v_now else whatsapp_sent_at end,
         whatsapp_sent_by = case when p_status = 'sent' then (select auth.uid()) else whatsapp_sent_by end,
         whatsapp_send_count = case when p_status = 'sent' then whatsapp_send_count + 1 else whatsapp_send_count end,
         whatsapp_last_error = case when p_status = 'failed' then nullif(left(btrim(coalesce(p_error, '')), 300), '') else null end,
         updated_by = (select auth.uid())
   where id = v_inv.id;

  perform miras_private.log_audit(
    v_inv.event_id,
    'invitation',
    v_inv.id::text,
    'whatsapp_status_' || p_status,
    jsonb_build_object('reference_code', v_inv.reference_code)
  );

  return jsonb_build_object('ok', true, 'whatsapp_send_status', p_status);
end;
$$;

revoke all on function public.admin_mark_whatsapp_status(bigint, text, text) from public, anon, service_role;
grant execute on function public.admin_mark_whatsapp_status(bigint, text, text) to authenticated;

-- 21. Audit logs reader (`super_admin` global, `event_manager` event-scoped)
create or replace function public.admin_list_audit_logs(
  p_event_id bigint default null,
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
begin
  if p_event_id is null then
    if not miras_private.has_admin_role(array['super_admin']) then
      raise exception 'Only super_admin can query global audit logs' using errcode = '42501';
    end if;
  else
    perform miras_private.require_event_access(
      p_event_id,
      array['super_admin', 'event_manager']
    );
  end if;

  return coalesce(
    (
      select jsonb_agg(row_data order by created_at desc)
      from (
        select
          l.created_at,
          jsonb_build_object(
            'id', l.id,
            'actor_role', l.actor_role,
            'event_id', l.event_id,
            'entity_type', l.entity_type,
            'entity_id', l.entity_id,
            'action', l.action,
            'metadata', l.metadata,
            'created_at', l.created_at
          ) as row_data
        from miras_private.audit_logs l
        where (p_event_id is null or l.event_id = p_event_id)
        order by l.created_at desc
        limit v_limit
        offset v_offset
      ) sub
    ),
    '[]'::jsonb
  );
end;
$$;

revoke all on function public.admin_list_audit_logs(bigint, integer, integer) from public, anon, service_role;
grant execute on function public.admin_list_audit_logs(bigint, integer, integer) to authenticated;

-- 22. List admin accounts (`super_admin` ONLY)
create or replace function public.admin_list_admin_users()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not miras_private.has_admin_role(array['super_admin']) then
    raise exception 'Only super_admin can list admin users' using errcode = '42501';
  end if;

  return coalesce(
    (
      select jsonb_agg(
        jsonb_build_object(
          'user_id', a.user_id,
          'full_name', a.full_name,
          'email', a.email,
          'role', a.role,
          'all_events_access', a.all_events_access,
          'is_active', a.is_active,
          'event_ids', coalesce(
            (
              select jsonb_agg(s.event_id order by s.event_id)
              from miras_private.admin_event_scopes s
              where s.user_id = a.user_id
            ),
            '[]'::jsonb
          ),
          'created_at', a.created_at,
          'updated_at', a.updated_at
        )
        order by a.is_active desc, a.role asc, a.full_name asc
      )
      from miras_private.admin_users a
    ),
    '[]'::jsonb
  );
end;
$$;

revoke all on function public.admin_list_admin_users() from public, anon, service_role;
grant execute on function public.admin_list_admin_users() to authenticated;

-- 23. Manage admin accounts with ATOMIC last-`super_admin` guard (`pg_advisory_xact_lock`)
create or replace function public.admin_upsert_admin_user(
  p_user_id uuid,
  p_full_name text,
  p_email text,
  p_role text,
  p_all_events_access boolean default false,
  p_is_active boolean default true,
  p_event_ids bigint[] default array[]::bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_active_super_admins integer;
  v_target_was_super boolean := false;
begin
  if not miras_private.has_admin_role(array['super_admin']) then
    raise exception 'Only super_admin can manage admin users' using errcode = '42501';
  end if;

  if p_role not in ('super_admin', 'event_manager', 'invitation_operator', 'checkin_staff', 'viewer') then
    return jsonb_build_object('ok', false, 'code', 'invalid_role');
  end if;

  -- Serialize concurrent admin role/status changes to guarantee >= 1 active super_admin
  perform pg_advisory_xact_lock(hashtext('miras_private.admin_users.super_admin_guard'));

  -- Re-verify caller is still an active super_admin after acquiring lock
  if not miras_private.has_admin_role(array['super_admin']) then
    raise exception 'Insufficient permissions' using errcode = '42501';
  end if;

  select (role = 'super_admin' and is_active = true)
    into v_target_was_super
  from miras_private.admin_users
  where user_id = p_user_id
  for update;

  if coalesce(v_target_was_super, false) and (p_role <> 'super_admin' or not coalesce(p_is_active, true)) then
    select count(*) into v_active_super_admins
    from miras_private.admin_users
    where role = 'super_admin' and is_active = true;

    if v_active_super_admins <= 1 then
      return jsonb_build_object('ok', false, 'code', 'cannot_remove_last_super_admin');
    end if;
  end if;

  insert into miras_private.admin_users (
    user_id, full_name, email, role, all_events_access, is_active, created_by, updated_by
  ) values (
    p_user_id,
    btrim(p_full_name),
    lower(btrim(p_email)),
    p_role,
    (p_role = 'super_admin' or coalesce(p_all_events_access, false)),
    coalesce(p_is_active, true),
    (select auth.uid()),
    (select auth.uid())
  )
  on conflict (user_id) do update
    set full_name = excluded.full_name,
        email = excluded.email,
        role = excluded.role,
        all_events_access = excluded.all_events_access,
        is_active = excluded.is_active,
        updated_by = (select auth.uid());

  delete from miras_private.admin_event_scopes
   where user_id = p_user_id;

  if p_role <> 'super_admin' and not coalesce(p_all_events_access, false) and p_event_ids is not null then
    insert into miras_private.admin_event_scopes (user_id, event_id, granted_by)
    select p_user_id, eid, (select auth.uid())
    from unnest(p_event_ids) as eid
    on conflict (user_id, event_id) do nothing;
  end if;

  perform miras_private.log_audit(
    null,
    'admin_user',
    p_user_id::text,
    'admin_user_upserted',
    jsonb_build_object('role', p_role, 'is_active', coalesce(p_is_active, true), 'all_events_access', coalesce(p_all_events_access, false))
  );

  return jsonb_build_object('ok', true, 'user_id', p_user_id);
end;
$$;

revoke all on function public.admin_upsert_admin_user(uuid, text, text, text, boolean, boolean, bigint[])
  from public, anon, service_role;
grant execute on function public.admin_upsert_admin_user(uuid, text, text, text, boolean, boolean, bigint[])
  to authenticated;
