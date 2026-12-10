#!/usr/bin/env bash
# End-to-end local/CI behavioral smoke suite for siwa-server, its Python/Node
# agent & site helpers, and examples/phoenix (siwa-demo).
#
#   make smoke   (or ./scripts/smoke.sh)
#
# Uses an ephemeral local PostgreSQL database that is always dropped on exit.
set -euo pipefail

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

db="siwa_server_smoke_$$"
cleanup() {
  dropdb --if-exists "$db" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> [1/3] Ephemeral Postgres backend smoke ($db)"
dropdb --if-exists "$db" >/dev/null 2>&1 || true
createdb "$db"
DATABASE_URL="postgres://localhost/$db" run_mise mix ecto.migrate --quiet
SIWA_WALLET_ORIGINS="regents=https://regents.sh" \
  SIWA_RECEIPT_SECRET="0123456789abcdef0123456789abcdef" \
  DATABASE_URL="postgres://localhost/$db" \
  run_mise mix run "$root/scripts/smoke_elixir.exs"

echo "==> [2/3] Demo site (examples/phoenix) behavioral smoke"
(
  cd "$root/examples/phoenix"
  run_mise mix precommit
  SIWA_SERVER_KEY="siwa_sk_test" \
    SIWA_HANDLE="demo" \
    SIWA_URL="http://127.0.0.1:4000" \
    run_mise mix run --no-start "$root/scripts/smoke_demo.exs"
)

echo "==> [3/3] Python & Node agent/site helper parity smoke"
python3 "$root/scripts/smoke_clients.py"

echo "==> ALL SMOKE CHECKS PASSED"
