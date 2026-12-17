// k6 load test for the expense app (k6 v2; image grafana/k6:2.4.0, monitoring/versions.md).
//
// In the cluster (k8s/expense/loadtest/k6-<profile>.yaml, generated from this file):
//   args: run -e BASE_URL=http://frontend.expense.svc.cluster.local -e PROFILE=<profile> /scripts/expense-load.js
//   (the frontend Service directly: no domain, no ALB)
// From a machine with k6, through the ALB:
//   k6 run -e DOMAIN=<domain> -e PROFILE=smoke monitoring/loadtest/expense-load.js
//
// BASE_URL: default https://expense.<DOMAIN> (env DOMAIN). One of the two must be set.
// PROFILE:  smoke | steady | spike | mixed   (default smoke)
//
// Each virtual user signs up once (its own k6-*@lab.local account: the auth
// cookie is Secure + HttpOnly and k6 keeps it per VU; over plain http the script
// puts it in the VU's cookie jar itself, see keepSession), then lists and creates
// expenses. Routes and payloads confirmed in expense-backend-v1 (src/routes):
//   POST /api/auth/signup  {email, password (8-72 chars), displayName (1-100)} -> 201 + cookie
//   GET  /api/categories                                    -> {month, items: [{id, ...}]}
//   GET  /api/expenses?page=1&limit=25                      -> {items, total, sum}
//   POST /api/expenses     {amount > 0, categoryId, expenseDate YYYY-MM-DD, description 1-255} -> 201
// All of these are "valid traffic" for the SLO rules (not unmatched, not /api/health).
import http from 'k6/http';
import { check, sleep, fail } from 'k6';
import exec from 'k6/execution';

const BASE_URL = (__ENV.BASE_URL || (__ENV.DOMAIN ? `https://expense.${__ENV.DOMAIN}` : '')).replace(/\/$/, '');
const PROFILE = __ENV.PROFILE || 'smoke';

if (!BASE_URL) {
  throw new Error('set BASE_URL (https://expense.<domain>) or DOMAIN');
}

const profiles = {
  smoke: { executor: 'constant-vus', vus: 1, duration: '1m' },
  steady: { executor: 'constant-vus', vus: 20, duration: '10m' },
  spike: {
    executor: 'ramping-vus',
    startVUs: 0,
    stages: [
      { duration: '1m', target: 100 },
      { duration: '3m', target: 100 },
      { duration: '1m', target: 0 },
    ],
  },
  // ~10 % invalid payloads: 400s next to 2xx, so panels show 4xx is not 5xx
  // (and the availability SLI ignores them: bad = 5xx only).
  mixed: { executor: 'constant-vus', vus: 30, duration: '10m' },
};

if (!profiles[PROFILE]) {
  throw new Error(`unknown PROFILE "${PROFILE}"; use one of ${Object.keys(profiles).join(', ')}`);
}

export const options = {
  scenarios: { [PROFILE]: profiles[PROFILE] },
  thresholds: {
    // Only "expected" responses count, so the deliberate 400s of `mixed` don't fail the run.
    'http_req_failed{expected_response:true}': ['rate<0.01'],
    // Same threshold as the latency SLO (99 % under 500 ms).
    http_req_duration: ['p(99)<500'],
  },
};

const JSON_HEADERS = { headers: { 'Content-Type': 'application/json' } };
const INVALID_SHARE = PROFILE === 'mixed' ? 0.1 : 0;

// Per-VU state (module scope is per VU in k6).
let categoryIds = null;

// The backend always marks its session cookie Secure (COOKIE_SECURE defaults to true).
// k6, like a browser, never sends a Secure cookie over plain http, so in the cluster
// (http://frontend...) every request after signup would be 401. Store the same cookie
// again without Secure for BASE_URL. Over https this changes nothing.
function keepSession(res) {
  const cookie = (res.cookies.expense_token || [])[0];
  if (!cookie) fail('signup returned no expense_token cookie');
  http.cookieJar().set(BASE_URL, 'expense_token', cookie.value, { path: '/' });
}

function signUp() {
  const id = `${exec.vu.idInTest}-${Date.now()}-${Math.floor(Math.random() * 1e6)}`;
  // Throwaway account: random secret, used once (the session cookie is kept), never stored.
  const secret = `k6-${Math.random().toString(36).slice(2)}-${Date.now()}`; // 8-72 chars
  const res = http.post(
    `${BASE_URL}/api/auth/signup`,
    JSON.stringify({ email: `k6-${id}@lab.local`, password: secret, displayName: `k6 ${exec.vu.idInTest}` }),
    { ...JSON_HEADERS, tags: { name: 'POST /api/auth/signup' } },
  );
  if (!check(res, { 'signup 201': (r) => r.status === 201 })) {
    fail(`signup failed: ${res.status} ${res.body}`);
  }
  keepSession(res);

  const cats = http.get(`${BASE_URL}/api/categories`, { tags: { name: 'GET /api/categories' } });
  check(cats, { 'categories 200': (r) => r.status === 200 });
  categoryIds = (cats.json('items') || []).map((c) => c.id);
  if (categoryIds.length === 0) fail('no categories returned (were the migrations applied?)');
}

function today() {
  return new Date().toISOString().slice(0, 10);
}

function randomExpense() {
  return {
    amount: Math.round((10 + Math.random() * 4990) * 100) / 100,
    categoryId: categoryIds[Math.floor(Math.random() * categoryIds.length)],
    expenseDate: today(),
    description: `k6 ${PROFILE} load`,
  };
}

export default function () {
  if (categoryIds === null) signUp();

  const list = http.get(`${BASE_URL}/api/expenses?page=1&limit=25`, { tags: { name: 'GET /api/expenses' } });
  check(list, { 'list 200': (r) => r.status === 200 });

  if (Math.random() < INVALID_SHARE) {
    // Invalid on purpose: negative amount and a bad date -> 400.
    const bad = http.post(
      `${BASE_URL}/api/expenses`,
      JSON.stringify({ ...randomExpense(), amount: -5, expenseDate: '2026-13-45' }),
      {
        ...JSON_HEADERS,
        tags: { name: 'POST /api/expenses (invalid)' },
        responseCallback: http.expectedStatuses(400),
      },
    );
    check(bad, { 'invalid payload 400': (r) => r.status === 400 });
  } else {
    const created = http.post(`${BASE_URL}/api/expenses`, JSON.stringify(randomExpense()), {
      ...JSON_HEADERS,
      tags: { name: 'POST /api/expenses' },
    });
    check(created, { 'create 201': (r) => r.status === 201 });
  }

  sleep(0.5 + Math.random());
}
