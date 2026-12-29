-- ============================================================================
-- Migration 02: Core Tables, Constraints & Indexes in `miras_private`
-- Project: مراس أثر الموسم — نظام الدعوات الإلكترونية ولوحة الإدارة والتحقق من الحضور
-- Branch: feature/miras-invitations (isolated worktree)
-- Version: v3 DRAFT — DO NOT APPLY WITHOUT EXPLICIT APPROVAL
-- ============================================================================
-- Key v3 note: All v2 schema fixes are preserved; v3 protections build on these
-- constraints (`UNIQUE(invitation_id)` on checkins, `invitation_tokens_vault_*`
-- CHECK constraints, and `on delete restrict` from checkins to events/invitations).
-- Key v2 fixes:
--   - All timestamp defaults use `now()` directly (pure TIMESTAMPTZ).
--   - `checkins.checkin_method` restricted to `'qr'` ONLY in this phase.
--   - `invitations.whatsapp_send_status` restricted to manual states:
--     `not_sent | sent | failed` (no automated `queued` state).
--   - `invitations.reference_code` CHECK supports unbounded digits after 4 digits.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Events
-- ----------------------------------------------------------------------------
create table if not exists miras_private.events (
  id bigint generated always as identity primary key,
  season_event_id integer unique,
  slug text not null unique
    check (slug ~ '^[a-z0-9]+(?:-[a-z0-9]+)*$'),
  title text not null check (char_length(btrim(title)) between 2 and 240),
  subtitle text,
  event_type text not null default 'لقاء'
    check (char_length(btrim(event_type)) between 2 and 80),
  execution_mode text not null default 'حضوري'
    check (execution_mode in ('حضوري', 'عن بُعد', 'هجين')),
  description text,
  hijri_date_label text,
  gregorian_date_label text,
  timezone text not null default 'Asia/Riyadh',
  start_at timestamptz not null,
  end_at timestamptz not null,
  venue_name text,
  venue_address text,
  venue_map_url text
    check (venue_map_url is null or venue_map_url ~ '^https?://'),
  dress_code text,
  invitation_image_path text,
  invitation_cover_path text,
  whatsapp_template text,
  rsvp_deadline_at timestamptz,
  checkin_opens_at timestamptz,
  checkin_closes_at timestamptz,
  capacity integer check (capacity is null or capacity > 0),
  status text not null default 'draft'
    check (status in ('draft', 'published', 'archived')),
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint events_time_order_chk check (end_at > start_at),
  constraint events_checkin_window_chk check (
    checkin_opens_at is null
    or checkin_closes_at is null
    or checkin_closes_at > checkin_opens_at
  )
);

create index if not exists events_status_start_idx
  on miras_private.events (status, start_at desc);
create index if not exists events_created_by_idx
  on miras_private.events (created_by) where created_by is not null;
create index if not exists events_updated_by_idx
  on miras_private.events (updated_by) where updated_by is not null;

create trigger events_touch_updated_at
  before update on miras_private.events
  for each row execute function miras_private.touch_updated_at();

comment on table miras_private.events is
  'جدول الفعاليات القابل للتوسع مع صور الدعوات ونوافذ التأكيد والتحقق والتوقيت الرسمي (Asia/Riyadh).';

-- ----------------------------------------------------------------------------
-- 2. Event assets (official shared non-personal event artwork metadata)
-- ----------------------------------------------------------------------------
create table if not exists miras_private.event_assets (
  id bigint generated always as identity primary key,
  event_id bigint not null references miras_private.events(id) on delete cascade,
  asset_kind text not null
    check (asset_kind in ('invitation_card', 'cover', 'poster', 'venue_map', 'speaker_photo', 'other')),
  storage_bucket text not null default 'event-assets',
  storage_path text not null,
  alt_text text,
  mime_type text,
  sort_order integer not null default 0,
  is_active boolean not null default true,
  uploaded_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint event_assets_bucket_path_unique unique (storage_bucket, storage_path)
);

create index if not exists event_assets_event_kind_idx
  on miras_private.event_assets (event_id, asset_kind, sort_order)
  where is_active;
create index if not exists event_assets_uploaded_by_idx
  on miras_private.event_assets (uploaded_by) where uploaded_by is not null;

-- ----------------------------------------------------------------------------
-- 3. Event agenda items (editable schedule per event)
-- ----------------------------------------------------------------------------
create table if not exists miras_private.event_agenda_items (
  id bigint generated always as identity primary key,
  event_id bigint not null references miras_private.events(id) on delete cascade,
  sort_order integer not null default 0 check (sort_order >= 0),
  start_time time not null,
  end_time time,
  title text not null check (char_length(btrim(title)) between 2 and 200),
  description text,
  speaker_name text,
  location_detail text,
  is_visible boolean not null default true,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint agenda_time_order_chk check (end_time is null or end_time > start_time)
);

create index if not exists event_agenda_items_event_order_idx
  on miras_private.event_agenda_items (event_id, sort_order, start_time);
create index if not exists event_agenda_items_created_by_idx
  on miras_private.event_agenda_items (created_by) where created_by is not null;
create index if not exists event_agenda_items_updated_by_idx
  on miras_private.event_agenda_items (updated_by) where updated_by is not null;

create trigger event_agenda_items_touch_updated_at
  before update on miras_private.event_agenda_items
  for each row execute function miras_private.touch_updated_at();

-- ----------------------------------------------------------------------------
-- 4. Admin users & roles (strictly allow-listed; NO public signup trigger)
-- ----------------------------------------------------------------------------
create table if not exists miras_private.admin_users (
  user_id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null check (char_length(btrim(full_name)) between 2 and 120),
  email text not null,
  role text not null
    check (role in ('super_admin', 'event_manager', 'invitation_operator', 'checkin_staff', 'viewer')),
  all_events_access boolean not null default false,
  is_active boolean not null default true,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists admin_users_email_lower_uidx
  on miras_private.admin_users (lower(email));
create index if not exists admin_users_active_role_idx
  on miras_private.admin_users (role) where is_active;
create index if not exists admin_users_created_by_idx
  on miras_private.admin_users (created_by) where created_by is not null;
create index if not exists admin_users_updated_by_idx
  on miras_private.admin_users (updated_by) where updated_by is not null;

create trigger admin_users_touch_updated_at
  before update on miras_private.admin_users
  for each row execute function miras_private.touch_updated_at();

-- ----------------------------------------------------------------------------
-- 5. Admin event scopes
-- ----------------------------------------------------------------------------
create table if not exists miras_private.admin_event_scopes (
  user_id uuid not null references miras_private.admin_users(user_id) on delete cascade,
  event_id bigint not null references miras_private.events(id) on delete cascade,
  granted_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (user_id, event_id)
);

create index if not exists admin_event_scopes_event_idx
  on miras_private.admin_event_scopes (event_id);
create index if not exists admin_event_scopes_granted_by_idx
  on miras_private.admin_event_scopes (granted_by) where granted_by is not null;

-- ----------------------------------------------------------------------------
-- 6. Invitations (ONLY name + category required; manual WhatsApp tracking only)
-- ----------------------------------------------------------------------------
create sequence if not exists miras_private.invitation_ref_seq start 1001;

create table if not exists miras_private.invitations (
  id bigint generated always as identity primary key,
  event_id bigint not null references miras_private.events(id) on delete restrict,
  reference_code text not null unique
    check (reference_code ~ '^MRS-[0-9]{1,8}-[0-9]{4,}$'),
  honorific text check (honorific is null or char_length(btrim(honorific)) <= 40),
  full_name text not null check (char_length(btrim(full_name)) between 2 and 140),
  organization text check (organization is null or char_length(btrim(organization)) <= 160),
  job_title text check (job_title is null or char_length(btrim(job_title)) <= 120),
  phone_raw text,
  phone_e164 text check (phone_e164 is null or phone_e164 ~ '^[1-9][0-9]{7,14}$'),
  email text check (email is null or char_length(btrim(email)) <= 160),

  guest_category text not null default 'regular'
    check (guest_category in ('regular', 'vip', 'team', 'speaker')),
  seat_or_group text check (seat_or_group is null or char_length(btrim(seat_or_group)) <= 80),
  max_companions integer not null default 0 check (max_companions between 0 and 10),

  invitation_status text not null default 'active'
    check (invitation_status in ('active', 'cancelled')),
  rsvp_status text not null default 'pending'
    check (rsvp_status in ('pending', 'confirmed', 'declined')),
  rsvp_at timestamptz,
  rsvp_note text check (rsvp_note is null or char_length(rsvp_note) <= 500),
  companions_count integer not null default 0
    check (companions_count >= 0 and companions_count <= max_companions),

  -- Manual WhatsApp dispatch tracking ONLY (no automated queue or scheduling)
  whatsapp_send_status text not null default 'not_sent'
    check (whatsapp_send_status in ('not_sent', 'sent', 'failed')),
  whatsapp_sent_at timestamptz,
  whatsapp_sent_by uuid references auth.users(id) on delete set null,
  whatsapp_send_count integer not null default 0 check (whatsapp_send_count >= 0),
  whatsapp_last_error text check (whatsapp_last_error is null or char_length(whatsapp_last_error) <= 300),

  checked_in_at timestamptz,

  cancelled_at timestamptz,
  cancelled_by uuid references auth.users(id) on delete set null,
  cancel_reason text check (cancel_reason is null or char_length(cancel_reason) <= 300),

  admin_notes text check (admin_notes is null or char_length(admin_notes) <= 1000),

  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint invitations_id_event_unique unique (id, event_id),
  constraint invitations_cancelled_meta_chk check (
    (invitation_status = 'active' and cancelled_at is null)
    or (invitation_status = 'cancelled' and cancelled_at is not null)
  )
);

create unique index if not exists invitations_active_event_phone_uidx
  on miras_private.invitations (event_id, phone_e164)
  where phone_e164 is not null and invitation_status = 'active';

create index if not exists invitations_event_filters_idx
  on miras_private.invitations (event_id, invitation_status, guest_category, rsvp_status);
create index if not exists invitations_event_whatsapp_idx
  on miras_private.invitations (event_id, whatsapp_send_status)
  where invitation_status = 'active';
create index if not exists invitations_event_checked_in_idx
  on miras_private.invitations (event_id, checked_in_at)
  where checked_in_at is not null;
create index if not exists invitations_event_created_idx
  on miras_private.invitations (event_id, created_at desc);
create index if not exists invitations_whatsapp_sent_by_idx
  on miras_private.invitations (whatsapp_sent_by) where whatsapp_sent_by is not null;
create index if not exists invitations_cancelled_by_idx
  on miras_private.invitations (cancelled_by) where cancelled_by is not null;
create index if not exists invitations_created_by_idx
  on miras_private.invitations (created_by) where created_by is not null;
create index if not exists invitations_updated_by_idx
  on miras_private.invitations (updated_by) where updated_by is not null;

create trigger invitations_touch_updated_at
  before update on miras_private.invitations
  for each row execute function miras_private.touch_updated_at();

-- ----------------------------------------------------------------------------
-- 7. Invitation tokens (strictly separated `invite` vs `qr`, SHA-256 hash only)
-- ----------------------------------------------------------------------------
create table if not exists miras_private.invitation_tokens (
  id bigint generated always as identity primary key,
  invitation_id bigint not null references miras_private.invitations(id) on delete cascade,
  token_purpose text not null check (token_purpose in ('invite', 'qr')),
  token_hash bytea not null unique check (octet_length(token_hash) = 32),
  token_version integer not null default 1 check (token_version >= 1),
  -- Option B: encrypted active `invite` token reference inside `vault.secrets`.
  -- Always NULL for revoked tokens and for `qr` tokens (QR uses HMAC derivation).
  vault_secret_id uuid,
  expires_at timestamptz,
  revoked_at timestamptz,
  revoked_by uuid references auth.users(id) on delete set null,
  revoke_reason text check (revoke_reason is null or char_length(revoke_reason) <= 300),
  replaced_by_id bigint references miras_private.invitation_tokens(id) on delete set null,
  last_used_at timestamptz,
  use_count integer not null default 0 check (use_count >= 0),
  issued_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint invitation_tokens_vault_purpose_chk check (
    vault_secret_id is null or token_purpose = 'invite'
  ),
  constraint invitation_tokens_vault_revoked_chk check (
    revoked_at is null or vault_secret_id is null
  )
);

create unique index if not exists invitation_tokens_active_unique_idx
  on miras_private.invitation_tokens (invitation_id, token_purpose)
  where revoked_at is null;

create index if not exists invitation_tokens_vault_secret_idx
  on miras_private.invitation_tokens (vault_secret_id)
  where vault_secret_id is not null;
create index if not exists invitation_tokens_invitation_purpose_idx
  on miras_private.invitation_tokens (invitation_id, token_purpose, token_version desc);
create index if not exists invitation_tokens_revoked_by_idx
  on miras_private.invitation_tokens (revoked_by) where revoked_by is not null;
create index if not exists invitation_tokens_replaced_by_idx
  on miras_private.invitation_tokens (replaced_by_id) where replaced_by_id is not null;
create index if not exists invitation_tokens_issued_by_idx
  on miras_private.invitation_tokens (issued_by) where issued_by is not null;

-- ----------------------------------------------------------------------------
-- 8. Check-ins (atomic single-use QR attendance ledger ONLY in this phase)
-- ----------------------------------------------------------------------------
create table if not exists miras_private.checkins (
  id bigint generated always as identity primary key,
  invitation_id bigint not null,
  event_id bigint not null references miras_private.events(id) on delete restrict,
  token_id bigint references miras_private.invitation_tokens(id) on delete set null,
  checkin_method text not null default 'qr'
    -- Current phase: QR check-in ONLY (no manual reference_code or override bypass)
    check (checkin_method = 'qr'),
  gate_label text check (gate_label is null or char_length(btrim(gate_label)) <= 80),
  device_label text check (device_label is null or char_length(btrim(device_label)) <= 120),
  notes text check (notes is null or char_length(notes) <= 300),
  checked_in_by uuid references auth.users(id) on delete set null,
  checked_in_at timestamptz not null default now(),

  constraint checkins_invitation_once_unique unique (invitation_id),
  constraint checkins_invitation_event_fkey
    foreign key (invitation_id, event_id)
    references miras_private.invitations(id, event_id)
    on delete restrict
);

create index if not exists checkins_event_time_idx
  on miras_private.checkins (event_id, checked_in_at desc);
create index if not exists checkins_token_id_idx
  on miras_private.checkins (token_id) where token_id is not null;
create index if not exists checkins_checked_in_by_idx
  on miras_private.checkins (checked_in_by) where checked_in_by is not null;

-- ----------------------------------------------------------------------------
-- 9. Audit logs (append-only operational trail — never stores raw tokens)
-- ----------------------------------------------------------------------------
create table if not exists miras_private.audit_logs (
  id bigint generated always as identity primary key,
  actor_user_id uuid references auth.users(id) on delete set null,
  actor_role text,
  event_id bigint references miras_private.events(id) on delete set null,
  entity_type text not null
    check (entity_type in ('event', 'agenda', 'invitation', 'token', 'checkin', 'admin_user', 'asset')),
  entity_id text not null,
  action text not null check (char_length(btrim(action)) between 2 and 80),
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists audit_logs_event_time_idx
  on miras_private.audit_logs (event_id, created_at desc);
create index if not exists audit_logs_entity_idx
  on miras_private.audit_logs (entity_type, entity_id, created_at desc);
create index if not exists audit_logs_actor_time_idx
  on miras_private.audit_logs (actor_user_id, created_at desc)
  where actor_user_id is not null;
