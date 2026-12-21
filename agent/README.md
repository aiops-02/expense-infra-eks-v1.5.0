# AIOps agent: technical spec (agent 1.1.0, expense-infra-eks v1.5.0)

This document describes how the agent is built: its framework, architecture, modules, request flow,
security model, configuration and tests. For setup, daily use and maintenance, read
[../docs/aiops-agent.md](../docs/aiops-agent.md).

---

## 1. What it is

The agent is a read-only incident investigator that runs as one pod in namespace `monitoring`:

1. Alertmanager sends every alert to its webhook.
2. It waits 2 minutes to collect related alerts.
3. It investigates with Claude Sonnet 5.5 on Amazon Bedrock and read-only tools.
4. It posts the RCA to Slack and keeps watching the incident for a set time (`watch_minutes`; 10 in the lab).

It **never changes anything**: every remediation it writes is a suggestion for a human.

---

## 2. Framework and stack

**There is no agent framework:** no LangChain, LangGraph, CrewAI, Strands or Claude Agent SDK. The agent is
plain Python on Anthropic's own SDK, and the tool-use loop is written by hand in `investigator.py`.

| Layer | Library (pinned in `pyproject.toml`) | Use |
| --- | --- | --- |
| LLM | `anthropic[bedrock]==2.22.0` | `AsyncAnthropicBedrock`: Claude through bedrock-runtime, SigV4 from the pod's IAM role |
| Web server | `fastapi==0.168.2`, `uvicorn==0.58.0` | the webhook, health endpoints and `/metrics` |
| Settings | `pydantic-settings==2.16.4` | `AIOPS_*` environment variables + Secret files |
| HTTP | `httpx==0.29.0` | Prometheus, Loki, Tempo, Alertmanager, Grafana, Kubernetes API, GitHub, Slack |
| AWS | `boto3==1.45.2` | CloudWatch ALB metrics, ELB target health |
| Validation | `jsonschema==4.25.1` | tool inputs and the final RCA JSON |
| Metrics | `prometheus-client==0.27.0` | `aiops_*` metrics |
| State | `sqlite3` (standard library) | incidents, alerts, timeline, evidence |
| Runtime | Python 3.13 (image `python:3.13-slim`); code supports ≥ 3.11 | |
| Tests | `pytest`, `pytest-asyncio`, `respx`, `ruff` | `pip install -e ".[test]"` |

**Why no framework:**
- **The read-only rule is easy to prove.** The model can call only the functions listed in `tools/`, and
  there are no framework-provided tools to audit.
- **The Bedrock specifics need direct control of each request.** Tools are not sent as `strict`, so input is
  validated in code; refusals are handled; the history is kept append-only.
- **Students can read it.** It's a few Python files, with no framework concepts to learn first.

---

## 3. Architecture

```
                         namespace monitoring
 Alertmanager ──POST /alertmanager (Bearer token)──▶ ┌──────────────────────────────┐
                                                     │  aiops-agent (1 pod)         │
                                                     │                              │
                                                     │  webhook.py  → correlator.py │──▶ SQLite (/data PVC)
                                                     │                  │           │
                                                     │          investigator.py     │──▶ Bedrock (Sonnet 5.5)
                                                     │                  │           │
                                                     │             tools/*.py ──────┼──▶ Prometheus, Loki, Tempo,
                                                     │                  │           │    Alertmanager, Grafana,
                                                     │                  │           │    Kubernetes API, CloudWatch,
                                                     │                  │           │    ELB, GitHub (read-only)
                                                     │       rca.py → sinks/slack.py┼──▶ Slack (incoming webhook)
                                                     │              sinks/incidents_repo.py ─▶ /data/incidents-repo
                                                     └──────────────────────────────┘
 Prometheus ──GET /metrics──▶ agent
```

### 3.1 Modules (`src/aiops_agent/`)

| Module | Responsibility |
| --- | --- |
| `main.py` | FastAPI app and lifecycle: `POST /alertmanager`, `GET /healthz`, `GET /readyz`, `/metrics`. It starts the correlator tick loop and the hourly Bedrock self-test |
| `webhook.py` | Alertmanager webhook v4 payload model (pydantic), bearer-token check, body-size limit |
| `correlator.py` | The incident state machine (§4): groups alerts, launches investigations and follow-ups, closes incidents, survives restarts |
| `investigator.py` | The Bedrock tool-use loop (§5), its limits, refusal handling, the final JSON, the self-test |
| `tools/` | Read-only tools (§6). `tools/__init__.py` defines `Tool`, `ToolContext`, `ToolError` and the shared HTTP helpers |
| `rca.py` | The JSON schemas for the RCA and follow-ups; renders the Markdown RCA and `index.md`; Grafana Explore links |
| `redact.py` | Removes secrets and e-mails from tool results and outgoing text |
| `store.py` | The SQLite store: tables `incidents`, `alerts`, `timeline`, `evidence`, `sent`, `counters`; column migrations on start |
| `sinks/slack.py` | Slack output: incoming webhook (default), or bot mode (threads, `chat:write`, `files:write`) when a bot token is set |
| `sinks/incidents_repo.py` | Writes the RCA Markdown and the index files to the local copy `/data/incidents-repo` (GitHub commit only if a token is set; off in the lab) |
| `metrics.py` | Prometheus metric definitions |
| `config.py` | `Settings` (§8) |
| `prompts/system.md`, `prompts/rca_template.md` | The system prompt and the RCA layout |

---

## 4. Incident lifecycle (`correlator.py`)

```
alert ─▶ COLLECTING ──(group_wait 120 s)──▶ INVESTIGATING ──RCA──▶ MONITORING ──(watch ends)──▶ CLOSED
                                                                       │  ▲
                                                 new alert in watch ───┘  │
                                                 FOLLOW_UP_COLLECTING ─▶ FOLLOW_UP_INVESTIGATING
```

**How it works:**
- Every webhook call only inserts rows into SQLite. The work happens in a tick loop every `tick_seconds` (5 s).
- Alerts are deduplicated by fingerprint and `startsAt`.
- A new alert during MONITORING starts a follow-up. If the model says it is unrelated (with confidence
  ≥ `split_confidence`), the alert is split into a new incident.
- An incident never lasts longer than `max_incident_hours`. It closes as `closed` or `closed-still-firing`.
- A failed investigation is marked `investigation-failed` and the failure is posted to Slack.

**Rules it keeps:**
- At most `max_concurrent_investigations` (2) investigations run at once.
- After a pod restart, the timers are re-armed from SQLite, and a message that was already sent is not sent
  again (table `sent`).
- Alerts named `AIOps*` are recorded but never investigated, so the agent can't investigate itself in a loop.

---

## 5. Investigation loop (`investigator.py`)

```
messages = [alert context + past-incident hint]
loop:
    response = bedrock.beta.messages.stream(model, system, tools, messages,
                                            thinking=adaptive, output_config={effort})
    append response.content unchanged                      # append-only history
    if stop_reason == "refusal": handle (fallback model if configured)
    if stop_reason == "tool_use":
        run all tool_use blocks in parallel (asyncio.gather)
        validate each input with jsonschema → call the tool → truncate → redact
        append ALL results in ONE user message
    if a limit is reached: append a limit note + "write the final answer now"
    final turn: output_config.format = json_schema (RCA or follow-up schema)
parse the JSON → jsonschema.validate → Result
```

**Model and request:**
- Model `global.anthropic.claude-sonnet-5-5`, a cross-region inference profile on bedrock-runtime.
- Credentials come from EKS Pod Identity; there are no keys. `AWS_BEARER_TOKEN_BEDROCK` must not be set: the
  agent refuses to start with it.
- `thinking: {type: "adaptive"}`, and `effort` from the settings (default `medium`).
- Never sent: `budget_tokens`, `thinking.disabled`, `temperature`, `top_p`, `top_k`, a forced `tool_choice`.
- Prompt caching: `cache_control` on the last tool definition and on the system prompt.

**Tool definitions:**
- The tools are **not** sent with `strict: true`, because of Bedrock's grammar and union limits.
- Each input is checked with `jsonschema` before the tool runs. An invalid input goes back to the model as an
  error result.

**Final answer:**
- The RCA is requested as a structured JSON output and validated against `rca.RCA_SCHEMA` (or
  `FOLLOWUP_SCHEMA` for a follow-up).

**Limits per investigation** (any one ends the tool phase):

| Limit | Default |
| --- | --- |
| Tool calls | `max_tool_calls` 40 |
| Wall time | `max_wall_seconds` 600 |
| Input tokens | `max_input_tokens_per_investigation` 600 000 |
| Daily token budget (all investigations) | `daily_token_budget` 5 000 000 |
| Size of one tool result | `tool_result_max_chars` 20 000, then "[truncated …]" |

**Self-test:**
- A tiny call with `effort: low`, made at start and then every hour (every 5 minutes after a failure).
- `/readyz` is 200 only when SQLite is open **and** the self-test passed.

---

## 6. Tools (all read-only)

| Backend | Tools |
| --- | --- |
| Prometheus | `prom_query`, `prom_query_range`, `prom_series_labels`, `prom_rules_and_alerts` |
| Loki | `loki_query_range`, `loki_labels` |
| Tempo | `tempo_search`, `tempo_get_trace` |
| Alertmanager | `am_alerts` |
| Kubernetes API | `k8s_list`, `k8s_get`, `k8s_events`, `k8s_pod_logs`, `k8s_rollout_history` |
| Grafana | `grafana_search_dashboards`, `grafana_get_dashboard`, `grafana_annotations` |
| AWS | `cloudwatch_alb_metrics`, `elb_target_health` |
| GitHub | `github_get_file`, `github_search_code`, `github_list_commits`, `github_get_commit` |
| Past incidents | `incidents_search`, `incidents_get` (the reviewed GitHub copy wins over the local copy) |
| Misc | `now` |

**Every tool:**
- is an async Python function with a JSON schema;
- may only use GET-style calls;
- has guards, enforced in code:

  | Guard | Limit |
  | --- | --- |
  | Range queries | at most 6 h and 1 000 points per series |
  | Log queries | at most 500 lines |
  | Kubernetes resource kinds | allow-list |
  | Grafana endpoints | allow-list |
  | GitHub repos | allow-list |
  | Incident IDs and paths | validated |

- raises `ToolError` for a bad request. The error goes back to the model and is recorded in the `evidence` table.

**Adding a tool:**
1. Write the function in `tools/<backend>.py`.
2. Add it to that file's `TOOLS` list.
3. Add a `respx` test.
4. Don't add anything that writes. The RBAC and IAM permissions would refuse it anyway (§7).

---

## 7. Security model

| Area | Control |
| --- | --- |
| Kubernetes | ServiceAccount `monitoring/aiops-agent`; ClusterRole with `get`/`list`/`watch` only; no Secrets, no `exec`/`portforward`/`proxy`, no token requests. Proof: `scripts/check-aiops-rbac.sh` |
| AWS | IAM role `expense-eks-aiops-agent` (Pod Identity): Bedrock `InvokeModel` and `InvokeModelWithResponseStream` on the Sonnet 5.5 inference profile (foundation model only through that profile); CloudWatch and ELB read actions. Nothing else |
| Grafana | service account with the **Viewer** role |
| GitHub | public repos read anonymously, or with a read-only fine-grained token; no write token in the lab |
| Webhook | Bearer token (`webhook-token`, random 48 characters), constant-time compare, body-size limit |
| Network | NetworkPolicy: ingress 8080 only from Alertmanager and Prometheus. Egress only to DNS, the monitoring backends, Pod Identity and 443 (NetworkPolicy can't filter by hostname) |
| Data | `redact.py` on every tool result before Bedrock, and on every Slack message and file. It covers AWS keys, JWTs, Bearer tokens, passwords and secrets, Slack webhook URLs, private keys and e-mails |
| Prompt injection | Tool output is treated as untrusted data (the system prompt says so). With no write tools, an injection can at most distort an RCA, and each RCA cites its evidence queries |
| Pod | non-root UID 10001, read-only root filesystem (writable: `/data` PVC, `/tmp` emptyDir), no privilege escalation, all capabilities dropped, seccomp RuntimeDefault; 1 replica, `Recreate` |
| Secrets | read only from files mounted at `/etc/aiops/secrets` (Secret `aiops-agent`), never through the Kubernetes API; never logged |

---

## 8. Configuration (`config.py`)

Settings come from environment variables with the prefix `AIOPS_`, set in the Deployment by Terraform from
`terraform.tfvars`. The main ones:

| Group | Settings (default) |
| --- | --- |
| Lifecycle | `group_wait_seconds` (120), `watch_minutes` (60; lab tfvars 10), `max_incident_hours` (6), `max_concurrent_investigations` (2), `split_confidence` (0.7), `tick_seconds` (5) |
| Bedrock | `aws_region` (us-east-1), `bedrock_api` (`runtime`), `bedrock_model_id` (`global.anthropic.claude-sonnet-5-5`), `bedrock_fallback_model_id` (empty), `effort` (`medium`), `max_tokens` (32000) |
| Limits | §5 table; `redact_emails` (true) |
| Backends | `prometheus_url`, `alertmanager_url`, `loki_url`, `tempo_url`, `grafana_url`, `grafana_public_url`, `kube_api_url` |
| GitHub | `github_org` (aiops-02), `incidents_repo` (expense-incidents), `incidents_branch` (main), `github_read_repos` |
| Slack | `slack_channel_id` (empty = incoming-webhook mode) |
| Storage | `data_dir` (/data), `secrets_dir` (/etc/aiops/secrets) |

Secret files in `secrets_dir`:
- `webhook-token`
- `slack-webhook-url`
- `slack-bot-token` (optional)
- `github-read-token` (optional)
- `github-incidents-token` (empty in the lab)
- `grafana-token`

---

## 9. Observability

- **Metrics** at `/metrics`:
  - `aiops_alerts_received_total`, `aiops_incidents_total{state}`, `aiops_active_incidents`;
  - `aiops_investigation_duration_seconds`, `aiops_investigations_total{result}`;
  - `aiops_tool_calls_total{tool,result}`;
  - `aiops_bedrock_tokens_total{model,type}`, `aiops_bedrock_refusals_total`;
  - `aiops_slack_errors_total`, `aiops_github_errors_total`.
- **Logs:** JSON on stdout (Alloy ships them to Loki), with `incident_id`. They never contain tokens or full
  tool results.
- **Alerts** (`k8s/platform/aiops-agent/monitoring.yaml`): `AIOpsAgentDown`, `AIOpsWebhookFailing`,
  `AIOpsInvestigationsFailing`, `AIOpsDailyBudgetExhausted`.
- **Dashboard:** "AIOps agent" in Grafana folder Platform.

---

## 10. Build, test and release

```bash
# tests (from agent/, in a venv)
python -m venv .venv && . .venv/Scripts/activate      # Linux/WSL: . .venv/bin/activate
pip install -e ".[test]"
python -m pytest -q
ruff check src tests

# image (from the repo root, on the workstation)
bash scripts/build-agent.sh joindevops/expense-aiops-agent:<version> --push
```

**Test files** (`agent/tests`):

| File | What it covers |
| --- | --- |
| `test_correlator.py` | the state machine, with a fake clock |
| `test_investigator.py` | a recorded Bedrock conversation: append-only history, parallel results, limits, refusal, request shape |
| `test_tools_and_sinks.py` | tools mocked with `respx`, their guards, and the Slack and repo sinks |
| `test_webhook_and_redact.py` | webhook auth and parsing, every redaction pattern |

**Release rules:**
- Bump `__version__` in `src/aiops_agent/__init__.py` and `version` in `pyproject.toml` together.
- `build-agent.sh` refuses to build if the tag differs from `__version__`, or if the checkout is behind
  `origin/main`.
- The Deployment uses `imagePullPolicy: IfNotPresent`, so always push a **new tag**, then set
  `aiops_agent_image` in tfvars and apply.

---

## 11. Known limits

- **One replica** (SQLite on an RWO PVC). While the pod restarts, alerts are retried by Alertmanager.
- **Slack:** the incoming webhook can't thread, edit or receive replies. Bot mode threads, but Q&A in
  threads is planned for v1.6.0 (`../../expense-infra-eks-v1.6.0-SPEC.md`).
- **State is lost on destroy:** the PVC goes with the cluster. RCAs committed to `expense-incidents` stay.
- **NetworkPolicy can't filter by hostname:** egress 443 is open to any address.
- **Global inference profile:** a request may be served from another AWS region.
