# Changelog

## Agent 1.1.0 (2026-12-21)

- **One Slack thread per incident** (optional `slack_bot_token` + `slack_channel_id`, scopes `chat:write`, `files:write`):
  - the root message is posted within seconds of the first alert, not after the 2-minute window;
  - everything else is a reply in the thread: "investigating", new firing/resolved alerts (batched per tick), the RCA, follow-ups, splits, CLOSED;
  - the root message is edited to show the current state;
  - the final `INC-….md` is uploaded to the thread at CLOSED.
  A split incident gets its own thread. Without a bot token the incoming webhook is used as before, but OPENED is also posted at once.
- New SQLite columns `incidents.slack_ts` and `incidents.slack_cursor`, added automatically on start.

## Agent 1.0.4 (2026-12-21)

- Same code as 1.0.3. The `1.0.3` image on Docker Hub was built from a checkout that had not pulled, so it contains 1.0.2. Build with `scripts/build-agent.sh` from now on: it refuses a stale checkout or a tag that does not match the code.

## Agent 1.0.3 (2026-12-21)

- `incidents_search` / `incidents_get` read the public GitHub incidents repo (your reviewed versions win) plus the agent's own copy (`/data/incidents-repo`) for incidents not committed yet. A missing or private repo (HTTP 404) no longer fails the tool. Seen in INC-20261221-003.
- `scripts/get-incidents.sh`: copies only new incident files (committed ones are kept; `--update` overwrites), merges `index.json`, rebuilds `index.md`. Fixed on Git Bash for Windows (`/data/...` was rewritten to a Windows path).
- **Always push a new tag.** The Deployment uses `imagePullPolicy: IfNotPresent`, so re-pushing an existing tag (1.0.2 was pushed twice) leaves nodes on the old image.

## Agent 1.0.2 (2026-12-21)

- **Tools are no longer sent as `strict`.** Bedrock rejected the first live investigation: "Too many strict tools (26). The maximum number of strict tools supported is 20". Below that, it also limits nullable parameters (16) across strict tools, and the strict tools share one grammar budget with the RCA's `json_schema` ("The compiled grammar is too large"). The RCA's structured output keeps the guarantee; tool inputs are validated against the same schemas in code (`Tool.check_input`), and invalid arguments go back to the model as a tool error.
- Image tag `1.0.2`: rebuild and push it.

## Agent 1.0.1 (2026-12-21)

- **Bedrock route.** In us-east-1, Claude Sonnet 5.5 has no In-Region routing, and `bedrock-mantle` returned 404 for it. The agent now calls `bedrock-runtime` with the Global inference profile `global.anthropic.claude-sonnet-5-5` (new variable `bedrock_api`, default `runtime`; `mantle` keeps the old route).
  - IAM: `bedrock:InvokeModel` / `InvokeModelWithResponseStream` on that profile only, and on the Sonnet 5.5 foundation model only through the profile (`bedrock:InferenceProfileArn`).
  - `scripts/check-aiops-rbac.sh` simulates the new policy.
- `terraform apply` no longer waits for the agent's rollout (its readiness depends on Bedrock, by design).
- Image tag `1.0.1`: rebuild and push it.

## v1.5.0 (2026-12-17)

Everything in v1.4.0, plus the **AIOps incident agent** ([docs/aiops-agent.md](docs/aiops-agent.md)).

- **Agent** (`agent/`, image `joindevops/expense-aiops-agent:1.0.1`). Python 3.13 with FastAPI.
  - Receives the Alertmanager webhook, correlates alerts into incidents (2-minute window, 60-minute watch, 6-hour cap), and keeps its state in SQLite on a PVC.
  - Investigates with Claude Sonnet 5.5 on Claude in Amazon Bedrock (`anthropic.claude-sonnet-5-5`, `bedrock-mantle`, SigV4 from EKS Pod Identity).
  - 26 read-only tools: Prometheus, Alertmanager, Loki, Tempo, Kubernetes, Grafana, CloudWatch/ELB, GitHub and past incidents.
  - Produces RCAs as structured JSON, rendered to Markdown and to Slack Block Kit.
  - Has a client-side refusal fallback (off by default), redaction before Bedrock/Slack/GitHub, and per-investigation and daily token limits.
- **Alertmanager.** New receiver `aiops-agent` (webhook with a bearer token from `alertmanager-secrets`). New first root route with `continue: true` and `group_by: ['...']`; every existing route and receiver is unchanged.
- **Least privilege.**
  - Kubernetes: ClusterRole `aiops-agent-read` with only get/list/watch, ConfigMaps in `expense`/`monitoring` only, no Secrets, exec or proxy.
  - IAM role `expense-eks-aiops-agent`: `bedrock-mantle:CreateInference` limited by `bedrock-mantle:Model`, plus CloudWatch/ELB read.
  - Grafana: Viewer service account.
  - Network: NetworkPolicy, enforced by the VPC CNI network policy engine (`enableNetworkPolicy`, new).
- **Terraform.**
  - New `terraform/aiops-agent.tf`, providers `grafana/grafana ~> 5.3` and `hashicorp/random ~> 3.9`.
  - New variables: `slack_webhook_aiops` is required. `github_incidents_token` is optional: empty (the default) means the agent writes RCAs to its PVC and you commit them by hand (`scripts/get-incidents.sh`). `github_read_token` is optional (the repos are public). `enable_aiops_agent`, model, timers and budget have defaults.
  - New outputs `aiops_agent_webhook`, `aiops_agent_role_arn`, `aiops_rbac_check`. `repo_url` default → v1.5.0.
- **Self-observability.** ServiceMonitor; alerts `AIOpsAgentDown`, `AIOpsWebhookFailing`, `AIOpsBedrockNotReady`, `AIOpsInvestigationsFailing`, `AIOpsDailyBudgetExhausted`, `AIOpsSlackOrGitHubErrors`; dashboard **Platform / AIOps agent**.
- **Checks.**
  - `scripts/check.sh`: the route tests expect `aiops-agent`, plus Watchdog and AIOps* cases. New section 9 covers the manifests, a static read-only RBAC check and the agent's unit tests. `--live` also checks the agent's readiness and runs the RBAC proof.
  - New scripts: `scripts/check-aiops-rbac.sh` (can-i, IAM simulation, Access Analyzer), `scripts/replay-alert.sh`.
  - New CI workflow `.github/workflows/agent.yml` (tests and image build, no push).
