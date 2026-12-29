#!/usr/bin/env node
/**
 * Test Suite 03 (v3): Executable Two-Device Concurrent Check-in Test
 * ---------------------------------------------------------------------------
 * Run ONLY against a throwaway/local isolated PostgreSQL/Supabase database
 * that already has the 5 migrations applied and the Vault HMAC secret created.
 * NEVER run this against production or the published Supabase project.
 *
 * Requires:
 *   - Node.js (no npm packages needed)
 *   - `psql` available in PATH
 *   - Env TEST_DATABASE_URL          = local isolated test DB connection string
 *   - Env MIRAS_CONFIRM_LOCAL_TEST_DB = YES  (explicit safety acknowledgement)
 *
 * What it proves:
 *   Session A and Session B are two real concurrent DB sessions (two simulated
 *   reception devices with two different checkin_staff users). A verifies the
 *   same QR token, holds the transaction open (row lock on invitations), then
 *   B scans the same QR while A is still uncommitted. PostgreSQL must:
 *     - Return `checked_in` to exactly ONE session and persist exactly ONE row
 *       in `miras_private.checkins`.
 *     - Make the other session wait on the row lock, then return
 *       `already_checked_in` WITHOUT inserting a second row.
 *     - Log BOTH `checkin_qr_verified` and `checkin_qr_duplicate_blocked`.
 *
 * The runner commits temporary fixtures (needed for true concurrency) and
 * removes them in a `finally` cleanup block (temporarily disabling the
 * append-only audit trigger inside the isolated test DB only).
 */

import { spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';

const dbUrl = process.env.TEST_DATABASE_URL;
const confirmed = process.env.MIRAS_CONFIRM_LOCAL_TEST_DB;

function fail(message) {
  console.error(`FAIL: ${message}`);
  process.exitCode = 1;
}

if (!dbUrl) {
  fail('TEST_DATABASE_URL is not set. Provide the LOCAL isolated test database URL in the environment (never commit it).');
  process.exit(1);
}
if (confirmed !== 'YES') {
  fail('Set MIRAS_CONFIRM_LOCAL_TEST_DB=YES to confirm this is an ISOLATED LOCAL TEST database (never production).');
  process.exit(1);
}

function redact(text) {
  let out = String(text ?? '');
  if (dbUrl) out = out.split(dbUrl).join('***');
  out = out.replace(/postgres(?:ql)?:\/\/[^\s"']+/gi, 'postgresql://***');
  return out;
}

/**
 * Reject any non-local database target BEFORE spawning psql.
 * Only loopback hosts are accepted, and libpq keyword/query overrides that
 * could redirect the connection to another host/service are forbidden.
 */
function assertLocalDatabaseUrl(value) {
  let parsed;
  try {
    parsed = new URL(value);
  } catch {
    throw new Error('TEST_DATABASE_URL is not a valid PostgreSQL URL. Refusing to run.');
  }
  if (parsed.protocol !== 'postgres:' && parsed.protocol !== 'postgresql:') {
    throw new Error('TEST_DATABASE_URL must use postgres:// or postgresql://. Refusing to run.');
  }
  const host = parsed.hostname.replace(/^\[|\]$/g, '').toLowerCase();
  if (!['localhost', '127.0.0.1', '::1'].includes(host)) {
    throw new Error(`TEST_DATABASE_URL host "${host || '<empty>'}" is not local. Only localhost, 127.0.0.1, or ::1 are allowed; refusing to connect.`);
  }
  for (const key of parsed.searchParams.keys()) {
    const normalizedKey = key.toLowerCase();
    if (normalizedKey === 'host' || normalizedKey === 'hostaddr' || normalizedKey === 'service') {
      throw new Error(`TEST_DATABASE_URL must not override host/service via query parameter "${key}". Refusing to run.`);
    }
  }
  return parsed;
}

assertLocalDatabaseUrl(dbUrl);

const psqlArgs = ['-X', '-q', '-v', 'ON_ERROR_STOP=1', '-t', '-A', '-d', dbUrl];

const versionCheck = spawnSync('psql', ['--version'], { encoding: 'utf8' });
if (versionCheck.error || versionCheck.status !== 0) {
  fail(`psql CLI is unavailable: ${redact(versionCheck.error?.message ?? versionCheck.stderr)}`);
  process.exit(1);
}

function sqlLit(value) {
  return `'${String(value).replace(/'/g, "''")}'`;
}

function runPsqlSync(sql, label) {
  const res = spawnSync('psql', psqlArgs, {
    input: sql,
    encoding: 'utf8',
    env: process.env,
    maxBuffer: 20 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`${label}: failed to start psql (${redact(res.error.message)})`);
  }
  if (res.status !== 0) {
    throw new Error(`${label}: psql exited ${res.status}: ${redact(res.stderr || res.stdout)}`);
  }
  return { stdout: res.stdout ?? '', stderr: res.stderr ?? '' };
}

function startPsqlAsync(sql, label, onStdout) {
  const child = spawn('psql', psqlArgs, {
    env: process.env,
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  let stdout = '';
  let stderr = '';
  let settled = false;

  const promise = new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try { child.kill(); } catch {}
      reject(new Error(`${label}: timed out waiting for psql`));
    }, 60000);

    child.on('error', (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(new Error(`${label}: failed to start psql (${redact(err.message)})`));
    });

    child.stdout.on('data', (chunk) => {
      const text = chunk.toString('utf8');
      stdout += text;
      if (onStdout) onStdout(stdout, text);
    });

    child.stderr.on('data', (chunk) => {
      stderr += chunk.toString('utf8');
    });

    child.on('close', (code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (code === 0) {
        resolve({ stdout, stderr });
      } else {
        reject(new Error(`${label}: psql exited ${code}: ${redact(stderr || stdout)}`));
      }
    });

    child.stdin.end(sql);
  });

  return promise;
}

function extractJson(stdout) {
  const lines = stdout
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.startsWith('{'));
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    try {
      return JSON.parse(lines[i]);
    } catch {
      // keep searching (psql may emit other JSON-like lines)
    }
  }
  throw new Error('Expected a JSON result line from psql but found none');
}

function expect(condition, label) {
  if (condition !== true) {
    throw new Error(`FAIL: ${label}`);
  }
  console.log(`PASS: ${label}`);
}

function requireIntId(value, label) {
  if (!/^[0-9]+$/.test(String(value))) throw new Error(`Invalid ${label} returned by fixture setup`);
  return String(value);
}

function requireUuid(value, label) {
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(value))) {
    throw new Error(`Invalid ${label} returned by fixture setup`);
  }
  return String(value);
}

const suffix = `${Date.now().toString(36)}${process.pid.toString(36)}${randomBytes(3).toString('hex')}`;
let fixture = null;
let mainError = null;

try {
  console.log('Running two-session concurrency check-in test on the isolated test database...');

  const setupSql = `
begin;
create temp table fixture(key text primary key, val text) on commit drop;

do $setup$
declare
  v_suffix text := ${sqlLit(suffix)};
  v_staff_a uuid := gen_random_uuid();
  v_staff_b uuid := gen_random_uuid();
  v_event_id bigint;
  v_inv_id bigint;
  v_invite text;
  v_rsvp jsonb;
  v_qr text;
begin
  insert into auth.users (id, email) values
    (v_staff_a, 'concurrency-a-' || v_suffix || '@example.invalid'),
    (v_staff_b, 'concurrency-b-' || v_suffix || '@example.invalid');

  insert into miras_private.admin_users (
    user_id, full_name, email, role, all_events_access, is_active
  ) values
    (v_staff_a, 'Concurrency Staff A', 'concurrency-a-' || v_suffix || '@example.invalid', 'checkin_staff', true, true),
    (v_staff_b, 'Concurrency Staff B', 'concurrency-b-' || v_suffix || '@example.invalid', 'checkin_staff', true, true);

  insert into miras_private.events (
    slug, title, start_at, end_at, rsvp_deadline_at,
    checkin_opens_at, checkin_closes_at, status
  ) values (
    'concurrency-' || v_suffix,
    'فعالية اختبار التزامن',
    now() - interval '10 minutes',
    now() + interval '2 hours',
    now() + interval '1 hour',
    now() - interval '1 hour',
    now() + interval '3 hours',
    'published'
  ) returning id into v_event_id;

  insert into miras_private.invitations (
    event_id, reference_code, full_name, guest_category
  ) values (
    v_event_id,
    miras_private.next_reference_code(v_event_id),
    'ضيف اختبار التزامن',
    'regular'
  ) returning id into v_inv_id;

  select f.raw_invite_token into v_invite
  from miras_private.issue_invite_token_internal(
    v_inv_id,
    now() + interval '1 day',
    'concurrency_test_fixture'
  ) f;

  v_rsvp := public.submit_public_rsvp(v_invite, 'confirmed', null, 0);
  if (v_rsvp ->> 'ok') is distinct from 'true' then
    raise exception 'Fixture RSVP confirmation failed: %', coalesce(v_rsvp::text, '<NULL>');
  end if;

  v_qr := v_rsvp ->> 'qr_payload';
  if v_qr is null or char_length(v_qr) < 20 then
    raise exception 'Fixture QR token missing';
  end if;

  insert into pg_temp.fixture(key, val) values
    ('event_id', v_event_id::text),
    ('invitation_id', v_inv_id::text),
    ('qr_token', v_qr),
    ('staff_a', v_staff_a::text),
    ('staff_b', v_staff_b::text),
    ('suffix', v_suffix);
end;
$setup$;

select jsonb_object_agg(key, val) from pg_temp.fixture;
commit;
`;

  const setupRes = runPsqlSync(setupSql, 'Fixture setup');
  fixture = extractJson(setupRes.stdout);

  const eventId = requireIntId(fixture.event_id, 'event_id');
  const invitationId = requireIntId(fixture.invitation_id, 'invitation_id');
  const qrToken = String(fixture.qr_token ?? '');
  const staffA = requireUuid(fixture.staff_a, 'staff_a');
  const staffB = requireUuid(fixture.staff_b, 'staff_b');
  if (qrToken.length < 20) throw new Error('Fixture QR token is invalid');

  const sessionASql = `
begin;
select (set_config('request.jwt.claims', jsonb_build_object(
  'sub', ${sqlLit(staffA)}::uuid,
  'role', 'authenticated',
  'is_anonymous', false
)::text, true) is not null);
set local role authenticated;
select public.verify_and_checkin_qr(
  ${sqlLit(qrToken)},
  ${eventId}::bigint,
  'gate-A',
  'device-A'
);
-- Hold the invitation row lock so Session B MUST overlap and wait on it
select pg_sleep(3);
commit;
`;

  const sessionBSql = `
begin;
select (set_config('request.jwt.claims', jsonb_build_object(
  'sub', ${sqlLit(staffB)}::uuid,
  'role', 'authenticated',
  'is_anonymous', false
)::text, true) is not null);
set local role authenticated;
select public.verify_and_checkin_qr(
  ${sqlLit(qrToken)},
  ${eventId}::bigint,
  'gate-B',
  'device-B'
);
commit;
`;

  // Start Session A; as soon as it has emitted the verify JSON result (and is
  // therefore inside its open transaction / sleeping before COMMIT), start B.
  let bPromise = null;
  let bError = null;
  let bStartedAt = 0;

  const aPromise = startPsqlAsync(sessionASql, 'Session A', (fullStdout) => {
    if (!bPromise && fullStdout.includes('{')) {
      bStartedAt = Date.now();
      bPromise = startPsqlAsync(sessionBSql, 'Session B').catch((err) => {
        bError = err;
        return null;
      });
    }
  });

  let aResult;
  let aFinishedAt;
  try {
    aResult = await aPromise;
    aFinishedAt = Date.now();
  } catch (aErr) {
    if (bPromise) {
      try { await bPromise; } catch { /* already captured in bError */ }
    }
    throw aErr;
  }
  if (!bPromise) {
    throw new Error('Session A finished before Session B could be started concurrently');
  }

  const bResult = await bPromise;
  const bFinishedAt = Date.now();
  if (bError) throw bError;
  if (!bResult) throw new Error('Session B produced no result');

  const aJson = extractJson(aResult.stdout);
  const bJson = extractJson(bResult.stdout);

  expect(aJson.ok === true, 'Session A returned ok=true');
  expect(aJson.code === 'checked_in', 'Session A code=checked_in');
  expect(bJson.ok === false, 'Session B returned ok=false');
  expect(bJson.code === 'already_checked_in', 'Session B code=already_checked_in');

  const bElapsedMs = bFinishedAt - bStartedAt;
  console.log(`INFO: Session B elapsed ${bElapsedMs} ms (started while A was uncommitted; A finished at ${new Date(aFinishedAt).toISOString()}, B at ${new Date(bFinishedAt).toISOString()})`);
  expect(bElapsedMs >= 250, 'Session B waited on Session A row lock (blocked then resolved)');

  const verifySql = `
select jsonb_build_object(
  'checkin_count', (
    select count(*) from miras_private.checkins where invitation_id = ${invitationId}::bigint
  ),
  'checked_in_at_present', (
    select checked_in_at is not null from miras_private.invitations where id = ${invitationId}::bigint
  ),
  'gate_label', (
    select gate_label from miras_private.checkins where invitation_id = ${invitationId}::bigint
  ),
  'device_label', (
    select device_label from miras_private.checkins where invitation_id = ${invitationId}::bigint
  ),
  'verified_audit_count', (
    select count(*) from miras_private.audit_logs
    where event_id = ${eventId}::bigint
      and entity_id = ${sqlLit(invitationId)}
      and action = 'checkin_qr_verified'
  ),
  'duplicate_audit_count', (
    select count(*) from miras_private.audit_logs
    where event_id = ${eventId}::bigint
      and entity_id = ${sqlLit(invitationId)}
      and action = 'checkin_qr_duplicate_blocked'
  )
);
`;
  const verifyRes = runPsqlSync(verifySql, 'Post-concurrency verification');
  const verify = extractJson(verifyRes.stdout);

  expect(Number(verify.checkin_count) === 1, 'exactly ONE check-in row persisted');
  expect(verify.checked_in_at_present === true, 'invitations.checked_in_at is set');
  expect(verify.gate_label === 'gate-A', 'persisted gate belongs to winning Session A');
  expect(verify.device_label === 'device-A', 'persisted device belongs to winning Session A');
  expect(Number(verify.verified_audit_count) === 1, 'exactly ONE checkin_qr_verified audit row');
  expect(Number(verify.duplicate_audit_count) === 1, 'exactly ONE checkin_qr_duplicate_blocked audit row');

  console.log('PASS: Two-session concurrent check-in test completed successfully.');
} catch (err) {
  mainError = err;
  fail(err instanceof Error ? err.message : String(err));
} finally {
  if (fixture) {
    try {
      const eventId = requireIntId(fixture.event_id, 'event_id');
      const invitationId = requireIntId(fixture.invitation_id, 'invitation_id');
      const staffA = requireUuid(fixture.staff_a, 'staff_a');
      const staffB = requireUuid(fixture.staff_b, 'staff_b');

      // Cleanup is transactional: if any statement fails, ROLLBACK restores the
      // audit trigger and leaves state untouched. Local isolated test DB only.
      const cleanupSql = `
begin;
alter table miras_private.audit_logs disable trigger audit_logs_immutable_trig;
delete from miras_private.audit_logs
 where event_id = ${eventId}::bigint
   and entity_id = ${sqlLit(invitationId)};
alter table miras_private.audit_logs enable trigger audit_logs_immutable_trig;

delete from miras_private.checkins where invitation_id = ${invitationId}::bigint;
delete from miras_private.invitation_tokens where invitation_id = ${invitationId}::bigint;
delete from vault.secrets s
 where s.name ~ ('^miras_invite_${invitationId}_v[0-9]+$');
delete from miras_private.invitations where id = ${invitationId}::bigint;
delete from miras_private.events where id = ${eventId}::bigint;
delete from miras_private.admin_users
 where user_id in (${sqlLit(staffA)}::uuid, ${sqlLit(staffB)}::uuid);
delete from auth.users
 where id in (${sqlLit(staffA)}::uuid, ${sqlLit(staffB)}::uuid);
commit;
`;
      runPsqlSync(cleanupSql, 'Cleanup');
      console.log('INFO: Temporary concurrency fixtures removed successfully.');
    } catch (cleanupErr) {
      fail(`Cleanup failed: ${cleanupErr instanceof Error ? cleanupErr.message : String(cleanupErr)}`);
    }
  }
}

if (mainError) {
  process.exit(1);
}
