# AIOps agent: usage and maintenance (v1.5.0)

The AIOps agent runs in namespace `monitoring`. Alertmanager sends it every alert. It works like this:

1. It waits **2 minutes** so that related alerts collect into one incident.
2. It posts `🔴 [INC-…] OPENED — investigating` to Slack.
3. It investigates **read-only**, using metrics, logs, traces, Kubernetes objects and events, Grafana dashboards, CloudWatch ALB metrics, the GitHub repos and past incidents.
4. It posts an RCA summary to Slack and writes the full Markdown RCA to its disk. **You** copy the RCA files out with `scripts/get-incidents.sh` and commit them to the **incidents repo** yourself (manual for now; §2.3). The agent can also commit them itself (§5.8).
5. It watches the incident for **1 hour**. A new alert in that hour gets a follow-up investigation in the context of the incident.

The model is **Claude Sonnet 5.5 on Amazon Bedrock**, called through the Global cross-region inference profile `global.anthropic.claude-sonnet-5-5` (endpoint `bedrock-runtime`, `bedrock_api = "runtime"`). See §6 for why not `bedrock-mantle`.

The agent never changes anything. Every remediation in an RCA is a suggestion with a command, its risk, and how to verify it.

- **Design:** [`docs/aiops-agent-spec.md`](aiops-agent-spec.md), the build spec with notes where the build differs.
- **Code:** [`agent/`](../agent/).
- **Manifests:** [`k8s/platform/aiops-agent/`](../k8s/platform/aiops-agent/).
- **Terraform:** [`terraform/aiops-agent.tf`](../terraform/aiops-agent.tf).

---

## 1. What it can and cannot do (access table)

| System | Access | How it is enforced |
| --- | --- | --- |
| Kubernetes API | **read**: get/list/watch on pods, pods/log, events, nodes, workloads, services, endpointslices, PVCs, HPAs, PDBs, network policies, metrics, Prometheus Operator objects, TargetGroupBindings, leases. ConfigMaps only in `expense` and `monitoring` | ClusterRole `aiops-agent-read` and Roles `aiops-agent-configmaps` ([`rbac.yaml`](../k8s/platform/aiops-agent/rbac.yaml)). **No** Secrets, exec, attach, port-forward, proxy, tokens, impersonate, or any write verb |
| Prometheus, Alertmanager, Loki, Tempo | **read**: HTTP GET query endpoints | the tool code only issues GETs (`agent/src/aiops_agent/tools/`); NetworkPolicy egress |
| Grafana | **read**: service account `aiops-agent`, role **Viewer**; only `/api/search`, `/api/dashboards/uid/…`, `/api/datasources`, `/api/annotations` | Grafana RBAC plus an endpoint allowlist in `tools/grafana.py` |
| AWS | **read**: CloudWatch `GetMetricData`/`ListMetrics`/`DescribeAlarms`; ELB `Describe*` (target health). **Write:** `bedrock:InvokeModel` / `InvokeModelWithResponseStream` only: on the inference profile `bedrock_model_id` (and `bedrock_fallback_model_id` if set), and on the foundation model behind it only when called through that profile | IAM role `expense-eks-aiops-agent` via EKS Pod Identity, no access keys ([`aiops-agent.tf`](../terraform/aiops-agent.tf)) |
| GitHub app/infra repos | **read**: files, commits, code search in `github_read_repos` | repo allowlist in code; optional read-only token |
| GitHub `expense-incidents` | **read** (past incidents, anonymous: the repo is public). **No write** while `github_incidents_token` is empty (the default: you commit by hand). With the token: commits to `incidents/**.md`, `index.md`, `index.json` on `main` | fine-grained token with Contents read/write on that repo only; path prefix enforced in `sinks/incidents_repo.py` |
| Slack | **write**: with a bot token (`slack_bot_token`): post, edit its own messages, upload files (`chat:write`, `files:write`), only in channels the bot was invited to. Without it: POST to one incoming webhook (`slack_webhook_aiops`) | the bot is in one channel; the webhook URL can only post to its channel |
| Its own PVC | **write**: SQLite state at `/data` | read-only root filesystem, non-root, all capabilities dropped |

The write paths are Slack, Bedrock inference and its PVC; the incidents repo is a fourth only if you give it the token (§5.8). There are no others, by design.

**Prompt injection:** log lines, repo files and old RCAs are untrusted. The prompt says to treat them as data, and the agent has no write tools. The worst case is a misleading RCA, and every RCA lists its evidence queries so a human can check them.

**Redaction:** tokens, keys, passwords, JWTs, Slack webhook URLs and (by default) e-mail addresses are replaced before any text goes to Bedrock, Slack or GitHub (`redact.py`). The incidents repo is **public**, so keep redaction on.

---

## 2. One-time setup

### 2.1 Bedrock model access (AWS account admin, once)

1. Open the Bedrock console in **us-east-1**, then **Model access**: <https://console.aws.amazon.com/bedrock/home#/modelaccess>.
2. Request access to **Claude Sonnet 5.5** (`anthropic.claude-sonnet-5-5`). It is **not** on Bedrock's open list, so its access criteria apply and approval can take time.
3. Optional: to use the refusal fallback, also enable **Claude Sonnet 5** (`anthropic.claude-sonnet-5`, open to all Bedrock customers) and set `bedrock_fallback_model_id = "anthropic.claude-sonnet-5"`. It is **off** by default, because only Sonnet 5.5 is enabled in this account.

The agent's IAM role cannot request model access; that is an admin action on purpose. Until access is granted:
- `/readyz` returns 503 with `model not found/enabled` or `access denied`.
- The alert **AIOpsBedrockNotReady** fires.
- Alerts are still received and stored. Investigations fail with an `⚠️ INVESTIGATION FAILED` message.

### 2.2 Slack

**Required:** the **incoming webhook** of the existing alert channel, as `slack_webhook_aiops` in `terraform.tfvars`. It may be the same URL as `slack_webhook_platform` / `slack_webhook_expense`.

**Recommended: one thread per incident (a Slack bot).** With only the webhook, every agent message is a separate channel message (an incoming webhook cannot reply in a thread or edit). With a bot token:
- the agent posts the incident's **root message within seconds** of the first alert (`🔴 OPENED — investigating`, with the alerts);
- everything else is a **reply in that thread**: "investigating", new firing/resolved alerts (batched), the RCA, follow-ups, splits, CLOSED;
- the root message is **edited** to show the state (`🔴 OPENED` → `🧭 RCA — <title>` → `✅ CLOSED`), so the channel shows one line per incident;
- at CLOSED the final **`INC-….md` is uploaded to the thread**: download it and commit it to the incidents repo as is;
- a split incident gets its own thread; the old thread says where it went.

Set up the bot once (about 5 minutes):
1. <https://api.slack.com/apps> → **Create New App** → **From scratch** → name `aiops-agent`, pick the workspace.
2. **OAuth & Permissions** → **Bot Token Scopes** → add **`chat:write`** and **`files:write`**. Nothing else (no `chat:write.public`: the bot can then post only where it was invited).
3. **Install to Workspace** → copy the **Bot User OAuth Token** (`xoxb-…`).
4. In the alert channel: `/invite @aiops-agent`.
5. Channel ID: click the channel name → **About** → at the bottom, **Channel ID** (`C…`).
6. In `terraform.tfvars`, then `terraform apply` (the token goes into the agent's Secret, the ID into its env):
   ```hcl
   slack_bot_token  = "xoxb-..."
   slack_channel_id = "C0123456789"
   ```

Each student who runs the lab creates their own app in their own workspace. Without the bot everything still works, as separate channel messages.

Alertmanager's own Slack notifications (`#expense-alerts`, `#platform-alerts`) are separate and unchanged.

### 2.3 The incidents repo `aiops-02/expense-incidents` (public)

**For now you commit the RCAs by hand.** The agent writes every incident file (and `index.json`, `index.md`) on its PVC under `/data/incidents-repo/`, in the same layout as the repo. Slack messages name the file instead of linking to GitHub.

A starter copy is prepared locally at `C:\devops\aiops-02\expense-incidents` (README, TEMPLATE, empty index), already committed. Push it once:

```bash
cd C:/devops/aiops-02/expense-incidents
# create the EMPTY public repo aiops-02/expense-incidents on github.com first (no README, no license)
git remote add origin https://github.com/aiops-02/expense-incidents.git
git push -u origin main
```

Then protect `main`: **Settings → Branches → Add rule → `main`**: block force pushes and deletions.

After an incident (or whenever you like), copy the agent's files and commit them:

```bash
cd C:/devops/aiops-02/expense-infra-eks-v1.5.0
scripts/get-incidents.sh                 # kubectl exec + tar into ../expense-incidents (or pass a folder)
cd ../expense-incidents
git status && git add -A && git commit -m "incidents: $(date -u +%F)" && git push
```

Create the GitHub repo **`aiops-02/expense-incidents` as public**: the agent then reads it anonymously, and with no write token it cannot change it.

How the agent uses the two copies (`incidents_search`, `incidents_get`):
- **the GitHub repo wins.** For any incident it has, the agent reads your reviewed, corrected version;
- its own copy on the PVC covers incidents you have not pushed yet, so past incidents help even before you commit.

`get-incidents.sh` protects your corrections:
- it copies **new** incident files only. A file already committed in `expense-incidents` is kept (`kept …`), so re-running it never overwrites what you fixed. Use `--update` to take the agent's version again;
- it merges `index.json` (your entries stay, new incidents are added) and rebuilds `index.md`.

Workflow per incident: wait for **CLOSED** in Slack, run `scripts/get-incidents.sh`, correct the RCA Markdown if the agent got something wrong (and the matching `title`/`root_cause` in `index.json`, which is what search reads), then commit and push. Delete files you do not want to keep (e.g. failed investigations) before `git add`. The PVC copy is lost if the PVC is deleted (§5.7).

### 2.4 GitHub tokens (fine-grained personal access tokens)

Create them at **GitHub → Settings → Developer settings → Fine-grained tokens → Generate new token**. Set the resource owner to `aiops-02` and an expiry date (for example 90 days).

| tfvars variable | Repository access | Permissions | Required? |
| --- | --- | --- | --- |
| `github_incidents_token` | **Only** `expense-incidents` | Contents: **Read and write** (Metadata: read is added automatically) | **no, not used for now** (you commit by hand). Only if the agent should commit itself (§5.8) |
| `github_read_token` | `expense-infra-eks-v1.5.0`, `expense-backend-v1`, `expense-frontend-v1`, `expense-mysql-v1`, `expense-incidents` | Contents: **Read-only** | optional: the repos are public. Without it the agent reads anonymously (60 requests/hour, no code search). Recommended once you run drills often |

You need neither token to start. If you add the write token later, keep the two tokens separate: a fine-grained token's permissions apply to every repo it covers, so one token with write access would also be able to write to the app repos.

### 2.5 Build and push the image (Docker Hub)

```bash
cd C:/devops/aiops-02/expense-infra-eks-v1.5.0
docker login                                   # the joindevops (or your) Docker Hub account
scripts/build-agent.sh joindevops/expense-aiops-agent:1.1.0 --push   # checks git pull + version, then builds and pushes
```

The image must be **public** on Docker Hub, because the nodes have no pull secret. If you use your own account, set `aiops_agent_image` in `terraform.tfvars`. GitHub Actions (`.github/workflows/agent.yml`) runs the tests and a build check on every push, but never pushes an image.

### 2.6 `terraform.tfvars`

```hcl
slack_webhook_aiops = "https://hooks.slack.com/services/..."   # the existing alert channel (the only required new value)
# github_read_token  = "github_pat_..."                         # optional, read-only
# github_incidents_token = ""                                   # empty = you commit RCAs by hand (default)
# aiops_agent_image    = "joindevops/expense-aiops-agent:1.1.0"
```

All AIOps variables, with defaults, are in [`terraform/variables.tf`](../terraform/variables.tf) (section "AIOps agent") and commented in `terraform.tfvars.example`.

### 2.7 Apply over the running v1.4.0 stack

The stack names are fixed, so v1.5.0 **takes over** the v1.4.0 stack's state. The state has already been copied into `expense-infra-eks-v1.5.0/terraform/`; it is git-ignored and must never be committed.

1. **From now on, run Terraform only in the v1.5.0 folder.** Applying from the v1.4.0 folder again would fight over the same resources.
2. Before you run Terraform here, check that the v1.4.0 state wasn't changed after the copy:
   ```bash
   cd C:/devops/aiops-02
   cmp expense-infra-eks-v1.4.0/terraform/terraform.tfstate expense-infra-eks-v1.5.0/terraform/terraform.tfstate && echo same
   ```
   If they differ, copy it again.

```bash
cd C:/devops/aiops-02/expense-infra-eks-v1.5.0/terraform
terraform init           # adds the grafana and random providers
terraform plan           # review: see "What the plan changes" below
terraform apply
terraform plan           # must say: No changes
```

**What the plan changes:**
- **vpc-cni add-on:** gets `enableNetworkPolicy = "true"`. This is an in-place add-on update and the aws-node pods roll. Pod networking keeps working.
- **New:** the IAM role and Pod Identity association, the random token, the Grafana service account and token, Secret `aiops-agent`, and the RBAC, Deployment, Service, PVC, NetworkPolicy, ServiceMonitor and PrometheusRule objects.
- **Changed:** `alertmanager-secrets` gets a new key, and `helm_release.kps` gets the new receiver and route. Alertmanager reloads; Prometheus and Grafana are untouched.
- **Changed:** the platform dashboards get a new ConfigMap `dash-aiops-agent`.

The Grafana service account is created through `https://grafana.<domain>`, so this machine's IP must be in `admin_cidrs`. That is the default: the IP is detected on every plan.

---

## 3. Verify

```bash
# from the laptop (admin credentials, kubectl configured)
aws eks update-kubeconfig --region us-east-1 --name expense-eks
kubectl -n monitoring get pods -l app.kubernetes.io/name=aiops-agent
kubectl -n monitoring logs deploy/aiops-agent | grep "bedrock self-test"    # "ok": true
scripts/check-aiops-rbac.sh                 # read-only proof: Kubernetes can-i + IAM simulation + Access Analyzer
```

From the workstation, `scripts/check.sh --live` also runs:
- the routing tests, where every alert except Watchdog lists `aiops-agent`;
- the agent's readiness;
- the Kubernetes half of the RBAC proof.

**Quick test without breaking anything:** `scripts/replay-alert.sh agent/tests/fixtures/mysql-down.json`.

The test opens a real incident (Slack messages, a Bedrock call, a file on the PVC). The RCA should say that MySQL looks healthy: the alert is fake, and finding that out is the correct answer.

**Real end-to-end test:** drill **08-mysql-down**.

```bash
kubectl -n expense scale statefulset mysql --replicas=0      # drills/08-mysql-down.md
```

Expected result:
- **~2 min 15 s:** one `🔴 [INC-…] OPENED` message, not one per alert.
- **~5-10 min:** `🧭 [INC-…] RCA — …`, naming MySQL scaled to 0 as the root cause and `BackendCannotReachMySQL`, the 5xx alerts and the probe alerts as effects.
- **On the agent's PVC:** `incidents/YYYY/MM/INC-…md` and an updated `index.md`. `scripts/get-incidents.sh` copies them into `../expense-incidents` for you to commit.
- **After you undo the drill (`--replicas=1`):** the resolved alerts appear in the timeline. 60 minutes after the RCA the incident is closed: `✅ CLOSED`, or `⚠️ CLOSED — still firing` if something still fires.

| # | Drill | Expected |
| --- | --- | --- |
| E1 | `drills/08-mysql-down.md` | as above |
| E2 | `drills/01-crashloop.yaml` | the RCA cites the previous container's logs and events, and names the crash reason |
| E3 | `drills/03-oomkilled.yaml`, then within the hour `drills/11-cpu-throttled.yaml` | the second alert is `FOLLOW-UP 1` of the same incident, or is split into a new incident; the message says which and why |
| E4 | `drills/db/D01-too-many-connections.md` | the RCA uses MySQL metrics, backend `db_errors_total` and LogQL with `err_code` |
| E5 | `drills/traces/T5-db-server-slow.md` | the RCA uses Tempo traces (mysql2 span durations) |
| E6 | E1 again, a day later | the RCA lists the first incident under "Related incidents" |
| E7 | `kubectl -n monitoring delete pod -l app.kubernetes.io/name=aiops-agent` during the first 2 minutes | the incident continues after the restart; no second `OPENED` |
| E8 | `kubectl -n monitoring scale deploy aiops-agent --replicas=0` | `AIOpsAgentDown` and `AIOpsWebhookFailing` reach #platform-alerts; normal alerts still arrive; scale back to 1 |

---

## 4. Using it day to day

### 4.1 The incident lifecycle

```text
first firing alert ─► COLLECTING (120 s from the first alert; more alerts join)
                      ─► INVESTIGATING   Slack: 🔴 OPENED — investigating
                      ─► MONITORING      Slack: 🧭 RCA — <title>  (+ the .md in expense-incidents)
                           new alert ──► FOLLOW_UP_COLLECTING (120 s) ─► follow-up investigation
                           │             Slack: 🔁 FOLLOW-UP N  (watch resets to 60 min, capped at 6 h after opening)
                           │             unrelated (confidence ≥ 0.7)? → split into a NEW incident
                           ▼
                         60 min without a new alert ─► CLOSED   Slack: ✅ CLOSED  or  ⚠️ CLOSED — still firing
```

- Re-sends from Alertmanager are deduplicated by alert fingerprint and start time. An alert that fires again (a new start time) counts as new.
- Resolved notifications never start an investigation. They are recorded in the timeline.
- Alerts that arrive *during* an investigation are queued, and start one follow-up as soon as the RCA is posted.
- At most 2 investigations run at once.
- Alerts named `AIOps*` (the agent's own health) never open incidents.
- If an investigation fails (Bedrock error, refusal, limits), Slack gets `⚠️ INVESTIGATION FAILED — <reason>`. The incident stays open, and the next alert retries the full investigation.

### 4.2 Reading an RCA

The RCA file has these sections:
- the front matter: id, status, severity, category, alerts, services, confidence, model;
- summary, impact, timeline and alerts;
- root cause and contributing factors;
- the **evidence**: each claim with its exact query and a Grafana Explore link;
- **suggested remediation (not executed)**: commands with risk and verify steps;
- prevention, **confidence and what was not checked**, related incidents;
- follow-ups, then closure.

The format is rendered by code from structured JSON, so it is the same every time and the agent can read old incidents back.

**Confidence:**
- `high`: two or more signals agree and the obvious alternatives were ruled out.
- `low`: a best guess, often because a limit was hit. In that case the Slack message says *limit reached*.

### 4.3 Where to look when something seems off

| Question | Where |
| --- | --- |
| Did the agent get the alert? | `kubectl -n monitoring logs deploy/aiops-agent \| grep incident`; Grafana dashboard **Platform / AIOps agent** ("Alerts received") |
| Is Alertmanager delivering? | `alertmanager_notifications_failed_total{integration="webhook"}`; alert `AIOpsWebhookFailing` |
| Why was a tool call slow or failing? | the dashboard ("Tool calls by tool and result") and the agent's JSON logs in Loki: `{namespace="monitoring", app="aiops-agent"}` |
| What did the investigation cost? | `aiops_bedrock_tokens_total{type}`; the cache hit ratio panel |
| Current incident state | `kubectl -n monitoring exec deploy/aiops-agent -- python -c "import sqlite3;print(sqlite3.connect('/data/aiops.sqlite3').execute('select id,state,status,watch_until from incidents order by opened_at desc limit 5').fetchall())"` |

---

## 5. Maintenance

### 5.1 Change settings

Every setting is a Terraform variable. Change it in `terraform.tfvars`, then run `terraform apply`. A changed setting is an env var, so the pod rolls; active incidents survive in SQLite. Secrets are files the agent re-reads on use, so a rotated token takes effect within about a minute, with no restart.

| Want | Variable |
| --- | --- |
| Turn the agent off (back to v1.4.0 routing) | `enable_aiops_agent = false` |
| Longer or shorter collection window | `aiops_group_wait_seconds` (30-600) |
| Longer or shorter watch after the RCA | `aiops_watch_minutes` (10-240), `aiops_max_incident_hours` |
| Deeper or cheaper investigations | `aiops_effort` (`low` / `medium` / `high`) |
| Daily cost ceiling | `aiops_daily_token_budget` (tokens per UTC day) |
| Allow e-mails through redaction | `aiops_redact_emails = false` (not recommended: the incidents repo is public) |
| More repos to read | `github_read_repos` (and give the read token access to them) |

### 5.2 Change the model

```hcl
bedrock_api               = "runtime"                              # runtime (default) | mantle
bedrock_model_id          = "global.anthropic.claude-sonnet-5-5"   # Global profile; us.anthropic.… = Geo (US)
bedrock_fallback_model_id = "global.anthropic.claude-sonnet-5"     # optional refusal fallback; "" = none
```

With `mantle`, use plain IDs (`anthropic.claude-sonnet-5-5`); the model must offer **In-Region** routing in your region (the console's model page, "Inference routing"). The IAM policy follows these variables: it allows exactly these model IDs (runtime: the profile ARNs, plus the foundation models only through them; mantle: the `bedrock-mantle:Model` condition). Test a model from your laptop first: `aws bedrock-runtime converse --region us-east-1 --model-id global.anthropic.claude-sonnet-5-5 --messages '[{"role":"user","content":[{"text":"ok?"}]}]'`. Before switching, enable model access for the new model (§2.1). If you move to an older model family, check the API rules first. The agent relies on these Sonnet 5.5 behaviours:
- adaptive thinking, with no `budget_tokens`;
- `effort`;
- structured outputs;
- the Anthropic Messages request shape (the SDK's Bedrock clients send it on both routes).

The model rules the code follows are documented at the top of `agent/src/aiops_agent/investigator.py`.

### 5.3 Rotate secrets

| Secret | How |
| --- | --- |
| GitHub tokens, if used (expire!) | create a new fine-grained token, put it in `terraform.tfvars`, run `terraform apply` (the agent picks it up within about a minute), then delete the old token on GitHub. If a token expires, `AIOpsSlackOrGitHubErrors` fires (commits fail) |
| Slack webhook | new URL in `slack_webhook_aiops`, then `terraform apply` |
| Alertmanager → agent bearer token | `terraform apply -replace='random_password.aiops_webhook[0]'`. Both the Alertmanager secret and the agent's Secret get the new value in the same apply |
| Grafana token | `terraform apply -replace='grafana_service_account_token.aiops_agent[0]'` |
| AWS | nothing to rotate: Pod Identity hands out short-lived credentials |

### 5.4 Change the code

```bash
cd agent
python -m venv .venv && . .venv/Scripts/activate      # Windows Git Bash; Linux: .venv/bin/activate
pip install -e ".[test]"
pytest -q && ruff check src tests                      # also part of scripts/check.sh (section 9)
```

Then bump the version in `pyproject.toml` and `aiops_agent/__init__.py`, build and push a **new tag** (§2.5), set `aiops_agent_image` to it, run `terraform apply`, and add a line to `CHANGELOG.md`.

| You want to… | Edit |
| --- | --- |
| Change how the agent investigates (method, rules, names it should know) | `agent/src/aiops_agent/prompts/system.md`. Keep it static (no dates or per-incident text), or prompt caching stops working |
| Add a read-only tool | a new function and `Tool(...)` in `agent/src/aiops_agent/tools/<backend>.py`, listed in `tools/__init__.py`, with a test in `tests/test_tools_and_sinks.py`. It must be a GET or Describe only. If it needs new Kubernetes kinds or AWS actions, add **read** verbs only to `rbac.yaml` or `aiops-agent.tf`, plus a line in `scripts/check-aiops-rbac.sh` |
| Change the RCA fields | `RCA_SCHEMA` / `FOLLOWUP_SCHEMA` and `render_markdown` in `rca.py`, and `prompts/rca_template.md`; copy the template into the incidents repo's `TEMPLATE.md` |
| Change the Slack messages | `correlator.py` (`_post_opened`, `_post_rca`, `_follow_up`, `_close`, `_fail`) |
| Redact one more pattern | `redact.py`, with a test line in `tests/test_webhook_and_redact.py` |

**Rules to keep when editing `investigator.py`** (Sonnet 5.5 returns 400 errors or misbehaves otherwise):
- Never edit earlier messages; the history is append-only.
- No `tool_choice` of `any` or `tool`.
- No `temperature`, `top_p` or `top_k`.
- No `thinking: disabled` and no `budget_tokens`.
- Truncate tool results *before* appending them.

The unit tests check each of these rules.

### 5.5 Upgrade dependencies

The Python packages are pinned exactly in `agent/pyproject.toml`; `monitoring/versions.md` says when they were checked.
1. Bump them in a branch.
2. Run the tests.
3. Build a new image tag.

The Anthropic SDK (`anthropic[bedrock]`) provides `AnthropicBedrockMantle` and the refusal fallback middleware. After an SDK major release, read its changelog before you bump it.

### 5.6 Troubleshooting

| Symptom | Likely cause / fix |
| --- | --- |
| `/readyz` 503, `access denied` | model access not granted for `bedrock_model_id`, or the IAM condition value does not match (see §6, "IAM condition key") |
| `/readyz` 503, `NoCredentialsError` | the pod started before the Pod Identity association existed: `kubectl -n monitoring rollout restart deploy/aiops-agent` |
| Pod `CrashLoopBackOff` right after apply | the image is not on Docker Hub, or is private (§2.5) |
| `AIOpsWebhookFailing` | the agent pod is down, or the NetworkPolicy blocks Alertmanager: `kubectl -n monitoring get netpol aiops-agent -o yaml`, and the vpc-cni `enableNetworkPolicy` setting |
| Investigations fail with `model refused (category …)` | Sonnet 5.5's safety classifiers declined (security-looking log lines can trigger this). Enable the Sonnet 5 fallback (§2.1, §5.2) |
| `get-incidents.sh` copies nothing | no incident has reached `opened` yet, or the PVC was recreated: `kubectl -n monitoring exec deploy/aiops-agent -- ls -R /data/incidents-repo` |
| (agent commits, §5.8) No commit in the incidents repo | token expired or missing access (`aiops_github_errors_total`); the repo is empty (the agent bootstraps it, but a README first is cleaner); branch protection requires PRs (remove that rule) |
| Too many incidents for one problem | raise `aiops_group_wait_seconds`; check the alert `for:` durations |
| Daily budget reached | `aiops_daily_token_budget`; look at the token panel to see which incidents used it |
| Grafana service account fails on apply | this machine's IP is not in `admin_cidrs`, or Grafana's DNS/ALB is not ready yet: rerun `terraform apply` |

### 5.7 Back up and reset the agent's state

The agent's state (incidents, timers, what was already posted) is in SQLite on the PVC `aiops-agent-data`. The Markdown files in GitHub are the long-term record.

To start fresh, scale the Deployment to 0, delete the PVC, then run `terraform apply`. Open incidents are then forgotten (no CLOSED message).


### 5.8 Later: let the agent commit RCAs itself

1. Create the fine-grained token (§2.4: `expense-incidents` only, Contents read/write).
2. Set `github_incidents_token` in `terraform.tfvars` and run `terraform apply`. The agent reads the token file on use, so no restart is needed.

From then on, each change is one commit (`INC-…: opened|rca|follow-up N|closed`), and the Slack messages link to the file on GitHub. The agent keeps writing the local copy as well. Before you switch, pull the repo once with your manual commits in it: the agent merges its index with the repo's `index.json`, so keep the two in step.

### 5.9 Destroy and recreate

The full steps are in the main [README, "Destroy"](../README.md#destroy). In short:

1. **Workstation:** `bash scripts/pre-destroy.sh`. This saves the agent's incident files and deletes the drills and the TargetGroupBindings.
2. **Laptop:**
   - `terraform state rm 'grafana_service_account_token.aiops_agent[0]' 'grafana_service_account.aiops_agent[0]'`
   - `terraform plan -destroy -out destroy.tfplan`
   - `terraform apply destroy.tfplan`
3. **Laptop:** run the leftover checks in the README.

The destroy deletes the agent's PVC: its SQLite incident store and its local RCA copies. Copy out the RCAs you want to keep first, either from Slack or with step 1. After the next apply, the agent starts with an empty store and reads the committed RCAs from the incidents repo.

Before you recreate, make sure the `aiops_agent_image` tag in `terraform.tfvars` exists on Docker Hub. If it doesn't, build and push it with `bash scripts/build-agent.sh <image:tag> --push` (§5.4). Without it the pod stays in `ImagePullBackOff`.

---

## 6. Known limits and decisions

- **Why `bedrock-runtime`, not `bedrock-mantle` (found on 2026-12-21).** In us-east-1, Claude Sonnet 5.5 offers only **Geo** and **Global** inference routing; **In-Region** is not available. `bedrock-mantle` answers `404 The model 'anthropic.claude-sonnet-5-5' does not exist` for this account (with any `us.`/`global.` prefix too), while Opus 5.5 and Sonnet 5 work there. On `bedrock-runtime` the inference profiles `global.anthropic.claude-sonnet-5-5` and `us.anthropic.claude-sonnet-5-5` work, and the agent's full request shape (adaptive thinking, effort, strict tools, structured output, streaming) was tested there. If Sonnet 5.5 gets In-Region routing later, `bedrock_api = "mantle"` with `anthropic.claude-sonnet-5-5` switches back.
- **Tool schemas are not `strict`.** On Bedrock, strict tools (max 20, max 16 nullable parameters) share a grammar budget with the RCA's `json_schema`; with the 26 tools strict, every investigation failed with HTTP 400. The agent validates tool inputs in code instead (`agent/src/aiops_agent/tools/__init__.py`). If you add tools, keep them non-strict.
- **IAM, runtime.** Allowed: `bedrock:InvokeModel`/`InvokeModelWithResponseStream` on `arn:aws:bedrock:<region>:<account>:inference-profile/<bedrock_model_id>`, and on `arn:aws:bedrock:*::foundation-model/<model>` plus `arn:aws:bedrock:::foundation-model/<model>` (the form global profiles use) with the condition `bedrock:InferenceProfileArn` = that profile. If the self-test says `access denied`, look up the denied resource in CloudTrail.
- **IAM, mantle (condition key).** The policy allows `bedrock-mantle:CreateInference` on `arn:aws:bedrock-mantle:us-east-1:<account>:project/*` with `bedrock-mantle:Model` = the model IDs. This follows the AWS Service Authorization Reference ("Amazon Bedrock Powered by AWS Mantle"). The exact value Bedrock puts in `bedrock-mantle:Model` is not documented with an example. If the self-test says `access denied` although model access is granted, check CloudTrail for the denied request's model value, and adjust `aiops_models` in `aiops-agent.tf` (for example to an ARN form). `scripts/check-aiops-rbac.sh` simulates the policy with the plain model ID.
- **NetworkPolicy cannot filter by DNS name.** The agent may reach any address on port 443 (Bedrock, Slack, GitHub, AWS APIs). The Kubernetes RBAC, the IAM policy and the code's allowlists are what limit it.
- **Inhibited alerts are not delivered.** The agent does not receive inhibited alerts, but it can list them (`am_alerts`).
- **Slack incoming webhook:** no threads and no edits. An upgrade path to a bot token is described in the spec (§7.3).
- **One replica.** SQLite on a ReadWriteOnce volume means one pod and a `Recreate` rollout. A restart re-arms all timers.
- **Public incidents repo.** RCAs contain pod names, error messages and queries (redacted). Don't enable it for anything more sensitive than this lab.
- **Effort level and cost:** set to `medium`. Not measured yet. Run E1-E5 at `medium` and at `high`, read the tokens per investigation and the cache hit ratio on the dashboard, and record the numbers and the chosen level here. The per-investigation ceiling is 600k input tokens, 40 tool calls and 10 minutes.
