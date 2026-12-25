#!/usr/bin/env bash
# Watch huladabang/luci-theme-maofan for a new upstream release and trigger
# the patched build workflow (build.yml) automatically via workflow_dispatch.
#
# Designed to run in GitHub Actions with GITHUB_TOKEN (actions: write).
# Can also be run manually with GH_TOKEN exported:
#   DRY_RUN=1 GH_TOKEN=... bash scripts/watch-upstream.sh
#
# Requires: curl, sed, python3 (preinstalled on ubuntu-24.04 runners).

set -eu

REPO="${GITHUB_REPOSITORY:-zheng-feifei/maofan-build}"
WORKFLOW="${TARGET_WORKFLOW:-build.yml}"
TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
API="${GITHUB_API_URL:-https://api.github.com}"
COOLDOWN_MIN="${COOLDOWN_MIN:-60}"
DRY_RUN="${DRY_RUN:-0}"

if [ -z "$TOKEN" ]; then
  echo "ERROR: GITHUB_TOKEN (or GH_TOKEN) is required" >&2
  exit 1
fi

hdr_auth=(
  -H "Authorization: Bearer $TOKEN"
  -H "Accept: application/vnd.github+json"
  -H "X-GitHub-Api-Version: 2022-11-28"
)

resolve_version() {
  local ver=""
  ver="$(curl -fsSL --max-time 20 https://mao.fan/openwrt/theme/latest.json \
    | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p' | head -n 1 || true)"
  if [ -z "$ver" ]; then
    ver="$(curl -fsSL --max-time 20 "$API/repos/huladabang/luci-theme-maofan/releases/latest" \
      | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p' | head -n 1 || true)"
  fi
  printf '%s' "$ver"
}

VER="$(resolve_version)"
if [ -z "$VER" ]; then
  echo "ERROR: cannot resolve upstream version" >&2
  exit 1
fi
TAG="v${VER}-custom"
echo "Upstream version: $VER (target tag: $TAG)"

# 1. Already built and published?
if curl -fsSL --max-time 20 "${hdr_auth[@]}" \
    "$API/repos/$REPO/releases/tags/$TAG" >/dev/null 2>&1; then
  echo "UP-TO-DATE: release $TAG already exists; nothing to trigger."
  exit 0
fi

# 2. Avoid concurrent or repeated dispatches when a patch conflict causes build.yml to fail.
runs="$(curl -fsSL --max-time 20 "${hdr_auth[@]}" \
  "$API/repos/$REPO/actions/workflows/$WORKFLOW/runs?per_page=15&event=workflow_dispatch" || true)"
if [ -n "$runs" ]; then
  state="$(printf '%s' "$runs" | python3 -c '
import json, sys, os, datetime
d = json.load(sys.stdin)
runs = d.get("workflow_runs", [])
if any(r.get("status") in ("queued", "in_progress") for r in runs):
    print("active")
elif any(datetime.datetime.fromisoformat(r["created_at"].replace("Z", "+00:00"))
         > datetime.datetime.now(datetime.timezone.utc)
           - datetime.timedelta(minutes=int(os.environ.get("COOLDOWN_MIN", "60")))
         for r in runs):
    print("cooldown")
else:
    print("ready")
' 2>/dev/null || echo ready)"

  case "$state" in
    active)
      echo "SKIP: a $WORKFLOW run is already queued or in progress."
      exit 0
      ;;
    cooldown)
      echo "SKIP: a manual dispatch occurred within ${COOLDOWN_MIN} min; daily 03:17 UTC build still retries."
      exit 0
      ;;
  esac
fi

echo "NEW RELEASE DETECTED: upstream v$VER -> $TAG"
if [ "$DRY_RUN" = "1" ]; then
  echo "DRY-RUN: would dispatch $WORKFLOW on $REPO (main, force=false)"
  exit 0
fi

http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -X POST \
  "${hdr_auth[@]}" \
  "$API/repos/$REPO/actions/workflows/$WORKFLOW/dispatches" \
  -d '{"ref":"main","inputs":{"force":"false"}}')"
case "$http_code" in
  200|201|204)
    echo "TRIGGERED: $WORKFLOW dispatch accepted (HTTP $http_code) for $TAG"
    ;;
  *)
    echo "ERROR: workflow dispatch failed (HTTP $http_code)" >&2
    exit 1
    ;;
esac
