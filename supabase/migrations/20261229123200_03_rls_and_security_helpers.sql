-- ============================================================================
-- Migration 03: RLS, Integrity Triggers, Vault Helpers & Storage Policies
-- Project: مراس أثر الموسم — نظام الدعوات الإلكترونية ولوحة الإدارة والتحقق من الحضور
-- Branch: feature/miras-invitations (isolated worktree)
-- Version: v3 DRAFT — DO NOT APPLY WITHOUT EXPLICIT APPROVAL
-- ============================================================================
-- Key v2 fixes (preserved in v3):
--   - Fixed `next_reference_code`: NEVER truncates sequence numbers past 4 digits.
--   - Removed blanket `service_role` grants on `miras_private` tables/sequences.
--   - `ensure_or_rotate_qr_token_internal` rotates expired QR tokens automatically.
--   - `compute_event_stats` internal helper cleanly defines rate formulas.
--   - Storage bucket uses `ON CONFLICT (id) DO NOTHING` (never flips existing
--     private bucket to public automatically!).
--   - Strict Storage path regex blocks traversal (`..`), slashes, dotfiles, etc.
--   - All timestamps use pure `now()` (TIMESTAMPTZ).
-- Key v3 fixes:
--   - `protect_checked_in_invitation` trigger blocks cancelling/un-confirming any
--     invitation that already checked in (guarantees attendance <= 100%).
--   - `sync_event_token_expiries_internal` centralizes expiry sync on event
--     reschedule without rotating invitation/QR token hashes or versions.
--   - `purge_invitation_vault_secrets_internal` deletes ALL Vault secrets tied
--     to an invitation (by token reference AND deterministic secret name pattern)
--     on cancellation, reissue, and orphan cleanup.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Enable + Force RLS on every table & revoke all client/service defaults
-- ----------------------------------------------------------------------------
alter table miras_private.events enable row level security;
alter table miras_private.events force row level security;

alter table miras_private.event_assets enable row level security;
alter table miras_private.event_assets force row level security;

alter table miras_private.event_agenda_items enable row level security;
alter table miras_private.event_agenda_items force row level security;

alter table miras_private.admin_users enable row level security;
alter table miras_private.admin_users force row level security;

alter table miras_private.admin_event_scopes enable row level security;
alter table miras_private.admin_event_scopes force row level security;

alter table miras_private.invitations enable row level security;
alter table miras_private.invitations force row level security;

alter table miras_private.invitation_tokens enable row level security;
alter table miras_private.invitation_tokens force row level security;

alter table miras_private.checkins enable row level security;
alter table miras_private.checkins force row level security;

alter table miras_private.audit_logs enable row level security;
alter table miras_private.audit_logs force row level security;

revoke all on all tables in schema miras_private from public, anon, authenticated, service_role;
revoke all on all sequences in schema miras_private from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. Make audit_logs strictly append-only
-- ----------------------------------------------------------------------------
create or replace function miras_private.prevent_audit_mutation()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  raise exception 'audit_logs is append-only and cannot be modified or deleted.';
end;
$$;

revoke all on function miras_private.prevent_audit_mutation() from public, anon, authenticated, service_role;

drop trigger if exists audit_logs_immutable_trig on miras_private.audit_logs;
create trigger audit_logs_immutable_trig
  before update or delete on miras_private.audit_logs
  for each row execute function miras_private.prevent_audit_mutation();

-- ----------------------------------------------------------------------------
-- 3. Reference code generator (NEVER truncates sequence values >= 10000!)
-- ----------------------------------------------------------------------------
create or replace function miras_private.next_reference_code(p_event_id bigint)
returns text
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_seq bigint := nextval('miras_private.invitation_ref_seq');
  v_num text;
begin
  if v_seq < 10000 then
    v_num := lpad(v_seq::text, 4, '0');
  else
    v_num := v_seq::text;
  end if;

  return 'MRS-' || p_event_id::text || '-' || v_num;
end;
$$;

revoke all on function miras_private.next_reference_code(bigint) from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 4. Admin identity & authorization helpers (NEVER trust user_metadata;
--    explicitly reject anonymous JWT sessions)
-- ----------------------------------------------------------------------------
create or replace function miras_private.current_admin_role()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select a.role
  from miras_private.admin_users a
  where a.user_id = (select auth.uid())
    and coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false) = false
    and a.is_active = true
  limit 1;
$$;

revoke all on function miras_private.current_admin_role() from public, anon, authenticated, service_role;

create or replace function miras_private.has_admin_role(p_roles text[])
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from miras_private.admin_users a
    where a.user_id = (select auth.uid())
      and coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false) = false
      and a.is_active = true
      and a.role = any(p_roles)
  );
$$;

revoke all on function miras_private.has_admin_role(text[]) from public, anon, authenticated, service_role;

create or replace function miras_private.can_access_event(
  p_event_id bigint,
  p_roles text[]
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from miras_private.admin_users a
    where a.user_id = (select auth.uid())
      and coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false) = false
      and a.is_active = true
      and a.role = any(p_roles)
      and (
        a.role = 'super_admin'
        or a.all_events_access = true
        or exists (
          select 1
          from miras_private.admin_event_scopes s
          where s.user_id = a.user_id
            and s.event_id = p_event_id
        )
      )
  );
$$;

revoke all on function miras_private.can_access_event(bigint, text[]) from public, anon, authenticated, service_role;

create or replace function miras_private.require_event_access(
  p_event_id bigint,
  p_roles text[]
)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if (select auth.uid()) is null
     or coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false) = true then
    raise exception 'Authentication required' using errcode = '42501';
  end if;

  if not miras_private.can_access_event(p_event_id, p_roles) then
    raise exception 'Insufficient permissions for this event' using errcode = '42501';
  end if;
end;
$$;

revoke all on function miras_private.require_event_access(bigint, text[]) from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 5. Defense-in-depth trigger enforcing check-in eligibility (QR only)
-- ----------------------------------------------------------------------------
create or replace function miras_private.enforce_checkin_eligibility()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
  v_rsvp text;
  v_event_id bigint;
  v_evt_status text;
  v_tok_purpose text;
  v_tok_revoked timestamptz;
  v_tok_inv_id bigint;
begin
  if new.checkin_method <> 'qr' then
    raise exception 'Only QR check-in is allowed in the current phase';
  end if;

  select i.invitation_status, i.rsvp_status, i.event_id
    into v_status, v_rsvp, v_event_id
  from miras_private.invitations i
  where i.id = new.invitation_id;

  if not found then
    raise exception 'Invitation not found for check-in';
  end if;

  if v_event_id <> new.event_id then
    raise exception 'Check-in event_id does not match invitation event_id';
  end if;

  select e.status into v_evt_status
  from miras_private.events e
  where e.id = new.event_id;

  if v_evt_status <> 'published' then
    raise exception 'Cannot check in for an unpublished event';
  end if;

  if v_status <> 'active' then
    raise exception 'Cannot check in a cancelled invitation';
  end if;

  if v_rsvp <> 'confirmed' then
    raise exception 'Cannot check in an unconfirmed invitation (rsvp_status = %)', v_rsvp;
  end if;

  if new.token_id is null then
    raise exception 'Check-in requires an active QR token';
  end if;

  select t.token_purpose, t.revoked_at, t.invitation_id
    into v_tok_purpose, v_tok_revoked, v_tok_inv_id
  from miras_private.invitation_tokens t
  where t.id = new.token_id;

  if not found or v_tok_inv_id <> new.invitation_id or v_tok_purpose <> 'qr' or v_tok_revoked is not null then
    raise exception 'Check-in token is invalid, wrong purpose, or revoked';
  end if;

  return new;
end;
$$;

revoke all on function miras_private.enforce_checkin_eligibility() from public, anon, authenticated, service_role;

drop trigger if exists checkins_eligibility_trig on miras_private.checkins;
create trigger checkins_eligibility_trig
  before insert on miras_private.checkins
  for each row execute function miras_private.enforce_checkin_eligibility();

-- ----------------------------------------------------------------------------
-- 5b. Defense-in-depth trigger preventing cancellation or un-confirmation of
--     any invitation that has already checked in (guarantees attendance <= 100%)
-- ----------------------------------------------------------------------------
create or replace function miras_private.protect_checked_in_invitation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.checked_in_at is not null
     or exists (select 1 from miras_private.checkins c where c.invitation_id = old.id) then
    if new.invitation_status <> 'active' then
      raise exception 'Cannot cancel an invitation after check-in';
    end if;
    if new.rsvp_status <> 'confirmed' then
      raise exception 'Cannot change RSVP away from confirmed after check-in';
    end if;
  end if;

  return new;
end;
$$;

revoke all on function miras_private.protect_checked_in_invitation()
  from public, anon, authenticated, service_role;

drop trigger if exists invitations_protect_checked_in_trig on miras_private.invitations;
create trigger invitations_protect_checked_in_trig
  before update on miras_private.invitations
  for each row execute function miras_private.protect_checked_in_invitation();

-- ----------------------------------------------------------------------------
-- 6. Audit logging helper (automatically scrubs sensitive keys)
-- ----------------------------------------------------------------------------
create or replace function miras_private.log_audit(
  p_event_id bigint,
  p_entity_type text,
  p_entity_id text,
  p_action text,
  p_metadata jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role text := miras_private.current_admin_role();
begin
  insert into miras_private.audit_logs (
    actor_user_id,
    actor_role,
    event_id,
    entity_type,
    entity_id,
    action,
    metadata
  ) values (
    v_uid,
    coalesce(v_role, case when v_uid is null then 'guest' else 'unknown' end),
    p_event_id,
    p_entity_type,
    p_entity_id,
    p_action,
    miras_private.scrub_audit_metadata(p_metadata)
  );
end;
$$;

revoke all on function miras_private.log_audit(bigint, text, text, text, jsonb)
  from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 7. Internal event statistics helper (avoids cross-RPC SECURITY DEFINER calls)
--    Explicit rate formulas:
--      - confirmation_rate_pct = confirmed / active_invitations * 100
--      - decline_rate_pct      = declined  / active_invitations * 100
--      - response_rate_pct     = (confirmed + declined) / active_invitations * 100
--      - cancellation_rate_pct = cancelled / total_invitations * 100
--      - attendance_rate_of_confirmed_pct = checked_in / confirmed * 100
-- ----------------------------------------------------------------------------
create or replace function miras_private.compute_event_stats(p_event_id bigint)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with agg as (
    select
      count(*) as total_invitations,
      count(*) filter (where invitation_status = 'active') as active_invitations,
      count(*) filter (where invitation_status = 'cancelled') as cancelled_invitations,
      count(*) filter (where invitation_status = 'active' and rsvp_status = 'confirmed') as rsvp_confirmed,
      count(*) filter (where invitation_status = 'active' and rsvp_status = 'declined') as rsvp_declined,
      count(*) filter (where invitation_status = 'active' and rsvp_status = 'pending') as rsvp_pending,
      coalesce(sum(companions_count) filter (where invitation_status = 'active' and rsvp_status = 'confirmed'), 0) as expected_companions,
      count(*) filter (where invitation_status = 'active' and whatsapp_send_status = 'sent') as whatsapp_sent,
      count(*) filter (where invitation_status = 'active' and whatsapp_send_status = 'not_sent') as whatsapp_not_sent,
      count(*) filter (where invitation_status = 'active' and whatsapp_send_status = 'failed') as whatsapp_failed,
      count(*) filter (where checked_in_at is not null) as checked_in,
      count(*) filter (where invitation_status = 'active' and guest_category = 'regular') as cat_regular,
      count(*) filter (where invitation_status = 'active' and guest_category = 'vip') as cat_vip,
      count(*) filter (where invitation_status = 'active' and guest_category = 'team') as cat_team,
      count(*) filter (where invitation_status = 'active' and guest_category = 'speaker') as cat_speaker
    from miras_private.invitations
    where event_id = p_event_id
  )
  select jsonb_build_object(
    'total_invitations', total_invitations,
    'active_invitations', active_invitations,
    'cancelled_invitations', cancelled_invitations,
    'rsvp_confirmed', rsvp_confirmed,
    'rsvp_declined', rsvp_declined,
    'rsvp_pending', rsvp_pending,
    'expected_companions', expected_companions,
    'whatsapp_sent', whatsapp_sent,
    'whatsapp_not_sent', whatsapp_not_sent,
    'whatsapp_failed', whatsapp_failed,
    'checked_in', checked_in,
    'confirmation_rate_pct', coalesce(round((rsvp_confirmed::numeric * 100) / nullif(active_invitations, 0), 2), 0),
    'decline_rate_pct', coalesce(round((rsvp_declined::numeric * 100) / nullif(active_invitations, 0), 2), 0),
    'response_rate_pct', coalesce(round(((rsvp_confirmed + rsvp_declined)::numeric * 100) / nullif(active_invitations, 0), 2), 0),
    'cancellation_rate_pct', coalesce(round((cancelled_invitations::numeric * 100) / nullif(total_invitations, 0), 2), 0),
    'attendance_rate_of_confirmed_pct', coalesce(round((checked_in::numeric * 100) / nullif(rsvp_confirmed, 0), 2), 0),
    'by_category', jsonb_build_object(
      'regular', cat_regular,
      'vip', cat_vip,
      'team', cat_team,
      'speaker', cat_speaker
    )
  )
  from agg;
$$;

revoke all on function miras_private.compute_event_stats(bigint)
  from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 8. Vault helpers (QR HMAC derivation + Option-B active invite token storage)
-- ----------------------------------------------------------------------------
create or replace function miras_private.derive_qr_token(
  p_invitation_id bigint,
  p_token_version integer
)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_secret text;
  v_mac bytea;
  v_b64 text;
begin
  select ds.decrypted_secret
    into v_secret
  from vault.decrypted_secrets ds
  where ds.name = 'miras_qr_hmac_secret'
  limit 1;

  if v_secret is null or char_length(v_secret) < 32 then
    raise exception 'Vault secret miras_qr_hmac_secret is missing or too short (minimum 32 chars).';
  end if;

  v_mac := extensions.hmac(
    convert_to('miras-qr-v1:' || p_invitation_id::text || ':' || p_token_version::text, 'UTF8'),
    convert_to(v_secret, 'UTF8'),
    'sha256'
  );

  v_b64 := encode(v_mac, 'base64');
  v_b64 := replace(replace(replace(rtrim(v_b64, '='), '+', '-'), '/', '_'), E'\n', '');
  return 'qr_' || v_b64;
end;
$$;

revoke all on function miras_private.derive_qr_token(bigint, integer)
  from public, anon, authenticated, service_role;

create or replace function miras_private.purge_invite_vault_secret_internal(
  p_vault_secret_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_vault_secret_id is not null then
    delete from vault.secrets where id = p_vault_secret_id;
  end if;
end;
$$;

revoke all on function miras_private.purge_invite_vault_secret_internal(uuid)
  from public, anon, authenticated, service_role;

-- v3: Sweep every Vault secret belonging to one invitation.
-- Matches BOTH token references and deterministic secret names
-- (`miras_invite_<invitation_id>_v<version>`) so even orphaned secrets are
-- removed. Optional `p_keep_secret_id` preserves the newly created active
-- secret during a token rotation/reissue.
create or replace function miras_private.purge_invitation_vault_secrets_internal(
  p_invitation_id bigint,
  p_keep_secret_id uuid default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_deleted integer := 0;
begin
  delete from vault.secrets s
   where (s.id = p_keep_secret_id) is not true
     and (
       s.id in (
         select t.vault_secret_id
         from miras_private.invitation_tokens t
         where t.invitation_id = p_invitation_id
           and t.vault_secret_id is not null
       )
       or s.name ~ ('^miras_invite_' || p_invitation_id::text || '_v[0-9]+$')
     );

  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;

revoke all on function miras_private.purge_invitation_vault_secrets_internal(bigint, uuid)
  from public, anon, authenticated, service_role;

comment on function miras_private.purge_invitation_vault_secrets_internal(bigint, uuid) is
  'حذف فعلي لجميع أسرار Vault الخاصة بدعوة معينة (بالمرجع وباسم السر) مع إمكانية إبقاء السر الجديد النشط أثناء التدوير.';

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
begin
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
    p_expires_at,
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

revoke all on function miras_private.issue_invite_token_internal(bigint, timestamptz, text)
  from public, anon, authenticated, service_role;

create or replace function miras_private.ensure_or_rotate_qr_token_internal(
  p_invitation_id bigint,
  p_force_rotate boolean default false,
  p_expires_at timestamptz default null,
  p_reason text default 'rsvp_confirmed'
)
returns table (
  token_id bigint,
  token_version integer,
  raw_qr_token text
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_active miras_private.invitation_tokens%rowtype;
  v_next_version integer;
  v_raw text;
  v_new_id bigint;
  v_now timestamptz := now();
  v_is_expired boolean := false;
begin
  -- Caller MUST already hold `invitations FOR UPDATE` lock to follow canonical order.
  select *
    into v_active
  from miras_private.invitation_tokens t
  where t.invitation_id = p_invitation_id
    and t.token_purpose = 'qr'
    and t.revoked_at is null
  for update;

  if found then
    v_is_expired := (v_active.expires_at is not null and v_active.expires_at <= v_now);

    -- Reuse active non-expired QR pass (updating expires_at if event schedule shifted)
    if not p_force_rotate and not v_is_expired then
      if v_active.expires_at is distinct from p_expires_at then
        update miras_private.invitation_tokens
           set expires_at = p_expires_at
         where id = v_active.id;
      end if;

      return query
        select
          v_active.id,
          v_active.token_version,
          miras_private.derive_qr_token(p_invitation_id, v_active.token_version);
      return;
    end if;
  end if;

  select coalesce(max(t.token_version), 0) + 1
    into v_next_version
  from miras_private.invitation_tokens t
  where t.invitation_id = p_invitation_id
    and t.token_purpose = 'qr';

  v_raw := miras_private.derive_qr_token(p_invitation_id, v_next_version);

  if found then
    update miras_private.invitation_tokens
       set revoked_at = v_now,
           revoked_by = (select auth.uid()),
           revoke_reason = left(
             case when v_is_expired then 'qr_expired_rotated' else coalesce(p_reason, 'qr_reissued') end,
             300
           )
     where id = v_active.id;
  end if;

  insert into miras_private.invitation_tokens (
    invitation_id,
    token_purpose,
    token_hash,
    token_version,
    expires_at,
    issued_by
  ) values (
    p_invitation_id,
    'qr',
    miras_private.hash_token(v_raw),
    v_next_version,
    p_expires_at,
    (select auth.uid())
  )
  returning id into v_new_id;

  if found then
    update miras_private.invitation_tokens
       set replaced_by_id = v_new_id
     where id = v_active.id;
  end if;

  return query select v_new_id, v_next_version, v_raw;
end;
$$;

revoke all on function miras_private.ensure_or_rotate_qr_token_internal(bigint, boolean, timestamptz, text)
  from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 8b. Event schedule -> active token expiry synchronization (v3)
--     Updates `expires_at` ONLY; NEVER changes token_hash, token_version,
--     revoked_at, or raw invitation links.
--     Policy:
--       invite token expiry = event end + 1 day
--       qr token expiry     = checkin_closes_at (fallback: event end + 30 minutes)
--     Caller MUST already hold `events FOR UPDATE/SHARE` per canonical lock order.
-- ----------------------------------------------------------------------------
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
  v_invite_expires timestamptz := p_end_at + interval '1 day';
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

revoke all on function miras_private.sync_event_token_expiries_internal(bigint, timestamptz, timestamptz)
  from public, anon, authenticated, service_role;

comment on function miras_private.sync_event_token_expiries_internal(bigint, timestamptz, timestamptz) is
  'مزامنة انتهاء صلاحية الرموز النشطة (invite/qr) مع مواعيد الفعالية الجديدة دون تغيير تجزئات الرموز أو أرقام إصدارها أو روابط الدعوات.';

-- ----------------------------------------------------------------------------
-- 9. Supabase Storage bucket & strict RLS policies (`event-assets`)
--    - Uses `ON CONFLICT (id) DO NOTHING`: NEVER converts an existing private
--      bucket to public automatically!
--    - Strict path validation blocks traversal (`..`), backslashes, dotfiles,
--      double slashes, leading zeros, or arbitrary nested folders.
--    - Official shared non-personal event artwork ONLY.
-- ----------------------------------------------------------------------------
create or replace function public.can_manage_event_asset(p_object_name text)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_event_id_text text;
begin
  if (select auth.uid()) is null
     or coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false) = true then
    return false;
  end if;

  if p_object_name is null
     or position('..' in p_object_name) > 0
     or position(chr(92) in p_object_name) > 0
     or position('//' in p_object_name) > 0
     or p_object_name !~ '^events/[1-9][0-9]*/[a-zA-Z0-9][a-zA-Z0-9._-]*\.(png|jpg|jpeg|webp)$' then
    return false;
  end if;

  v_event_id_text := split_part(p_object_name, '/', 2);
  return miras_private.can_access_event(
    v_event_id_text::bigint,
    array['super_admin', 'event_manager']
  );
end;
$$;

revoke all on function public.can_manage_event_asset(text) from public, anon, service_role;
grant execute on function public.can_manage_event_asset(text) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'event-assets',
  'event-assets',
  true,
  5242880,
  array['image/png', 'image/jpeg', 'image/webp']
)
on conflict (id) do nothing;

drop policy if exists "event_assets_public_read" on storage.objects;
create policy "event_assets_public_read"
  on storage.objects
  for select
  to anon, authenticated
  using (bucket_id = 'event-assets');

drop policy if exists "event_assets_admin_insert" on storage.objects;
create policy "event_assets_admin_insert"
  on storage.objects
  for insert
  to authenticated
  with check (
    bucket_id = 'event-assets'
    and (select public.can_manage_event_asset(name))
  );

drop policy if exists "event_assets_admin_update" on storage.objects;
create policy "event_assets_admin_update"
  on storage.objects
  for update
  to authenticated
  using (
    bucket_id = 'event-assets'
    and (select public.can_manage_event_asset(name))
  )
  with check (
    bucket_id = 'event-assets'
    and (select public.can_manage_event_asset(name))
  );

drop policy if exists "event_assets_admin_delete" on storage.objects;
create policy "event_assets_admin_delete"
  on storage.objects
  for delete
  to authenticated
  using (
    bucket_id = 'event-assets'
    and (select public.can_manage_event_asset(name))
  );
