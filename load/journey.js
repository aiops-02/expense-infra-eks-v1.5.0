// k6: where does the time of one request go, as the CLIENT sees it? (drills T9, D12, D20)
//
// Run it twice and compare: from the workstation (inside AWS, next to the ALB) and from a laptop
// (a real internet path). The server's own time is the same in both; the difference is network.
//
//   k6 run -e DOMAIN=<domain> --summary-trend-stats "avg,p(50),p(95),p(99)" load/journey.js
//   k6 run -e DOMAIN=<domain> -e DURATION=30m load/journey.js      # longer: drills, dashboards, alerts
//
// Scenario journey (default): 5 VUs, ~1 request/s each, for DURATION (-e DURATION, default 3m; k6
// durations such as 90s, 30m, 1h). The VUs stay 5: setup() signs up one account per VU. Each VU gets its own
// k6-journey-*@lab.local account, then alternates GET /api/expenses and a valid POST /api/expenses.
// The accounts are made in setup(), one after the other, BEFORE the measured run starts: when each VU
// signed up in its first iteration, five sign-ups hit the backend at the same instant; their bcrypt
// hashes queue on Node's one JavaScript thread (drill D20), and the expense requests behind them
// waited too (seen live: p99 ~900 ms for the first minutes). Now every measured request is an
// expense request, and server_app_ms / server_db_ms / internet_and_alb_ms cover only those.
// Scenario signup-burst (drill D20): N VUs (default 5; 1 = the baseline) sign up ONCE each, all at the
// same instant, then stop. Prints each sign-up's duration and X-Request-ID:
//   k6 run -e DOMAIN=<domain> -e SCENARIO=signup-burst -e N=1 load/journey.js
//   k6 run -e DOMAIN=<domain> -e SCENARIO=signup-burst -e N=5 load/journey.js
// Scenario export (drill D12), from a LAPTOP through the ALB like a real user:
//   k6 run -e DOMAIN=<domain> -e SCENARIO=export [-e FORMAT=json] load/journey.js
// 1 VU, 2 minutes: signs in as drill-user@lab.local (drills/db/seed.yaml, lab password; override with
// -e DRILL_EMAIL / -e DRILL_PASSWORD) and downloads GET /api/expenses/export again and again: 50,000
// rows (the cap), ~4.2 MB as CSV (default), ~12 MB as JSON. One VU on purpose: each export is built
// in memory in a backend pod with a 256Mi limit.
//
// What the summary shows (k6 built-in trends, per phase of every request):
//   http_req_blocked         waiting for a free connection slot (+ DNS)
//   http_req_connecting      TCP connect            } network, client <-> ALB
//   http_req_tls_handshaking TLS handshake          }
//   http_req_sending         sending the request
//   http_req_waiting         first byte: ALB + nginx + backend + DB (+ one network round trip)
//   http_req_receiving       downloading the body (network: big responses, D12)
//   export_body_kb           size of each export body (scenario export only)
//   signup_ms                each sign-up's total time (scenario signup-burst only)
// And from the response header Server-Timing (backend image eks-1.2.0 and later):
//   server_app_ms            backend total (Server-Timing app)
//   server_db_ms             mysql2 client time (Server-Timing db)
//   server_dbwait_ms         pool wait (Server-Timing dbwait)
//   internet_and_alb_ms      http_req_waiting - server_app: everything outside the backend pod
// Compare AVERAGES between runs; p99(total) - p99(app) is NOT the p99 of anything (T9).
// No per-request ids are used as tags (one time series per id would explode k6's metrics).
import http from 'k6/http';
import { check, fail, sleep } from 'k6';
import exec from 'k6/execution';
import { Trend } from 'k6/metrics';

const BASE_URL = (__ENV.BASE_URL || (__ENV.DOMAIN ? `https://expense.${__ENV.DOMAIN}` : '')).replace(/\/$/, '');
const SCENARIO = __ENV.SCENARIO || 'journey';
if (!BASE_URL) {
  throw new Error('set DOMAIN (https://expense.<domain>) or BASE_URL');
}

// D20: how many sign-ups start at the same instant (1 = baseline)
const N = Number(__ENV.N || 5);
if (!Number.isInteger(N) || N < 1 || N > 20) throw new Error('N must be an integer from 1 to 20');

// Scenario journey: how long it runs (k6 duration: 90s, 30m, 1h30m). Default 3m.
const DURATION = __ENV.DURATION || '3m';
if (!/^(\d+(ms|s|m|h))+$/.test(DURATION)) throw new Error('DURATION must be a k6 duration such as 90s, 30m or 1h');

const scenarios = {
  // 5 VUs x ~1 request/s for DURATION (default 3m). Keep 5: setup() signs up one account per VU.
  journey: { executor: 'constant-vus', vus: 5, duration: DURATION },
  // D12: 1 VU downloading the drill user's export (~4.2 MB CSV / ~12 MB JSON), 2 minutes
  export: { executor: 'constant-vus', vus: 1, duration: '2m' },
  // D20: N VUs, one iteration each. k6 starts every VU of the scenario together: N simultaneous sign-ups.
  'signup-burst': { executor: 'per-vu-iterations', vus: N, iterations: 1, maxDuration: '1m' },
};
if (!scenarios[SCENARIO]) {
  throw new Error(`unknown SCENARIO "${SCENARIO}"; use one of ${Object.keys(scenarios).join(', ')}`);
}

export const options = {
  scenarios: { [SCENARIO]: scenarios[SCENARIO] },
  summaryTrendStats: ['avg', 'p(50)', 'p(95)', 'p(99)'],
  // The API's session is a cookie (expense_token, set by signup/signin; no Authorization header).
  // k6 empties every VU's cookie jar after each iteration by default: then every request after the
  // first iteration is a 401. Keep the jar: each VU signs up (or in) once and stays signed in.
  noCookiesReset: true,
};

const serverApp = new Trend('server_app_ms', true);
const serverDb = new Trend('server_db_ms', true);
const serverDbWait = new Trend('server_dbwait_ms', true);
const outside = new Trend('internet_and_alb_ms', true);
const exportBody = new Trend('export_body_kb');
const signupMs = new Trend('signup_ms', true);

const FORMAT = __ENV.FORMAT || 'csv';
if (!['csv', 'json'].includes(FORMAT)) throw new Error('FORMAT must be csv or json');
// The seed's user (drills/db/seed.yaml). Lab values, committed on purpose, for a throwaway user.
const DRILL_EMAIL = __ENV.DRILL_EMAIL || 'drill-user@lab.local';
const DRILL_PASSWORD = __ENV.DRILL_PASSWORD || 'DrillUser@12345';
let signedIn = false;

const JSON_HEADERS = { 'Content-Type': 'application/json' };
let categoryIds = null;

// Server-Timing: dbwait;dur=0.4;desc="pool wait", db;dur=3.1;desc="mysql (client)", app;dur=7.9;desc="backend total"
function serverTiming(res) {
  const header = res.headers['Server-Timing'] || '';
  const out = {};
  for (const part of header.split(',')) {
    const m = part.trim().match(/^([a-z]+);dur=([0-9.]+)/);
    if (m) out[m[1]] = parseFloat(m[2]);
  }
  return out;
}

function record(res) {
  const st = serverTiming(res);
  if (st.app === undefined) return; // no backend behind it (static file, error page)
  serverApp.add(st.app);
  if (st.db !== undefined) serverDb.add(st.db);
  if (st.dbwait !== undefined) serverDbWait.add(st.dbwait);
  outside.add(Math.max(0, res.timings.waiting - st.app));
}

// The backend's session cookie is Secure: over plain http (port-forward, local) store it again
// without Secure, or k6 would not send it back. Kept across iterations: options.noCookiesReset.
function keepSession(res) {
  const cookie = (res.cookies.expense_token || [])[0];
  if (!cookie) fail('signup/signin returned no expense_token cookie');
  http.cookieJar().set(BASE_URL, 'expense_token', cookie.value, { path: '/' });
}

// One new k6-journey-*@lab.local (or k6-burst-*) account; returns the response (cookie expense_token).
function signUpRequest(prefix, n) {
  const id = `${n}-${Date.now()}-${Math.floor(Math.random() * 1e6)}`;
  const secret = `k6-${Math.random().toString(36).slice(2)}-${Date.now()}`; // throwaway, never stored
  return http.post(
    `${BASE_URL}/api/auth/signup`,
    JSON.stringify({ email: `${prefix}-${id}@lab.local`, password: secret, displayName: `${prefix} ${n}` }),
    { headers: JSON_HEADERS, tags: { name: 'POST /api/auth/signup' } },
  );
}

// Runs once, before the scenario: one account per journey VU, one sign-up at a time (no queue on the
// backend's thread). Its requests are not in the Server-Timing trends (record() is never called here).
export function setup() {
  if (SCENARIO !== 'journey') return {};
  const sessions = [];
  for (let n = 1; n <= scenarios.journey.vus; n++) {
    const res = signUpRequest('k6-journey', n);
    if (!check(res, { 'signup 201': (r) => r.status === 201 })) fail(`signup failed: ${res.status} ${res.body}`);
    const cookie = (res.cookies.expense_token || [])[0];
    if (!cookie) fail('signup returned no expense_token cookie');
    sessions.push(cookie.value);
  }
  http.cookieJar().set(BASE_URL, 'expense_token', sessions[0], { path: '/' });
  const cats = http.get(`${BASE_URL}/api/categories`, { tags: { name: 'GET /api/categories' } });
  const categoryIds = (cats.json('items') || []).map((c) => c.id);
  if (categoryIds.length === 0) fail('no categories returned');
  return { sessions, categoryIds };
}

function journey(data) {
  if (categoryIds === null) {
    // this VU's account from setup(); kept across iterations (options.noCookiesReset)
    http.cookieJar().set(BASE_URL, 'expense_token', data.sessions[(exec.vu.idInTest - 1) % data.sessions.length], { path: '/' });
    categoryIds = data.categoryIds;
  }
  let res;
  if (exec.vu.iterationInScenario % 2 === 0) {
    res = http.get(`${BASE_URL}/api/expenses?page=1&limit=25`, { tags: { name: 'GET /api/expenses' } });
    check(res, { 'list 200': (r) => r.status === 200 });
  } else {
    const body = {
      amount: Math.round((10 + Math.random() * 490) * 100) / 100,
      categoryId: categoryIds[Math.floor(Math.random() * categoryIds.length)],
      expenseDate: new Date().toISOString().slice(0, 10),
      description: 'k6 journey',
    };
    res = http.post(`${BASE_URL}/api/expenses`, JSON.stringify(body), { headers: JSON_HEADERS, tags: { name: 'POST /api/expenses' } });
    check(res, { 'create 201': (r) => r.status === 201 });
  }
  record(res);
  // ~1 request per second per VU, whatever the request took
  sleep(Math.max(0, 1 - res.timings.duration / 1000));
}

function signInDrillUser() {
  const res = http.post(`${BASE_URL}/api/auth/signin`, JSON.stringify({ email: DRILL_EMAIL, password: DRILL_PASSWORD }), {
    headers: JSON_HEADERS,
    tags: { name: 'POST /api/auth/signin' },
  });
  if (!check(res, { 'signin 200': (r) => r.status === 200 })) {
    fail(`signin as ${DRILL_EMAIL} failed: ${res.status} (seeded? kubectl apply -f drills/db/seed.yaml)`);
  }
  keepSession(res);
  signedIn = true;
}

// D12: a big body, through the ALB. The server's time (~1-2 s for 50,001 rows) is the same from anywhere; the download
// (http_req_receiving) is what the user waits for.
function exportAll() {
  if (!signedIn) signInDrillUser();
  const res = http.get(`${BASE_URL}/api/expenses/export?format=${FORMAT}`, {
    tags: { name: 'GET /api/expenses/export' },
    timeout: '120s',
  });
  check(res, {
    'export 200': (r) => r.status === 200,
    'export has rows': (r) => (r.body || '').length > 1000,
  });
  if (res.body) exportBody.add(res.body.length / 1024);
  record(res);
  sleep(2);
}

// D20: one sign-up per VU, all VUs at once. The duration is the client's (through the ALB); the
// X-Request-ID finds the request in Loki and its trace (password.hash) in Tempo.
function signupBurst() {
  const res = signUpRequest('k6-burst', exec.vu.idInTest);
  check(res, { 'signup 201': (r) => r.status === 201 });
  signupMs.add(res.timings.duration);
  const app = serverTiming(res).app;
  console.log(
    `signup ${exec.vu.idInTest}/${N}: ${res.status} in ${res.timings.duration.toFixed(0)} ms` +
      ` (backend ${app === undefined ? '?' : app.toFixed(0)} ms) X-Request-ID ${res.headers['X-Request-Id'] || '-'}`,
  );
}

export default function (data) {
  if (SCENARIO === 'export') exportAll();
  else if (SCENARIO === 'signup-burst') signupBurst();
  else journey(data);
}
