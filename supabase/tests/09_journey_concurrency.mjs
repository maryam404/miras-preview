#!/usr/bin/env node
// Test Suite 09: two guests or two tabs pressing at the same moment (migration 08).
// Run ONLY on a throwaway local database, as the last step: it commits its fixtures.
// Env: TEST_DATABASE_URL (local) and MIRAS_CONFIRM_LOCAL_TEST_DB=YES
import { spawn, spawnSync } from 'node:child_process';

const url = process.env.TEST_DATABASE_URL || '';
const target = URL.canParse(url) ? new URL(url) : null;
const local = target && ['localhost', '127.0.0.1', '[::1]'].includes(target.hostname)
  && ![...target.searchParams.keys()].some((k) => /^(host|hostaddr|service)$/i.test(k));
if (!local || process.env.MIRAS_CONFIRM_LOCAL_TEST_DB !== 'YES') {
  console.error('FAIL: a confirmed LOCAL test database is required. Refusing to run.');
  process.exit(1);
}

const args = ['-X', '-q', '-v', 'ON_ERROR_STOP=1', '-t', '-A', '-d', url];
const clean = (t) => String(t).split(url).join('***');
const run = (sql) => {
  const r = spawnSync('psql', args, { input: sql, encoding: 'utf8' });
  if (r.status !== 0) throw new Error(clean(r.stderr || r.error?.message));
  return r.stdout.trim();
};
const session = (sql) => new Promise((ok, no) => {
  const p = spawn('psql', args);
  let out = '', err = '';
  p.stdout.on('data', (d) => { out += d; });
  p.stderr.on('data', (d) => { err += d; });
  p.on('error', no);
  p.on('close', (c) => (c === 0 ? ok(out.trim()) : no(new Error(clean(err)))));
  p.stdin.end(sql);
});
const check = (ok, label) => {
  if (!ok) throw new Error(`FAIL: ${label}`);
  console.log(`PASS: ${label}`);
};

// A holds its transaction open for two seconds while B presses the same thing
const race = async (a, b) => {
  const held = session(`begin; set local role anon; select coalesce(r->>'code', r->>'duplicate', 'ok') from (select public.${a} r) x; select pg_sleep(2); commit;`);
  await new Promise((ok) => setTimeout(ok, 700));
  const started = Date.now();
  const second = await session(`set role anon; select coalesce(r->>'code', r->>'duplicate', 'ok') from (select public.${b} r) x;`);
  return { first: (await held).split('\n')[0], second, waited: Date.now() - started };
};

try {
  const [w1, w2, w3, t1, t2] = run(`
    create temp table f(n int, v text);
    update miras_private.events set sessions_registration_open = true where season_event_id = 9;
    insert into auth.users (id, email) values ('99999999-9999-4999-8999-999999999909', 's9-admin@example.invalid');
    insert into miras_private.admin_users (user_id, full_name, email, role, all_events_access)
      values ('99999999-9999-4999-8999-999999999909', 'S9 Admin', 's9-admin@example.invalid', 'super_admin', true);
    with w as (
      insert into miras_private.workshops (event_id, title, room, starts_at, ends_at, capacity)
      select e.id, x.title, 'Room', e.start_at + x.a, e.start_at + x.b, x.c from miras_private.events e,
        (values ('S9 last seat', interval '1 hour', interval '2 hours', 1), ('S9 overlap A', '3 hours', '4 hours', null), ('S9 overlap B', '3 hours', '4 hours', null)) x(title, a, b, c)
      where e.season_event_id = 9 returning id, title)
    insert into f select case title when 'S9 last seat' then 1 when 'S9 overlap A' then 2 else 3 end, id::text from w;
    insert into miras_private.workshop_questions (workshop_id, sort_order, prompt, options, correct_index)
      select v::bigint, 1, 'Q1', array['x', 'y'], 0 from f where n = 2;
    select set_config('request.jwt.claims', '{"sub":"99999999-9999-4999-8999-999999999909","role":"authenticated"}', false) \\g /dev/null
    insert into f select 3 + n, public.admin_create_invitation(e.id, 'S9 Guest ' || n, 'regular', '050000095' || n) ->> 'invite_token'
      from miras_private.events e, generate_series(1, 2) n where e.season_event_id = 9;
    select set_config('request.jwt.claims', '', false) \\g /dev/null
    select public.submit_public_rsvp(v, 'confirmed') from f where n > 3 \\g /dev/null
    select v from f order by n;`).split('\n');

  let r = await race(`register_public_workshop('${t1}', ${w1})`, `register_public_workshop('${t2}', ${w1})`);
  check(r.first === 'ok' && r.second === 'workshop_full' && r.waited > 500, 'two guests, one seat: one gets it, the other is refused');

  r = await race(`register_public_workshop('${t1}', ${w2})`, `register_public_workshop('${t1}', ${w3})`);
  check(r.first === 'ok' && r.second === 'time_conflict', 'one guest, two overlapping workshops from two tabs: one accepted');

  run(`insert into miras_private.checkins (invitation_id, event_id, token_id)
      select i.id, i.event_id, t.id from miras_private.invitations i join miras_private.invitation_tokens t
        on t.invitation_id = i.id and t.token_purpose = 'qr' and t.revoked_at is null where i.full_name like 'S9 Guest %';
    update miras_private.invitations set checked_in_at = now() where full_name like 'S9 Guest %';
    update miras_private.workshop_registrations set attended_at = now() where workshop_id = ${w2};
    update miras_private.events set evaluation_opens_at = now() - interval '1 minute' where season_event_id = 9;`);

  const test = `submit_public_workshop_test('${t1}', ${w2}, 'pre', '{0}')`;
  r = await race(test, test);
  check(r.first === 'ok' && r.second === 'true', 'same test sent twice together: second one is a duplicate');

  const stars = `submit_public_evaluation('${t2}', '{"organization":5,"content":5,"overall":5}')`;
  r = await race(stars, stars);
  check(r.first === 'ok' && r.second === 'true', 'same evaluation sent twice together: second one is a duplicate');
  check(run(`select (select count(*) from miras_private.workshop_tests) || '/' || (select count(*) from miras_private.evaluations)`) === '1/1', 'one stored test and one stored evaluation');
} catch (e) {
  console.error(clean(e.message));
  process.exitCode = 1;
}
