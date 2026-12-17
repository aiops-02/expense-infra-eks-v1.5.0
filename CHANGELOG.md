# Changelog

## v1.5.0 (2026-12-17)

Everything in v1.4.0, plus the **AIOps incident agent** ([docs/aiops-agent.md](docs/aiops-agent.md)).

- **Agent** (`agent/`, image `joindevops/expense-aiops-agent:1.0.0`). Python 3.13 with FastAPI.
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
