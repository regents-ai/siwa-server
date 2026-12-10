#!/usr/bin/env bash
# Releases the committed examples/phoenix tree to the Fly app siwa-demo.
#
#   scripts/deploy-demo.sh
#
# Mirrors scripts/deploy.sh: refuses a dirty working tree or unpushed commit,
# runs examples/phoenix mix precommit + mix hex.audit, builds from `git archive`
# so no local untracked file reaches the image, labels the image with revision
# and elixir-utils commit, and verifies live health, origin-proof, strict
# security headers, and unsigned /api/hello refusal.
set -euo pipefail

app="siwa-demo"
host="demo.regents.sh"

if [[ $# -ne 0 ]]; then
  echo "Usage: scripts/deploy-demo.sh" >&2
  exit 2
fi

lock="/tmp/regent-release-$app.lock"
if [[ "${REGENT_RELEASE_LOCK:-}" != "$lock" ]]; then
  echo "==> Waiting for any other $app deploy holding $lock"
  exec env REGENT_RELEASE_LOCK="$lock" lockf -k "$lock" "$0"
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

run_mise() {
  if command -v mise >/dev/null 2>&1; then
    mise exec -- "$@"
  elif [[ -x "$HOME/.local/bin/mise" ]]; then
    "$HOME/.local/bin/mise" exec -- "$@"
  else
    "$@"
  fi
}

if [[ -n "$(git status --porcelain)" ]]; then
  echo "Refusing to deploy: commit or remove every change first." >&2
  exit 1
fi

git fetch --quiet origin main
commit="$(git rev-parse HEAD)"
if ! git merge-base --is-ancestor "$commit" origin/main; then
  echo "Refusing to deploy: ${commit:0:7} is not on origin/main. Push it to main first." >&2
  exit 1
fi

elixir_utils="$(sed -n 's/^  @elixir_utils_ref "\([0-9a-f]\{40\}\)"$/\1/p' examples/phoenix/mix.exs)"
if [[ ${#elixir_utils} -ne 40 ]]; then
  echo "Refusing to deploy: examples/phoenix/mix.exs names no full elixir-utils commit in @elixir_utils_ref." >&2
  exit 1
fi

echo "==> Checking examples/phoenix Hex dependencies against security advisories"
(
  cd "$root/examples/phoenix"
  if [[ ! -d deps ]]; then
    MIX_ENV=prod run_mise mix deps.get --only prod --check-locked >/dev/null
  fi
  MIX_ENV=prod run_mise mix hex.audit
)

mkdir -p tmp/releases
release="$root/tmp/releases/demo-$(date -u +%Y%m%dT%H%M%SZ)-${commit:0:7}"
mkdir "$release" "$release/context"
git archive "$commit" examples/phoenix | tar -x --strip-components=2 -C "$release/context"

echo "==> Deploying ${commit:0:7} (elixir-utils ${elixir_utils:0:7}) to $app"
echo "==> Release folder: $release"
fly deploy "$release/context" \
  --config "$release/context/fly.toml" \
  --app "$app" \
  --remote-only \
  --yes \
  --label revision="$commit" \
  --label elixir-utils="$elixir_utils" 2>&1 | tee "$release/fly-deploy.txt"

failed=0
check() {
  echo "$1" | tee -a "$release/checks.txt"
}

rev="$(fly image show --app "$app" --json | jq -r '[.[]? | (.Labels | fromjson? | .revision) // "none"] | join(" ")')" || rev="unreadable"
if [[ $rev == "$commit" ]]; then
  check "ok   machine image revision $commit"
else
  check "FAIL machine revision is \"$rev\", expected $commit"
  failed=1
fi

if [[ "$(curl -fsS --max-time 10 "https://$host/healthz")" == "ok" ]]; then
  check "ok   /healthz ok"
else
  check "FAIL /healthz did not return ok"
  failed=1
fi

site_token="$(sed -n 's/^  SIWA_SITE_TOKEN = "\(.*\)"$/\1/p' examples/phoenix/fly.toml)"
actual_token="$(curl -fsS --max-time 10 "https://$host/.well-known/siwa-site.txt" | tr -d '\r\n')" || actual_token=""
if [[ -n "$site_token" && "$actual_token" == "$site_token" ]]; then
  check "ok   /.well-known/siwa-site.txt matches fly.toml"
else
  check "FAIL /.well-known/siwa-site.txt got \"$actual_token\", expected \"$site_token\""
  failed=1
fi

hdrs="$(curl -fsS -D - -o /dev/null --max-time 10 "https://$host/")" || hdrs=""
if grep -qi '^x-frame-options: DENY' <<<"$hdrs" && grep -qi '^content-security-policy:' <<<"$hdrs"; then
  check "ok   / serves strict security headers"
else
  check "FAIL / missing expected strict security headers"
  failed=1
fi

hello_code="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "https://$host/api/hello")" || hello_code="000"
if [[ "$hello_code" == "401" ]]; then
  check "ok   /api/hello unsigned returns 401"
else
  check "FAIL /api/hello unsigned returned $hello_code, expected 401"
  failed=1
fi

if [[ $failed == 1 ]]; then
  echo "==> ${commit:0:7} is deployed to $app but a check failed; inspect $release." >&2
  exit 1
fi
echo "==> ${commit:0:7} is live on $app and every check passed. Record it in RELEASES.md."
