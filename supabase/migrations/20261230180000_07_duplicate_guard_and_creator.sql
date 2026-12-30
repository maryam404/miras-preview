-- ============================================================================
-- Migration 07 (release 1.01.1). Changes functions only: no table or row is touched.
--   1. admin_update_invitation refuses to replace a stored name or email unless
--      the caller passes p_confirm_replace => true.
--   2. admin_list_invitations returns the display name of whoever created each
--      invitation.
-- ============================================================================

-- The new parameter changes the signature, so the old function is dropped to
-- leave no version that replaces data without confirmation.
drop function public.admin_update_invitation(bigint, text, text, text, text, text, text, text, text, integer, text);

create function public.admin_update_invitation(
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
  p_admin_notes text default null,
  p_confirm_replace boolean default false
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

  -- A registered guest keeps the stored name and email until the sender confirms
  if not coalesce(p_confirm_replace, false) and (
    (nullif(btrim(p_full_name), '') is not null and btrim(p_full_name) is distinct from v_inv.full_name)
    or (p_email is not null and nullif(btrim(p_email), '') is distinct from v_inv.email)
  ) then
    return jsonb_build_object('ok', false, 'code', 'confirm_replace_required');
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

revoke all on function public.admin_update_invitation(bigint, text, text, text, text, text, text, text, text, integer, text, boolean) from public, anon, service_role;
grant execute on function public.admin_update_invitation(bigint, text, text, text, text, text, text, text, text, integer, text, boolean) to authenticated;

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
        'created_by_name', (
          select a.full_name from miras_private.admin_users a where a.user_id = i.created_by
        ),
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
