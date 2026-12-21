#!/usr/bin/env bash
# Builds and pushes the AIOps agent image, refusing to build stale code (it happened twice: a tag was pushed
# from a checkout that had not pulled the new commit).
#   scripts/build-agent.sh <dockerhub-user>/expense-aiops-agent:<version> [--push]
# Checks: the working tree is up to date with its upstream, the tag's version equals
# agent/src/aiops_agent/__init__.py, and the built image reports that same version.
set -euo pipefail
cd "$(dirname "$0")/.."
image="${1:?usage: scripts/build-agent.sh <user>/expense-aiops-agent:<version> [--push]}"
tag="${image##*:}"
code="$(sed -n 's/^__version__ = "\(.*\)"/\1/p' agent/src/aiops_agent/__init__.py)"

git fetch -q 2>/dev/null || true
if [ -n "$(git rev-parse -q --verify '@{u}' 2>/dev/null)" ] && [ "$(git rev-list --count HEAD..'@{u}')" != 0 ]; then
  echo "This checkout is behind $(git rev-parse --abbrev-ref '@{u}'): run git pull first." >&2; exit 1
fi
[ "$tag" = "$code" ] || { echo "Tag $tag != code version $code (agent/src/aiops_agent/__init__.py)." >&2; exit 1; }

docker build -t "$image" agent/
got="$(docker run --rm --entrypoint python "$image" -c 'import aiops_agent; print(aiops_agent.__version__)')"
[ "$got" = "$code" ] || { echo "Built image reports $got, expected $code." >&2; exit 1; }
echo "OK: $image contains agent $got ($(git log --oneline -1))"

if [ "${2:-}" = --push ]; then
  docker push "$image"
  echo "Pushed. Deploy with a NEW tag each time (imagePullPolicy is IfNotPresent):"
  echo "  kubectl -n monitoring set image deploy/aiops-agent agent=$image   # or set aiops_agent_image and terraform apply"
fi
