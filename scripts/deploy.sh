#!/usr/bin/env bash
# Releases the committed tree to the Fly app siwa-server, and nothing else.
#
#   scripts/deploy.sh
#
# It refuses a working tree with any change, a commit that is not on
# origin/main, and a commit that does not contain the one already live, so what
# runs is always what the repository holds and never takes live work out. The
# build context is `git archive` of the commit in a fresh release folder, so no local file outside git reaches the image. The
# image is labelled with the full commit (revision) and the elixir-utils commit
# mix.exs pins (elixir-utils).
#
# Fly's logs stream into the release folder from before the deploy until the
# checks after it are done. Every check runs even when another fails: the app
# runs exactly two machines and both images name this commit, /readyz answers
# ready, and the served agent helpers, the site example
# and the guides are byte for byte the files in git.
#
# The release folder, tmp/releases/<time>-<commit>/, is kept as the record:
# context/ (what was built), fly-deploy.txt, fly-logs.txt, readyz.json and
# checks.txt. Record the release in RELEASES.md afterwards.
set -euo pipefail

app="siwa-server"
host="siwa.regents.sh"
served_files=(agent/siwa_agent.py agent/siwa-agent.mjs agent/siwa-contract.json site/siwa-site.mjs site/siwa-site.d.mts site/siwa_site.py skill.md websites.md pq.md)

if [[ $# -ne 0 ]]; then
  echo "Usage: scripts/deploy.sh" >&2
  exit 2
fi

# One siwa-server deploy at a time: the whole run holds the app's release lock,
# so a second run waits for the first. Other apps' deploys never wait on it.
lock="/tmp/regent-release-$app.lock"
if [[ "${REGENT_RELEASE_LOCK:-}" != "$lock" ]]; then
  echo "==> Waiting for any other $app deploy holding $lock"
  exec env REGENT_RELEASE_LOCK="$lock" lockf -k "$lock" "$0"
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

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

# One word per machine of the app: the commit its image was built from (the
# image's revision label), or "none" when the image has no such label.
machine_revisions() {
  fly image show --app "$app" --json |
    jq -r '[.[]? | (.Labels | fromjson? | .revision) // "none"] | join(" ")'
}

# A commit that does not contain the live one would take live work back out,
# which happens when two releases cross: bring this checkout up to origin/main
# and deploy again.
if ! revisions="$(machine_revisions)"; then
  echo "Refusing to deploy: Fly did not say which image $app runs." >&2
  exit 1
fi
read -r -a machines <<<"$revisions"
for live in "${machines[@]}"; do
  if [[ $live == none ]]; then
    echo "Refusing to deploy: a live image has no revision label to compare with." >&2
    exit 1
  fi
  if ! git merge-base --is-ancestor "$live" "$commit" 2>/dev/null; then
    echo "Refusing to deploy: ${commit:0:7} does not contain the live commit ${live:0:7}. Update to origin/main first." >&2
    exit 1
  fi
done

elixir_utils="$(sed -n 's/^  @elixir_utils_ref "\([0-9a-f]\{40\}\)"$/\1/p' mix.exs)"
if [[ ${#elixir_utils} -ne 40 ]]; then
  echo "Refusing to deploy: mix.exs names no full elixir-utils commit in @elixir_utils_ref." >&2
  exit 1
fi

echo "==> Checking Hex dependencies against security advisories"
run_mise() {
  if command -v mise >/dev/null 2>&1; then
    mise exec -- "$@"
  elif [[ -x "$HOME/.local/bin/mise" ]]; then
    "$HOME/.local/bin/mise" exec -- "$@"
  else
    "$@"
  fi
}
if [[ ! -d deps ]]; then
  MIX_ENV=prod run_mise mix deps.get --only prod --check-locked >/dev/null
fi
MIX_ENV=prod run_mise mix hex.audit

mkdir -p tmp/releases
release="$root/tmp/releases/$(date -u +%Y%m%dT%H%M%SZ)-${commit:0:7}"
mkdir "$release" "$release/context"
git archive "$commit" | tar -x -C "$release/context"

fly logs --app "$app" >"$release/fly-logs.txt" 2>&1 &
logs_pid=$!
trap 'kill "$logs_pid" 2>/dev/null || true' EXIT
sleep 3

echo "==> Deploying ${commit:0:7} (elixir-utils ${elixir_utils:0:7}) to $app; live is ${revisions}"
echo "==> Release folder: $release"
image_label="main-${commit:0:12}"
fly deploy "$release/context" \
  --config "$release/context/fly.toml" \
  --app "$app" \
  --build-only --push --remote-only \
  --image-label "$image_label" \
  --label revision="$commit" \
  --label elixir-utils="$elixir_utils" 2>&1 | tee "$release/fly-deploy.txt"

echo "==> Running migrations on isolated siwa-server-migrator"
fly machine run "registry.fly.io/$app:$image_label" \
  /bin/sh -lc 'SIWA_RELEASE_COMMAND=migrate /app/bin/siwa_server eval SiwaServer.Release.migrate' \
  --app siwa-server-migrator --region iad --vm-cpu-kind shared --vm-cpus 1 --vm-memory 512 \
  --env ECTO_IPV6=true --restart no --rm 2>&1 | tee -a "$release/fly-deploy.txt"

fly deploy \
  --config "$release/context/fly.toml" \
  --app "$app" \
  --image "registry.fly.io/$app:$image_label" \
  --ha=false 2>&1 | tee -a "$release/fly-deploy.txt"

failed=0
check() {
  echo "$1" | tee -a "$release/checks.txt"
}

revisions="$(machine_revisions)" || revisions="unreadable"
read -r -a machines <<<"$revisions"
if [[ $revisions == "$commit $commit" ]]; then
  check "ok   two machines, image revision $commit"
else
  check "FAIL machines run \"$revisions\", not exactly two on $commit"
  failed=1
fi

ready=0
for _attempt in {1..12}; do
  if curl -fsS --max-time 10 "https://$host/readyz" >"$release/readyz.json" 2>&1 &&
    jq -e '.ready == true' "$release/readyz.json" >/dev/null; then
    ready=1
    break
  fi
  sleep 5
done
if [[ $ready == 1 ]]; then
  check "ok   /readyz ready"
else
  check "FAIL /readyz not ready after a minute: $(cat "$release/readyz.json")"
  failed=1
fi

for file in "${served_files[@]}"; do
  expected="$(git show "$commit:priv/static/$file" | shasum -a 256 | cut -d' ' -f1)" || expected="missing from git"
  actual="$(curl -fsS --max-time 10 "https://$host/$file" | shasum -a 256 | cut -d' ' -f1)" || actual="unreachable"
  if [[ $expected == "$actual" ]]; then
    check "ok   /$file sha256 $expected"
  else
    check "FAIL /$file sha256 $actual, git has $expected"
    failed=1
  fi
done

sleep 5
if [[ $failed == 1 ]]; then
  echo "==> ${commit:0:7} is deployed but a check failed; read $release before anything else." >&2
  exit 1
fi
echo "==> ${commit:0:7} is live on $app and every check passed. Record it in RELEASES.md."
