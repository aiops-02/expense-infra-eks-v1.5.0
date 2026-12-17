#!/usr/bin/env bash
# Copies the AIOps agent's incident files (RCA Markdown, index.json, index.md) from its PVC into your local
# clone of the incidents repo, so you can review and commit them by hand.
#   scripts/get-incidents.sh [dest]      dest default: ../expense-incidents (next to this repo)
# The agent writes /data/incidents-repo/ in the same layout as the repo (incidents/YYYY/MM/INC-….md).
# It overwrites index.json / index.md and the incident files it has; nothing else in dest is touched.
set -euo pipefail
dest="${1:-$(cd "$(dirname "$0")/../.." && pwd)/expense-incidents}"
[ -d "$dest" ] || { echo "no such folder: $dest (clone the incidents repo there, or pass a path)" >&2; exit 2; }

kubectl -n monitoring exec deploy/aiops-agent -- tar cf - -C /data/incidents-repo . | tar xf - -C "$dest"
echo "Copied into $dest. Review and commit:"
echo "  cd \"$dest\" && git status && git add -A && git commit -m \"incidents: \$(date -u +%F)\" && git push"
