#!/usr/bin/env bash
# Run a command with a Postgres server for the tests.
# PGHOST set: use that server (CI does this). Otherwise start a temporary one and stop it afterwards.
set -euo pipefail

if [[ -n "${PGHOST:-}" ]]; then
  exec "$@"
fi

bindir="${PG_BINDIR:-}"
if [[ -z "$bindir" ]]; then
  for dir in "$(dirname "$(command -v initdb 2>/dev/null || echo /none/initdb)")" \
    /usr/lib/postgresql/*/bin /opt/homebrew/opt/postgresql*/bin /usr/local/opt/postgresql*/bin; do
    if [[ -x "$dir/initdb" && -x "$dir/postgres" ]]; then bindir="$dir"; fi
  done
fi
[[ -x "$bindir/initdb" ]] || {
  echo "No Postgres server binaries found. Install them, set PG_BINDIR, or set PGHOST to a test server." >&2
  exit 1
}

port="${TEST_PGPORT:-5601}"
base="$(mktemp -d /tmp/worktree-db-pg.XXXXXX)"
as_owner=()
if [[ "$(id -u)" == 0 ]]; then # Postgres refuses to run as root
  chown postgres "$base"
  as_owner=(runuser -u postgres --)
fi
run() { (cd "$base" && ${as_owner[@]+"${as_owner[@]}"} "$@"); }

started=''
# shellcheck disable=SC2317,SC2329 # called by the trap
stop() {
  local status=$?
  [[ -z "$started" ]] || run "$bindir/pg_ctl" -D "$base/data" -m immediate -w stop >/dev/null
  rm -rf "${base:?}/data" "${base:?}/log"
  rmdir "${base:?}"
  exit "$status"
}
trap stop EXIT
trap 'exit 130' INT TERM

run "$bindir/initdb" -D "$base/data" -U postgres -E UTF8 --locale=C -A trust --no-sync >/dev/null
run "$bindir/pg_ctl" -D "$base/data" -l "$base/log" -w \
  -o "-p $port -c listen_addresses=127.0.0.1 -c unix_socket_directories=$base -c fsync=off" start >/dev/null ||
  { cat "$base/log" >&2; exit 1; }
started=1

export PATH="$bindir:$PATH"
export PGHOST=127.0.0.1 PGPORT="$port" TEST_PGSOCKET="$base"
"$@"
