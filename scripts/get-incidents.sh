#!/usr/bin/env bash
# Copies the AIOps agent's incident files (RCA Markdown, index.json, index.md) from its PVC into your local
# clone of the incidents repo, so you can review, correct and commit them by hand.
#   scripts/get-incidents.sh [--update] [dest]   dest default: ../expense-incidents (next to this repo)
# The agent writes /data/incidents-repo/ in the same layout as the repo (incidents/YYYY/MM/INC-....md).
# - New incident files are copied.
# - An incident file already committed in dest is NOT overwritten (your corrections are kept), unless
#   --update. Run it once the incident is CLOSED, then edit and commit.
# - index.json is merged: entries already in dest are kept as they are (with --update the agent's win);
#   new incidents are added.
#   index.md is regenerated from the merged index.json.
set -euo pipefail
update=0
[ "${1:-}" = --update ] && { update=1; shift; }
dest="${1:-$(cd "$(dirname "$0")/../.." && pwd)/expense-incidents}"
[ -d "$dest" ] || { echo "no such folder: $dest (clone the incidents repo there, or pass a path)" >&2; exit 2; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# MSYS_NO_PATHCONV: Git Bash on Windows would otherwise turn /data/... into C:/Program Files/Git/data/...
MSYS_NO_PATHCONV=1 kubectl -n monitoring exec deploy/aiops-agent -- tar cf - -C /data/incidents-repo . | tar xf - -C "$tmp"

new=0; skipped=0; updated=0
while IFS= read -r f; do
  rel="${f#"$tmp"/}"
  if [ -f "$dest/$rel" ] && git -C "$dest" ls-files --error-unmatch "$rel" >/dev/null 2>&1; then
    if [ "$update" = 1 ]; then cp "$f" "$dest/$rel"; updated=$((updated + 1)); echo "updated  $rel"
    else skipped=$((skipped + 1)); echo "kept     $rel (already committed; --update to overwrite)"; fi
  else
    mkdir -p "$(dirname "$dest/$rel")"; cp "$f" "$dest/$rel"; new=$((new + 1)); echo "new      $rel"
  fi
done < <(find "$tmp/incidents" -type f -name 'INC-*.md' 2>/dev/null | sort)

# index.json: keep existing entries (your edits), add the agent's new ones, newest first; then index.md.
py="$(command -v python3 || command -v python)" || { echo "python3 is needed to merge index.json" >&2; exit 2; }
"$py" - "$dest" "$tmp" "$update" <<'PY'
import json, sys, pathlib
dest, tmp = map(pathlib.Path, sys.argv[1:3]); update = sys.argv[3] == "1"
def load(p):
    try: return json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError): return []
mine = load(dest / "index.json"); agent = load(tmp / "index.json")
if update:  # --update: the agent's entries replace yours for the same incident
    theirs = {i.get("id") for i in agent}
    mine = [i for i in mine if i.get("id") not in theirs]
ids = {i.get("id") for i in mine}
merged = sorted(mine + [i for i in agent if i.get("id") not in ids], key=lambda i: i.get("opened", ""), reverse=True)
(dest / "index.json").write_text(json.dumps(merged, indent=2) + "\n", encoding="utf-8")
rows = ["# Incidents", "", "Written by the AIOps agent (expense-infra-eks v1.5.0), reviewed by hand. Newest first.", "",
        "| ID | Opened (UTC) | Severity | Status | Category | Title |", "| --- | --- | --- | --- | --- | --- |"]
cell = lambda v: str(v or "").replace("|", "\\|").replace("\n", " ")
rows += [f"| [{i.get('id')}]({i.get('path')}) | {cell(i.get('opened'))} | {cell(i.get('severity'))} | {cell(i.get('status'))} "
         f"| {cell(i.get('category'))} | {cell(i.get('title'))} |" for i in merged]
(dest / "index.md").write_text("\n".join(rows) + "\n", encoding="utf-8")
print(f"index.json: {len(merged)} incidents ({len(merged) - len(mine)} new)")
PY

echo "Files: $new new, $updated updated, $skipped kept. Review, correct and commit:"
echo "  cd \"$dest\" && git status && git diff && git add -A && git commit -m \"incidents: \$(date -u +%F)\" && git push"
