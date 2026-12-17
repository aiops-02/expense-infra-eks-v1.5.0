# D20: CPU-heavy work in a single-threaded server

**Owner:** expense

Five people sign up at the same moment. Each sign-up hashes the password with bcrypt (`bcryptjs`,
cost 10): pure JavaScript, on Node's **one** main thread. The hashes cannot run side by side, so
each sign-up waits for the others, even though the code `await`s the hash. No debug endpoint, no
fault injection: a normal route, through the ALB, like real users. Needs backend image `eks-1.2.1`
(the `password.hash` span); with `eks-1.2.0` the same time shows as a gap in the trace.

## Break

From the **workstation** (k6 is installed there; README "Load test"):

```bash
k6 run -e DOMAIN=$DOMAIN -e SCENARIO=signup-burst -e N=1 load/journey.js   # baseline: one sign-up alone
sleep 30
k6 run -e DOMAIN=$DOMAIN -e SCENARIO=signup-burst -e N=5 load/journey.js   # five at the same instant
```

Each run prints one line per sign-up: its duration (client), the backend's own time
(`Server-Timing app`) and its `X-Request-ID`:

```
signup 3/5: 201 in 938 ms (backend 829 ms) X-Request-ID 5f0c...
```

Two backend pods share the burst (the Service spreads the requests), so on the cluster each pod
hashes 2-3 at once, not 5.

## Watch

Measured numbers. Laptop: the eks-1.2.1 code with one backend process, a local MySQL 8.4 and k6
straight at the backend (three runs each). Cluster: fill in from your run (step 3 of the
acceptance list).

| Signal | Where | Expected |
| --- | --- | --- |
| `password.hash` alone vs in the burst | Explore -> Tempo, `{ name = "password.hash" }` (duration column) | laptop: N=1 **177-197 ms**; N=5 **600-920 ms each** (e.g. 919, 919, 920, 920, 920). Cluster: N=1 ___ ms; N=5 ___ ms each |
| the sign-up as the client sees it | k6 output lines, `signup_ms` | laptop: N=1 186-253 ms; N=5 **926-967 ms each**: the last hash to finish decides everyone's time |
| handler self time | the trace: `request handler - /api/auth/signup` | its bar is filled by `password.hash` + the INSERT + the SELECT: almost no self time. With `eks-1.2.0` the same bar had ~650 ms with no child span (seen live, trace `70b60ff1...`, 681 ms) |
| backend CPU, throttling | Platform / Pod health -> CPU throttled % | a short spike on the backend pods during the burst (each hash is ~100-200 ms of CPU) |
| backend p99 | Expense / Request journey -> Backend p99 by route (with exemplars) | `/api/auth/signup` jumps; an exemplar dot opens one of the burst's sign-up traces |
| latency heatmap | Expense / Panel types -> Latency distribution | a faint band at 500 ms-1 s next to the bright fast band of the other requests |
| MySQL | Expense / MySQL; alerts | flat: the INSERT and SELECT take a few ms. **No DB alert**: MySQL is fine |
| alerts | none expected | five slow sign-ups are not an outage |

## Explain

- **One thread.** Node runs JavaScript on one thread. `bcryptjs` computes the hash in JavaScript, in
  small slices so other callbacks get a turn: five hashes therefore advance together and all finish
  late (about 5 x the single time), instead of one after the other. `await` does not move the work to
  another thread; it only lets other code run between the slices. Every other request on that pod
  waits in the same queue while the burst runs.
- **The span shows the cause.** Auto-instrumentation only knows the libraries it was written for
  (http, express, mysql2 ...). Before `eks-1.2.1` bcrypt had no span: the time was "self time" of the
  request handler, a gap between the handler's start and its first mysql2 span. A gap in a trace is
  time nobody instrumented (see [How to investigate](../README.md#how-to-investigate), step 4, and the
  trace-reading slide of the course). Now `password.hash` fills the gap and names it, with
  `auth.hash.library` and `auth.hash.cost`.
- **Where to look first:** the span's duration grows with the number of sign-ups at the same time,
  not with the database. MySQL panels stay flat.

## Discuss (don't apply)

| Option | Effect | Cost |
| --- | --- | --- |
| native `bcrypt` package | hashes run on libuv's worker threads (4 by default), the main thread stays free | a native module in the image (build tools, per-platform binary) |
| more CPU or more replicas | more hashes at once in total | money; one pod still queues its own burst |
| lower cost factor (e.g. 9) | each hash half the time | weaker protection of stored passwords: a security trade-off, not a performance fix |
| rate-limit sign-ups | bursts can't pile up | legitimate users may be told to retry |

The cost factor is set in one place: `BCRYPT_COST` in `src/routes/auth.js` of the backend.

## Undo

Nothing to undo. The `k6-burst-*@lab.local` users stay in the `users` table (a few rows per run);
`drills/db/unseed.yaml` doesn't need to remove them.
