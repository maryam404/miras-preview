-- ============================================================================
-- Test Suite 02: Tokens, Separation, Revocation, Reissue, Vault Cleanup & Cancel Guard (v3)
-- Run ONLY on an isolated local PostgreSQL / Supabase instance!
-- DO NOT run against the production project database.
--
-- v3 notes:
--   - All assertions are NULL-safe (`IS DISTINCT FROM`) — NULL can never pass.
--   - Verifies ACTUAL deletion of secrets from `vault.secrets` after reissue
--     and cancellation (not just `vault_secret_id IS NULL` on tokens).
--   - Verifies cancelling a checked-in invitation is blocked (RPC + DB trigger).
--   - Uses a separate non-checked-in invitation for cancellation tests.
-- ============================================================================

begin;

create or replace function pg_temp.assert_true(p_condition boolean, p_label text)
returns void
language plpgsql
as $$
begin
  if p_condition is distinct from true then
    raise exception 'FAIL: %', p_label;
  end if;
  raise notice 'PASS: %', p_label;
end;
$$;

create or replace function pg_temp.assert_eq(p_actual text, p_expected text, p_label text)
returns void
language plpgsql
as $$
begin
  if p_actual is distinct from p_expected then
    raise exception 'FAIL: % (expected=%, actual=%)',
      p_label, coalesce(p_expected, '<NULL>'), coalesce(p_actual, '<NULL>');
  end if;
  raise notice 'PASS: %', p_label;
end;
$$;

create or replace function pg_temp.set_auth(
  p_role text,
  p_uid uuid default null,
  p_is_anonymous boolean default false
)
returns void
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object(
    'sub', p_uid, 'role', p_role, 'is_anonymous', p_is_anonymous
  )::text, true);
  if p_role = 'anon' then
    set local role anon;
  elsif p_role = 'authenticated' then
    set local role authenticated;
  else
    reset role;
  end if;
end;
$$;

do $$
declare
  v_super_id uuid := gen_random_uuid();
  v_staff_id uuid := gen_random_uuid();
  v_event_id bigint;
  v_evt_res jsonb;
  v_res_a jsonb;
  v_res_b jsonb;
  v_inv_a_id bigint;
  v_inv_b_id bigint;
  v_tok_a text;
  v_tok_b text;
  v_tok_a_new text;
  v_tok_b_new text;
  v_rsvp jsonb;
  v_qr_a text;
  v_qr_a_new text;
  v_reveal jsonb;
  v_preview jsonb;
  v_checkin jsonb;
  v_cancel jsonb;
  v_ref_10000 text;
  v_vault_count integer;
  v_a_secret_old uuid;
  v_a_secret_new uuid;
  v_b_secret_old uuid;
  v_b_secret_new uuid;
  v_audit_has_token boolean;
  v_trigger_blocked boolean;
  v_inv_status text;
  v_row_count integer;
begin
  -- Bootstrap Vault HMAC secret ONLY inside this rolled-back local test transaction
  if not exists (select 1 from vault.secrets where name = 'miras_qr_hmac_secret') then
    perform vault.create_secret(
      encode(extensions.gen_random_bytes(32), 'hex'),
      'miras_qr_hmac_secret',
      'Test HMAC secret'
    );
  end if;

  insert into auth.users (id, email) values
    (v_super_id, 'super-tok@example.invalid'),
    (v_staff_id, 'staff-tok@example.invalid');

  insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access, is_active) values
    (v_super_id, 'Super Tok', 'super-tok@example.invalid', 'super_admin', true, true),
    (v_staff_id, 'Staff Tok', 'staff-tok@example.invalid', 'checkin_staff', true, true);

  -- Create & publish a test event open right now
  perform pg_temp.set_auth('authenticated', v_super_id);
  v_evt_res := public.admin_create_event(
    p_slug => 'test-tokens-v3',
    p_title => 'فعالية اختبار الرموز',
    p_start_at => now() - interval '30 minutes',
    p_end_at => now() + interval '2 hours',
    p_event_type => 'لقاء',
    p_execution_mode => 'حضوري',
    p_timezone => 'Asia/Riyadh',
    p_venue_name => 'قاعة الاختبار',
    p_rsvp_deadline_at => now() + interval '1 hour',
    p_checkin_opens_at => now() - interval '1 hour',
    p_checkin_closes_at => now() + interval '3 hours',
    p_capacity => 100,
    p_status => 'published'
  );
  reset role;
  perform pg_temp.assert_eq(v_evt_res ->> 'ok', 'true', 'test event created');
  v_event_id := (v_evt_res ->> 'event_id')::bigint;
  perform pg_temp.assert_true(v_event_id is not null, 'test event id returned');

  -- Test A: Create invitations with ONLY name + category
  perform pg_temp.set_auth('authenticated', v_super_id);
  v_res_a := public.admin_create_invitation(v_event_id, 'ضيفة أ', 'vip');
  v_res_b := public.admin_create_invitation(v_event_id, 'ضيفة ب', 'regular');
  reset role;

  perform pg_temp.assert_eq(v_res_a ->> 'ok', 'true', 'invitation A created with minimal fields');
  perform pg_temp.assert_eq(v_res_b ->> 'ok', 'true', 'invitation B created with minimal fields');
  v_inv_a_id := (v_res_a ->> 'invitation_id')::bigint;
  v_inv_b_id := (v_res_b ->> 'invitation_id')::bigint;
  v_tok_a := v_res_a ->> 'invite_token';
  v_tok_b := v_res_b ->> 'invite_token';
  perform pg_temp.assert_true(
    v_tok_a is not null and v_tok_b is not null and v_tok_a <> v_tok_b,
    'invite tokens valid and distinct'
  );

  -- Test B: reference_code past 4 digits MUST NOT truncate (10000 stays 10000)
  perform setval('miras_private.invitation_ref_seq', 10000, false);
  v_ref_10000 := miras_private.next_reference_code(v_event_id);
  perform pg_temp.assert_true(
    v_ref_10000 like '%-10000',
    'reference_code preserved 5 digits (not truncated)'
  );

  -- Test C: Option B reveal returns active original token & logs audit WITHOUT token
  perform pg_temp.set_auth('authenticated', v_super_id);
  v_reveal := public.admin_reveal_invitation_link(v_inv_a_id);
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'true', 'reveal invitation A succeeded');
  perform pg_temp.assert_eq(v_reveal ->> 'invite_token', v_tok_a,
    'reveal returned original active token');

  select exists (
    select 1 from miras_private.audit_logs
    where entity_id = v_inv_a_id::text
      and action = 'invite_link_revealed'
      and metadata::text like '%' || v_tok_a || '%'
  ) into v_audit_has_token;
  perform pg_temp.assert_true(v_audit_has_token is false,
    'raw token NOT present in audit_logs');

  -- Test D: Guest A confirms RSVP -> receives independent QR token
  perform pg_temp.set_auth('anon', null);
  v_rsvp := public.submit_public_rsvp(v_tok_a, 'confirmed', 'سأحضر بإذن الله', 0);
  reset role;
  perform pg_temp.assert_eq(v_rsvp ->> 'ok', 'true', 'guest A RSVP confirmed');
  v_qr_a := v_rsvp ->> 'qr_payload';
  perform pg_temp.assert_true(
    v_qr_a is not null and v_qr_a <> v_tok_a,
    'QR token returned and distinct from invite token'
  );

  -- Guest isolation + token separation
  perform pg_temp.set_auth('anon', null);
  v_reveal := public.get_public_invitation(v_tok_a);
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'true', 'guest A invitation readable with A token');
  perform pg_temp.assert_eq(v_reveal -> 'invitation' ->> 'full_name', 'ضيفة أ',
    'guest isolation returned guest A data');

  perform pg_temp.set_auth('anon', null);
  v_reveal := public.get_public_invitation(v_qr_a);
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'false', 'QR token rejected by get_public_invitation');
  perform pg_temp.assert_eq(v_reveal ->> 'code', 'invalid_token',
    'QR token rejection code is invalid_token');

  -- Test E: invite token CANNOT check in; preview never marks checked in
  perform pg_temp.set_auth('authenticated', v_staff_id);
  v_checkin := public.verify_and_checkin_qr(v_tok_a, v_event_id, 'بوابة 1');
  reset role;
  perform pg_temp.assert_eq(v_checkin ->> 'ok', 'false', 'invite token proof rejected at gate');
  perform pg_temp.assert_eq(v_checkin ->> 'code', 'invalid_token',
    'invite token gate code is invalid_token');

  perform pg_temp.set_auth('authenticated', v_staff_id);
  v_preview := public.preview_qr_ticket(v_qr_a, v_event_id);
  reset role;
  perform pg_temp.assert_eq(v_preview ->> 'ok', 'false', 'preview ok=false');
  perform pg_temp.assert_eq(v_preview ->> 'preview_only', 'true', 'preview_only=true');
  perform pg_temp.assert_eq(v_preview ->> 'eligible_for_checkin', 'true', 'preview eligible=true');
  perform pg_temp.assert_eq(v_preview ->> 'checked_in', 'false', 'preview checked_in=false');
  perform pg_temp.assert_eq(v_preview ->> 'requires_atomic_checkin', 'true',
    'preview requires_atomic_checkin=true');

  -- Test F: Reissue leaked link revokes old invite + old QR and ACTUALLY purges old Vault secret
  select t.vault_secret_id into v_a_secret_old
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'invite' and t.revoked_at is null;

  select count(*) into v_vault_count from vault.secrets s where s.id = v_a_secret_old;
  perform pg_temp.assert_true(v_vault_count = 1, 'Vault secret exists before reissue');

  perform pg_temp.set_auth('authenticated', v_super_id);
  v_reveal := public.admin_reissue_invitation_link(v_inv_a_id, 'leaked_link');
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'true', 'reissue invitation A succeeded');
  v_tok_a_new := v_reveal ->> 'invite_token';
  perform pg_temp.assert_true(
    v_tok_a_new is not null and v_tok_a_new <> v_tok_a,
    'reissue returned a new distinct invite token'
  );

  select count(*) into v_vault_count from vault.secrets s where s.id = v_a_secret_old;
  perform pg_temp.assert_true(v_vault_count = 0, 'old Vault secret row physically deleted after reissue');

  select t.vault_secret_id into v_a_secret_new
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_a_id and t.token_purpose = 'invite' and t.revoked_at is null;
  perform pg_temp.assert_true(
    v_a_secret_new is not null and v_a_secret_new <> v_a_secret_old,
    'active Vault secret rotated on reissue'
  );

  select count(*) into v_vault_count from vault.secrets s
  where s.name ~ ('^miras_invite_' || v_inv_a_id::text || '_v[0-9]+$');
  perform pg_temp.assert_eq(v_vault_count::text, '1',
    'exactly ONE Vault secret remains for invitation A after reissue');

  select count(*) into v_vault_count from vault.secrets s where s.id = v_a_secret_new;
  perform pg_temp.assert_true(v_vault_count = 1,
    'new active Vault secret exists after reissue');

  perform pg_temp.set_auth('anon', null);
  v_reveal := public.get_public_invitation(v_tok_a);
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'false', 'old revoked invite link rejected');
  perform pg_temp.assert_eq(v_reveal ->> 'code', 'token_revoked',
    'old invite link code is token_revoked');

  perform pg_temp.set_auth('anon', null);
  v_qr_a_new := public.get_public_invitation(v_tok_a_new) -> 'invitation' ->> 'qr_payload';
  reset role;
  perform pg_temp.assert_true(
    v_qr_a_new is not null and v_qr_a_new <> v_qr_a,
    'QR rotated on leaked link reissue'
  );

  perform pg_temp.set_auth('authenticated', v_staff_id);
  v_checkin := public.verify_and_checkin_qr(v_qr_a, v_event_id, 'بوابة 1');
  reset role;
  perform pg_temp.assert_eq(v_checkin ->> 'code', 'token_revoked',
    'old QR rejected after link reissue');

  perform pg_temp.set_auth('authenticated', v_staff_id);
  v_checkin := public.verify_and_checkin_qr(v_qr_a_new, v_event_id, 'بوابة 1', 'جهاز 1');
  reset role;
  perform pg_temp.assert_eq(v_checkin ->> 'ok', 'true', 'new QR check-in succeeded');
  perform pg_temp.assert_eq(v_checkin ->> 'code', 'checked_in', 'new QR code is checked_in');

  perform pg_temp.set_auth('authenticated', v_staff_id);
  v_checkin := public.verify_and_checkin_qr(v_qr_a_new, v_event_id, 'بوابة 2', 'جهاز 2');
  reset role;
  perform pg_temp.assert_eq(v_checkin ->> 'ok', 'false', 'duplicate QR scan rejected');
  perform pg_temp.assert_eq(v_checkin ->> 'code', 'already_checked_in',
    'duplicate QR scan code is already_checked_in');

  -- Test G: Cannot cancel an invitation after check-in (RPC + DB trigger)
  perform pg_temp.set_auth('authenticated', v_super_id);
  v_cancel := public.admin_cancel_invitation(v_inv_a_id, 'after_checkin');
  reset role;
  perform pg_temp.assert_eq(v_cancel ->> 'ok', 'false', 'cancel after check-in returned ok=false');
  perform pg_temp.assert_eq(v_cancel ->> 'code', 'cannot_cancel_checked_in_invitation',
    'cancel after check-in code is cannot_cancel_checked_in_invitation');

  select invitation_status into v_inv_status
  from miras_private.invitations where id = v_inv_a_id;
  perform pg_temp.assert_eq(v_inv_status, 'active',
    'checked-in invitation remains active after cancel attempt');
  select count(*) into v_row_count
  from miras_private.checkins where invitation_id = v_inv_a_id;
  perform pg_temp.assert_eq(v_row_count::text, '1',
    'checked-in invitation still has exactly one check-in row');

  -- Direct table update must also be blocked by the DB trigger
  reset role;
  v_trigger_blocked := false;
  begin
    update miras_private.invitations
       set invitation_status = 'cancelled', cancelled_at = now()
     where id = v_inv_a_id;
  exception when others then
    if sqlerrm like '%Cannot cancel an invitation after check-in%' then
      v_trigger_blocked := true;
    else
      raise;
    end if;
  end;
  perform pg_temp.assert_true(v_trigger_blocked is true,
    'DB trigger blocks direct cancellation after check-in');
  select invitation_status into v_inv_status
  from miras_private.invitations where id = v_inv_a_id;
  perform pg_temp.assert_eq(v_inv_status, 'active',
    'invitation remains active after blocked direct UPDATE');

  -- Test H: Reissue then cancel a NON-checked-in invitation purges Vault secrets physically
  select t.vault_secret_id into v_b_secret_old
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_b_id and t.token_purpose = 'invite' and t.revoked_at is null;
  select count(*) into v_vault_count from vault.secrets s where s.id = v_b_secret_old;
  perform pg_temp.assert_true(v_vault_count = 1, 'Vault secret exists for invitation B before reissue');

  perform pg_temp.set_auth('authenticated', v_super_id);
  v_reveal := public.admin_reissue_invitation_link(v_inv_b_id, 'rotate_b');
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'true', 'reissue invitation B succeeded');
  v_tok_b_new := v_reveal ->> 'invite_token';
  perform pg_temp.assert_true(
    v_tok_b_new is not null and v_tok_b_new <> v_tok_b,
    'invitation B received a new invite token'
  );

  select count(*) into v_vault_count from vault.secrets s where s.id = v_b_secret_old;
  perform pg_temp.assert_true(v_vault_count = 0,
    'old Vault secret row deleted after invitation B reissue');

  select t.vault_secret_id into v_b_secret_new
  from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_b_id and t.token_purpose = 'invite' and t.revoked_at is null;
  select count(*) into v_vault_count from vault.secrets s
  where s.name ~ ('^miras_invite_' || v_inv_b_id::text || '_v[0-9]+$');
  perform pg_temp.assert_eq(v_vault_count::text, '1',
    'exactly ONE Vault secret exists for invitation B after reissue');

  perform pg_temp.set_auth('authenticated', v_super_id);
  v_cancel := public.admin_cancel_invitation(v_inv_b_id, 'test_cancel');
  reset role;
  perform pg_temp.assert_eq(v_cancel ->> 'ok', 'true', 'cancel invitation B succeeded');

  select count(*) into v_vault_count from vault.secrets s where s.id = v_b_secret_new;
  perform pg_temp.assert_true(v_vault_count = 0,
    'Vault secret row of cancelled invitation B physically deleted');

  select count(*) into v_vault_count from vault.secrets s
  where s.name ~ ('^miras_invite_' || v_inv_b_id::text || '_v[0-9]+$');
  perform pg_temp.assert_eq(v_vault_count::text, '0',
    'no Vault secrets remain for cancelled invitation B');

  select count(*) into v_vault_count from miras_private.invitation_tokens t
  where t.invitation_id = v_inv_b_id and t.vault_secret_id is not null;
  perform pg_temp.assert_eq(v_vault_count::text, '0',
    'no token references a Vault secret after cancellation');

  -- Cancelled invitation B is inaccessible via invite token & reveal
  perform pg_temp.set_auth('anon', null);
  v_reveal := public.get_public_invitation(v_tok_b_new);
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'false', 'cancelled invitation link rejected');
  perform pg_temp.assert_eq(v_reveal ->> 'code', 'invitation_cancelled',
    'cancelled invitation link code is invitation_cancelled');

  perform pg_temp.set_auth('authenticated', v_super_id);
  v_reveal := public.admin_reveal_invitation_link(v_inv_b_id);
  reset role;
  perform pg_temp.assert_eq(v_reveal ->> 'ok', 'false', 'reveal cancelled invitation rejected');
  perform pg_temp.assert_eq(v_reveal ->> 'code', 'invitation_cancelled',
    'reveal cancelled invitation code is invitation_cancelled');

  -- Idempotent second cancel keeps zero Vault secrets
  perform pg_temp.set_auth('authenticated', v_super_id);
  v_cancel := public.admin_cancel_invitation(v_inv_b_id, 'again');
  reset role;
  perform pg_temp.assert_eq(v_cancel ->> 'ok', 'true', 'second cancel is idempotent');
  perform pg_temp.assert_eq(v_cancel ->> 'already_cancelled', 'true',
    'second cancel returns already_cancelled=true');
  select count(*) into v_vault_count from vault.secrets s
  where s.name ~ ('^miras_invite_' || v_inv_b_id::text || '_v[0-9]+$');
  perform pg_temp.assert_eq(v_vault_count::text, '0',
    'no Vault secrets reappear after idempotent cancel');
end;
$$;

rollback;
