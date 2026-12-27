#!/usr/bin/env bash
# Test suite. Usage: tests/run.sh [test name ...]
# Uses the server in PGHOST, or starts a temporary one. See tests/with-postgres.sh.
# WORKTREE_DB_TOOL can point to another copy of the tool (tests/mutate.py does this).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ -z "${PGHOST:-}" ]]; then exec "$here/with-postgres.sh" "$here/run.sh" "$@"; fi

tool="${WORKTREE_DB_TOOL:-$here/../worktree-db}"
admin="${TEST_PGADMIN:-postgres}"
export PGPORT="${PGPORT:-5432}"
work="$(mktemp -d "${TMPDIR:-/tmp}/worktree-db-test.XXXXXX")"
work="$(cd "$work" && pwd -P)"
agent="wtdb_agent_$$"
template="wtdb_template_$$"
sneaky="wtdb_sneaky_$$"
odd="odd user@$$/é"

# Nothing from the caller's Git or tool configuration may leak in.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$work/gitconfig"
printf '[user]\n\tname = Test\n\temail = test@example.com\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
unset WORKTREE_DB_BACKEND WORKTREE_DB_ALLOW_SUPERUSER NEON_PROJECT_ID NEON_PARENT_BRANCH NEON_COPY_DATA PGDATABASE

admin_sql() { psql -X -w -q -At -v ON_ERROR_STOP=1 -U "$admin" -d "${2:-postgres}" -c "$1"; }

# shellcheck disable=SC2317,SC2329 # called by the trap
finish() {
  local status=$? db
  set +e
  # Also covers what a deliberately broken tool leaves behind (tests/mutate.py).
  psql -X -w -q -At -U "$admin" -d postgres <<SQL
SELECT format('DROP DATABASE %I WITH (FORCE)', datname) FROM pg_database d JOIN pg_roles r ON r.oid = datdba
WHERE rolname IN ('$agent', '$sneaky', '$odd') OR shobj_description(d.oid, 'pg_database') LIKE '%path=$work/%' \gexec
SQL
  for db in "$agent" "$sneaky" "$odd"; do admin_sql "DROP ROLE IF EXISTS \"$db\"" 2>/dev/null; done
  rm -rf "${work:?}"
  exit "$status"
}
trap finish EXIT

mkdir "$work/bin" "$work/neonbin"
cp "$tool" "$work/bin/worktree-db"
cp "$here/stub-neon" "$work/neonbin/neon"
chmod +x "$work/bin/worktree-db" "$work/neonbin/neon"
clean_path="$PATH"
export PATH="$work/bin:$work/neonbin:$PATH"

admin_sql "CREATE ROLE $agent LOGIN CREATEDB PASSWORD '${PGPASSWORD:-unused}'"
admin_sql "CREATE DATABASE $template OWNER $agent"
admin_sql "CREATE TABLE seeded (id int); INSERT INTO seeded VALUES (42); GRANT SELECT ON seeded TO PUBLIC" "$template"
export PGUSER="$agent" PG_TEMPLATE_DB="$template"

# ---------------------------------------------------------------- helpers

fail() { echo "    $*" >&2; exit 1; }
quiet() { "$@" >>"$T/log" 2>&1; }
# must_fail <text that the output must contain> <command...>
must_fail() {
  local want="$1" out
  shift
  if out="$("$@" 2>&1)"; then fail "expected failure: $*"; fi
  [[ "$out" == *"$want"* ]] || fail "expected '$want' in: $out"
}
databases() { admin_sql "SELECT datname FROM pg_database d JOIN pg_roles r ON r.oid = datdba WHERE rolname = '$agent' AND datname <> '$template' AND shobj_description(d.oid, 'pg_database') LIKE '%path=$T/%' ORDER BY 1"; }
url_of() { sed -n 's/^DATABASE_URL=//p' "$1/${2:-.env.localdb}"; }
db_of() { local url; url="$(url_of "$1")"; printf '%s' "${url##*/}"; }
exists() { [[ "$(admin_sql "SELECT count(*) FROM pg_database WHERE datname = '$1'")" == 1 ]]; }
new_repo() { # <path>
  git init -q "$1"
  echo hello > "$1/README.md"
  git -C "$1" add README.md
  git -C "$1" commit -qm init
}
# Repository in $T/repo with the hook installed; the working directory is inside it.
hooked_repo() {
  new_repo "$T/repo"
  cd "$T/repo"
  quiet worktree-db install "$@"
}
plain_worktree() { # repository without a hook, plus a worktree at $T/wt
  new_repo "$T/repo"
  cd "$T/repo"
  git worktree add -q "$T/wt" -b wt
}
# The name that the tool gives the database of $T/wt. Tests of failed runs look for exactly
# this one, because other clones may use the same server at the same time.
name_of_wt() {
  quiet worktree-db create "$T/wt"
  db_of "$T/wt"
  quiet worktree-db clean "$T/wt"
}
# must_exit <status> <text> <command...>
must_exit() {
  local want="$1" text="$2" out status=0
  shift 2
  out="$("$@" 2>&1)" || status=$?
  [[ "$status" == "$want" && "$out" == *"$text"* ]] || fail "expected status $want and '$text', got $status: $out"
}
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# ---------------------------------------------------------------- postgres: normal use

test_hook_creates_a_working_copy() {
  hooked_repo
  quiet git worktree add "$T/wt" -b a
  [[ "$(psql -X -w -At "$(url_of "$T/wt")" -c 'SELECT id FROM seeded')" == 42 ]] || fail 'template data missing'
  quiet worktree-db check "$T/wt"
  [[ ! -e .env.localdb ]] || fail 'main checkout got an env file'
  [[ -z "$(git -C "$T/wt" status --porcelain)" ]] || fail 'env file shows up in git status'
}

test_env_file_is_private() {
  plain_worktree
  umask 022
  quiet worktree-db create "$T/wt"
  [[ "$(mode_of "$T/wt/.env.localdb")" == 600 ]] || fail "mode is $(mode_of "$T/wt/.env.localdb")"
}

test_six_parallel_worktrees() {
  local i pids='' pid names
  hooked_repo
  rm "$T/repo/.git/worktree-db/id" # the six must also agree on one repository ID
  for i in 1 2 3 4 5 6; do
    git worktree add -q "$T/p$i" -b "p$i" >>"$T/log.$i" 2>&1 &
    pids="$pids $!"
  done
  for pid in $pids; do wait "$pid" || { cat "$T"/log.* >&2; fail 'one git worktree add failed'; }; done
  for i in 1 2 3 4 5 6; do quiet worktree-db check "$T/p$i" || fail "p$i is not usable"; done
  names="$(for i in 1 2 3 4 5 6; do db_of "$T/p$i"; echo; done | sort -u | grep -c .)"
  [[ "$names" == 6 ]] || fail "$names distinct databases"
  [[ "$(databases | grep -c .)" == 6 ]] || fail 'unexpected number of databases'
}

test_hook_ignores_other_checkouts() {
  hooked_repo
  git clone -q --template="$T/repo/.git" "$T/repo" "$T/clone" 2>>"$T/log"
  quiet git worktree add "$T/wt" -b a
  quiet git -C "$T/wt" switch -c b
  quiet git -C "$T/wt" checkout --orphan c
  quiet git -C "$T/wt" checkout -f b
  quiet worktree-db check "$T/wt"
  [[ "$(databases | grep -c .)" == 1 ]] || fail 'a plain checkout or clone created a database'
  quiet worktree-db clean "$T/wt"
  quiet git -C "$T/wt" switch -c d
  quiet git -C "$T/wt" checkout a
  [[ -z "$(databases)" ]] || fail 'the hook ran for a checkout in an existing worktree'
}

test_bare_repository() {
  new_repo "$T/src"
  git clone -q --bare "$T/src" "$T/bare.git"
  cd "$T/bare.git"
  quiet worktree-db install
  quiet git worktree add "$T/wt" -b a
  quiet worktree-db check "$T/wt"
  [[ "$(worktree-db list)" == ok* ]] || fail 'list does not show it'
  quiet worktree-db clean "$T/wt"
}

# ---------------------------------------------------------------- postgres: names and paths

test_awkward_names() {
  local base name db url
  mkdir "$T/a dir"
  new_repo "$T/a dir/my repo"
  cd "$T/a dir/my repo"
  quiet worktree-db install
  for base in 'with space' 'UPPER-Case' 'žluťoučký-日本' '日本語' \
    'a-very-long-worktree-name-that-goes-well-beyond-thirty-two-characters' "it's \"q\" \$x \\n %41" '-dash' '100%'; do
    quiet git worktree add -b "b$RANDOM$RANDOM" "$T/a dir/$base" || { cat "$T/log" >&2; fail "create: $base"; }
    db="$(db_of "$T/a dir/$base")"
    url="$(url_of "$T/a dir/$base")"
    [[ ${#db} -le 63 && "$db" =~ ^[a-z0-9_]+$ ]] || fail "bad name: $db"
    [[ "$(psql -X -w -At "$url" -c 'SELECT current_database()')" == "$db" ]] || fail "bad URL: $url"
    (cd "$T/a dir/$base" && quiet worktree-db check .) || fail "check: $base"
    [[ "$(worktree-db list)" == *"ok"$'\t'"$db"$'\t'"$T/a dir/$base"* ]] || fail "list: $base"
    git worktree remove "$T/a dir/$base"
    [[ "$(worktree-db list)" == *"orphan"$'\t'"$db"$'\t'"$T/a dir/$base"* ]] || fail "orphan: $base"
    quiet worktree-db clean "$T/a dir/$base" || fail "clean: $base"
    ! exists "$db" || fail "still there: $db"
  done
  # Same letters, different names: the hash must keep them apart.
  for name in 'x y' 'x_y' 'X-y'; do quiet git worktree add -b "c$RANDOM$RANDOM" "$T/$name"; done
  [[ "$(databases | grep -c .)" == 3 ]] || fail 'similar names collided'
}

test_same_worktree_through_different_paths() {
  local want
  mkdir "$T/real" "$T/elsewhere"
  ln -s "$T/real" "$T/link"
  new_repo "$T/real/repo"
  cd "$T/link/repo"
  quiet worktree-db install
  quiet git worktree add "$T/link/wt" -b a
  want="$(worktree-db check "$T/real/wt")"
  mkdir "$T/real/wt/sub"
  local path
  for path in "$T/link/wt" "$T/link/wt/" "$T/real/wt//" "$T/real/wt/sub" ../wt; do
    [[ "$(worktree-db check "$path")" == "$want" ]] || fail "check differs for $path"
  done
  [[ "$(cd "$T/link/wt" && worktree-db check .)" == "$want" ]] || fail 'check . differs'
  [[ "$(cd "$T/link/wt/sub" && worktree-db check)" == "$want" ]] || fail 'check without a path differs'
  (cd "$T/link/wt" && quiet worktree-db clean .)
  for path in "$T/link/wt" "$T/link/wt/" "$T/real/./wt" ../wt; do
    quiet worktree-db create "$T/real/wt"
    quiet worktree-db clean "$path" || fail "clean $path (exists)"
    quiet worktree-db create "$T/real/wt"
    git worktree remove --force "$T/real/wt"
    quiet worktree-db clean "$path" || fail "clean $path (removed)"
    git worktree add -q -f "$T/real/wt" a >>"$T/log" 2>&1 # the hook creates one again
    quiet worktree-db clean "$T/real/wt"
  done
  [[ -z "$(databases)" ]] || fail 'databases left over'
}

test_user_and_socket_directory_in_url() {
  local host
  plain_worktree
  admin_sql "CREATE ROLE \"$odd\" LOGIN CREATEDB PASSWORD '${PGPASSWORD:-unused}' IN ROLE $agent"
  export PGUSER="$odd"
  # The socket directory is known only when the suite started its own server.
  for host in "$PGHOST" ${TEST_PGSOCKET:+"$TEST_PGSOCKET"}; do
    export PGHOST="$host"
    quiet worktree-db create "$T/wt" || { cat "$T/log" >&2; fail "create on $host"; }
    [[ "$(env -u PGHOST -u PGPORT -u PGUSER psql -X -w -At "$(url_of "$T/wt")" -c 'SELECT current_user')" == "$odd" ]] ||
      fail "URL does not work: $(url_of "$T/wt")"
    quiet worktree-db check "$T/wt"
    quiet worktree-db clean "$T/wt"
  done
  admin_sql "DROP ROLE \"$odd\""
}

# ---------------------------------------------------------------- postgres: failing closed

test_refuses_without_pguser() {
  hooked_repo
  unset PGUSER
  must_fail 'PGUSER is not set' git worktree add "$T/wt" -b a
  [[ ! -e "$T/wt/.env.localdb" ]] || fail 'env file written'
}

test_refuses_superuser() {
  plain_worktree
  export PGUSER="$admin"
  must_fail 'is a superuser, or can' worktree-db create "$T/wt"
  [[ ! -e "$T/wt/.env.localdb" && -z "$(databases)" ]] || fail 'something was created'
  # A plain role that may SET ROLE to a superuser is as dangerous.
  psql -X -w -q -U "$admin" -d postgres -c "CREATE ROLE $sneaky LOGIN CREATEDB PASSWORD '${PGPASSWORD:-x}' IN ROLE $admin"
  export PGUSER="$sneaky"
  must_fail 'is a superuser, or can' worktree-db create "$T/wt"
  admin_sql "DROP ROLE $sneaky"
  # These built-in roles can take over the server without being a superuser.
  local role
  for role in pg_execute_server_program pg_write_server_files pg_read_server_files; do
    admin_sql "GRANT $role TO $agent" # direct
    PGUSER="$agent" must_fail 'is a superuser, or can' worktree-db create "$T/wt"
    PGUSER="$agent" WORKTREE_DB_ALLOW_SUPERUSER=1 quiet worktree-db create "$T/wt"
    PGUSER="$agent" quiet worktree-db clean "$T/wt"
    admin_sql "REVOKE $role FROM $agent"
    admin_sql "CREATE ROLE $sneaky; GRANT $role TO $sneaky; GRANT $sneaky TO $agent" # through another role
    PGUSER="$agent" must_fail 'is a superuser, or can' worktree-db create "$T/wt"
    admin_sql "DROP ROLE $sneaky"
  done
  export PGUSER="$admin"
  WORKTREE_DB_ALLOW_SUPERUSER=1 quiet worktree-db create "$T/wt"
  quiet worktree-db clean "$T/wt"
}

test_refuses_busy_template() {
  local pid i
  plain_worktree
  psql -X -w -q -d "$template" -c 'SELECT pg_sleep(60)' >/dev/null 2>&1 &
  pid=$!
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [[ "$(admin_sql "SELECT count(*) FROM pg_stat_activity WHERE datname = '$template'")" == 0 ]] || break
    sleep 0.3
  done
  must_fail 'connected to the template' worktree-db create "$T/wt"
  admin_sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$template'" >/dev/null
  wait "$pid" 2>/dev/null || true
  [[ ! -e "$T/wt/.env.localdb" && -z "$(databases)" ]] || fail 'something was created'
}

test_refuses_stale_database() {
  local db
  hooked_repo
  quiet git worktree add "$T/wt" -b a
  db="$(db_of "$T/wt")"
  psql -X -w -q "$(url_of "$T/wt")" -c 'CREATE TABLE precious (id int)'
  git worktree remove "$T/wt"
  must_fail 'already exists (stale' git worktree add "$T/wt" -b b
  [[ ! -e "$T/wt/.env.localdb" ]] || fail 'env file points to the stale database'
  [[ "$(admin_sql "SELECT count(*) FROM pg_class WHERE relname = 'precious'" "$db")" == 1 ]] || fail 'stale data was touched'
  quiet worktree-db clean "$T/wt"
  quiet worktree-db create "$T/wt"
  quiet worktree-db check "$T/wt"
}

test_refuses_unreachable_server() {
  plain_worktree
  export PGPORT=1
  must_fail 'cannot query Postgres' worktree-db create "$T/wt"
  must_fail '' worktree-db list
}

test_refuses_main_checkout_and_non_worktrees() {
  plain_worktree
  must_fail 'main checkout' worktree-db create .
  must_fail 'main checkout' worktree-db check "$T/repo"
  mkdir "$T/plain"
  must_fail 'not inside a Git worktree' worktree-db create "$T/plain"
  must_fail 'no such directory' worktree-db create "$T/nothing"
  must_fail 'one path' worktree-db create "$T/wt" extra
  must_fail 'unknown command' worktree-db destroy
  must_fail 'unknown backend' env WORKTREE_DB_BACKEND=mysql worktree-db create "$T/wt"
}

test_never_replaces_an_existing_env_file() {
  plain_worktree
  echo 'KEEP=1' > "$T/wt/.env.localdb"
  must_fail 'exists, but its database does not' worktree-db create "$T/wt"
  [[ "$(cat "$T/wt/.env.localdb")" == 'KEEP=1' ]] || fail 'file changed'
  rm "$T/wt/.env.localdb"
  ln -s "$T/target" "$T/wt/.env.localdb"
  must_fail 'exists, but its database does not' worktree-db create "$T/wt"
  [[ ! -e "$T/target" ]] || fail 'wrote through a symlink'
  [[ -z "$(databases)" ]] || fail 'database left behind'
}

test_refuses_when_git_would_track_the_env_file() {
  plain_worktree
  echo '!.env.localdb' > "$T/wt/.gitignore"
  must_fail 'would not ignore' worktree-db create "$T/wt"
  [[ -z "$(databases)" ]] || fail 'database left behind'
}

# A wrapper for a Postgres client program, placed first on PATH.
shim() { # <program> <script body; $real is the real program>
  mkdir -p "$T/shim"
  { echo '#!/usr/bin/env bash'; echo "real='$(command -v "$1")'"; echo "$2"; } > "$T/shim/$1"
  chmod +x "$T/shim/$1"
  export PATH="$T/shim:$PATH"
}

test_rolls_back_when_the_env_file_cannot_be_written() {
  local db
  plain_worktree
  db="$(name_of_wt)"
  shim createdb "\"\$real\" \"\$@\" && mkdir '$T/wt/.env.localdb' && touch '$T/created'"
  must_fail 'rolled back' worktree-db create "$T/wt"
  [[ -e "$T/created" ]] || fail 'the test did not get as far as creating a database'
  ! exists "$db" || fail 'database left behind'
}

test_rolls_back_when_marking_fails() {
  local db
  plain_worktree
  db="$(name_of_wt)"
  # shellcheck disable=SC2016
  shim psql 'case " $* " in *" -c "*) exec "$real" "$@" ;; esac; sql="$(cat)"; case "$sql" in COMMENT*) exit 3 ;; esac; "$real" "$@" <<< "$sql"'
  must_fail 'rolled back' worktree-db create "$T/wt"
  ! exists "$db" || fail 'database left behind'
  [[ ! -e "$T/wt/.env.localdb" ]] || fail 'env file left behind'
}

test_rolls_back_when_interrupted() {
  local db signal
  plain_worktree
  db="$(name_of_wt)"
  # The signal arrives while createdb runs, before the tool knows the result.
  for signal in TERM INT HUP; do
    # shellcheck disable=SC2016
    shim createdb 'kill -'"$signal"' "$(ps -o ppid= -p $$ | tr -d " ")" 2>/dev/null; kill -'"$signal"' '"\$(cat '$T/pid')"'; "$real" "$@"'
    # shellcheck disable=SC2016
    must_fail 'error: interrupted' bash -c 'echo $$ > "$1/pid"; exec worktree-db create "$1/wt"' _ "$T"
    ! exists "$db" || fail "database left behind after $signal"
    [[ ! -e "$T/wt/.env.localdb" ]] || fail 'env file left behind'
    PATH="${PATH#"$T/shim:"}"
  done
}

test_env_file_that_appears_during_create() {
  local db
  plain_worktree
  db="$(name_of_wt)"
  shim createdb "\"\$real\" \"\$@\" && ln -s '$T/target' '$T/wt/.env.localdb'"
  echo precious > "$T/target"
  must_fail 'rolled back' worktree-db create "$T/wt"
  [[ "$(cat "$T/target")" == precious ]] || fail 'wrote through a symlink'
  [[ -L "$T/wt/.env.localdb" ]] || fail 'deleted a file that it did not make'
  ! exists "$db" || fail 'database left behind'
}

test_rolls_back_a_half_written_env_file() {
  local db
  if [[ ! -e /dev/full ]]; then echo '    (skipped: needs /dev/full)'; return 0; fi
  plain_worktree
  db="$(name_of_wt)"
  shim createdb "\"\$real\" \"\$@\" && ln -s /dev/full '$T/wt/.env.localdb'" # opens, then every write fails
  must_fail 'rolled back' worktree-db create "$T/wt"
  [[ ! -L "$T/wt/.env.localdb" ]] || fail 'env file left behind'
  ! exists "$db" || fail 'database left behind'
}

test_ignores_misleading_environment() {
  plain_worktree
  new_repo "$T/unrelated"
  GIT_DIR="$T/unrelated/.git" GIT_WORK_TREE="$T/unrelated" quiet worktree-db create "$T/wt" || fail 'GIT_DIR was obeyed'
  quiet worktree-db check "$T/wt"
  PGHOSTADDR=not-an-address quiet worktree-db check "$T/wt" || fail 'PGHOSTADDR was obeyed'
  PGSERVICE=no-such-service quiet worktree-db check "$T/wt" || fail 'PGSERVICE was obeyed'
}

test_refuses_newline_in_path() {
  plain_worktree
  git worktree add -q "$T/new"$'\n'"line" -b nl
  must_fail 'contain a newline' worktree-db create "$T/new"$'\n'"line"
  (cd "$T/new"$'\n'"line" && must_fail 'contain a newline' worktree-db create)
  must_fail 'contain a newline' worktree-db clean "$T/gone"$'\n'"line"
  [[ -z "$(databases)" ]] || fail 'something was created'
}

test_simultaneous_create_for_one_worktree() {
  local a b ok=0
  plain_worktree
  worktree-db create "$T/wt" >>"$T/log" 2>&1 & a=$!
  worktree-db create "$T/wt" >>"$T/log" 2>&1 & b=$!
  if wait "$a"; then ok=$((ok + 1)); fi
  if wait "$b"; then ok=$((ok + 1)); fi
  [[ "$ok" == 1 ]] || fail "$ok of 2 succeeded"
  quiet worktree-db check "$T/wt" || fail 'the loser removed the database of the winner'
}

test_failed_create_never_deletes_what_another_process_made() {
  local db
  plain_worktree
  db="$(name_of_wt)"
  # The first call stands for another process that wins the race. Ours then fails.
  # shellcheck disable=SC2016
  shim createdb '"$real" "$@" && "$real" "$@"'
  must_fail 'could not create' worktree-db create "$T/wt"
  exists "$db" || fail 'deleted the database of the other process'
}

# ---------------------------------------------------------------- check and list

test_check_notices_problems() {
  local db
  plain_worktree
  must_fail 'ever created' worktree-db check "$T/wt"
  quiet worktree-db create "$T/wt"
  db="$(db_of "$T/wt")"
  quiet worktree-db check "$T/wt"
  mv "$T/wt/.env.localdb" "$T/saved"
  must_fail 'is missing' worktree-db check "$T/wt"
  ln -s "$T/saved" "$T/wt/.env.localdb"
  must_fail 'does not hold the expected' worktree-db check "$T/wt"
  rm "$T/wt/.env.localdb"
  sed 's/wt_/xx_/' "$T/saved" > "$T/wt/.env.localdb"
  must_fail 'does not hold the expected' worktree-db check "$T/wt"
  { cat "$T/saved"; echo 'DATABASE_URL=postgresql://other/db'; } > "$T/wt/.env.localdb"
  must_fail 'does not hold the expected' worktree-db check "$T/wt"
  { cat "$T/saved"; echo 'OTHER=1'; } > "$T/wt/.env.localdb"
  quiet worktree-db check "$T/wt" || fail 'extra variables must be allowed'
  admin_sql "ALTER DATABASE $db ALLOW_CONNECTIONS false"
  must_fail 'cannot connect' worktree-db check "$T/wt"
  admin_sql "DROP DATABASE $db"
  must_fail 'not usable: absent' worktree-db check "$T/wt"
}

test_list_states() {
  local out
  hooked_repo
  for name in good gone noenv nodb; do quiet git worktree add "$T/$name" -b "$name"; done
  rm -r "$T/gone" "$T/noenv/.env.localdb" # deleted without `git worktree remove`
  admin_sql "DROP DATABASE $(db_of "$T/nodb")"
  out="$(cd "$T/good" && worktree-db list)"
  [[ "$(grep -c . <<< "$out")" == 4 ]] || fail "unexpected rows: $out"
  grep -q "^ok.*$T/good\$" <<< "$out" || fail "good: $out"
  grep -q "^orphan.*$T/gone\$" <<< "$out" || fail "gone: $out"
  grep -q "^missing.*$T/noenv.*no .env.localdb" <<< "$out" || fail "noenv: $out"
  grep -q "^missing.*$T/nodb.*no database" <<< "$out" || fail "nodb: $out"
}

# A worker can write any comment on a database that it owns.
test_list_cannot_be_forged_through_a_comment() {
  local prefix out db esc=$'\033' bad
  hooked_repo
  quiet git worktree add "$T/wt" -b a
  db="$(db_of "$T/wt")"
  git worktree remove "$T/wt"
  prefix="worktree-db:v1 repo=$(cat .git/worktree-db/id) path="
  for bad in '/x\033[31mRED\nok\twt_fake\t/tmp/fake' '/x%1B[31mRED%0Aok%09wt_fake%09/tmp/fake' '/x%1B%5B31mRED%0Aok%09wt_fake' \
    "/x${esc}[31mRED"$'\n'"ok wt_fake" "/x"$'\n'"wt_fake /tmp/fake"; do
    psql -X -w -q -d postgres -v c="$prefix$bad" <<< "COMMENT ON DATABASE $db IS :'c'"
    out="$(worktree-db list)"
    [[ "$out" == "orphan"$'\t'"$db"$'\t'* && "$(wc -l <<< "$out" | tr -d ' ')" == 1 && "$out" != *"$esc"* && "$out" != *fake* ]] ||
      fail "forged: $(printf '%q' "$out")"
  done
  # A forged database name must not add a row either.
  psql -X -w -q -d postgres -v n="wt_x"$'\n'"wt_fake" -v c="$prefix/x" <<< "CREATE DATABASE :\"n\" TEMPLATE template0; COMMENT ON DATABASE :\"n\" IS :'c'"
  [[ "$(worktree-db list)" != *fake* ]] || fail 'forged through the database name'
  psql -X -w -q -d postgres -v n="wt_x"$'\n'"wt_fake" <<< 'DROP DATABASE :"n"'
}

test_urldecode_decodes_percent_pairs_only() {
  local definition
  definition="$(sed -n '/^urldecode() {/,/^}/p' "$work/bin/worktree-db")"
  eval "$definition"
  [[ "$(urldecode '%41\x42\n%zz%C3%A9%4')" == 'A\x42\n%zzé%4' ]] || fail "got: $(urldecode '%41\x42\n%zz%C3%A9%4')"
}

test_control_characters_in_paths_are_printed_escaped() {
  local esc=$'\033' csi=$'\302\233' out
  hooked_repo
  git worktree add "$T/a${esc}[31m${csi}é" -b a > "$T/raw" 2>&1
  out="$(worktree-db list; grep '^worktree-db' "$T/raw"; worktree-db clean "$T/typo$esc" 2>&1 || true)"
  [[ "$out" == *'a\x1B[31m\xC2\x9Bé'* && "$out" == *'typo\x1B'* ]] || fail "not escaped: $(printf '%q' "$out")"
  [[ "$out" != *"$esc"* && "$out" != *"$csi"* ]] || fail 'raw control characters printed'
  git worktree remove "$T/a${esc}[31m${csi}é"
  [[ "$(worktree-db list)" == orphan*'a\x1B[31m\xC2\x9Bé' ]] || fail 'orphan path not escaped'
}

# ---------------------------------------------------------------- clean

test_clean_deletes_database_and_env_file() {
  local db
  hooked_repo
  quiet git worktree add "$T/wt" -b a
  db="$(db_of "$T/wt")"
  quiet worktree-db clean "$T/wt"
  ! exists "$db" || fail 'database still exists'
  [[ ! -e "$T/wt/.env.localdb" ]] || fail 'env file still exists'
}

test_clean_fails_when_nothing_matched() {
  local db
  hooked_repo
  must_exit 3 'nothing matched' worktree-db clean "$T/typo"
  rm "$T/repo/.git/worktree-db/id"
  must_exit 3 'nothing matched' worktree-db clean "$T/typo"
  quiet git worktree add "$T/wt" -b a
  db="$(db_of "$T/wt")"
  must_fail 'nothing matched' worktree-db clean "$T/wtt"
  must_fail 'one path' worktree-db clean
  must_fail 'one path' worktree-db clean ''
  exists "$db" || fail 'wrong database deleted'
  cp "$T/wt/.env.localdb" "$T/saved"
  quiet worktree-db clean "$T/wt"
  must_exit 3 'nothing matched' worktree-db clean "$T/wt"
  # An env file without a database is not "already cleaned": the settings may be wrong.
  cp "$T/saved" "$T/wt/.env.localdb"
  must_exit 1 'still exists' worktree-db clean "$T/wt"
  [[ -f "$T/wt/.env.localdb" ]] || fail 'env file deleted without its database'
  must_exit 1 'main checkout' worktree-db clean .
  # psql itself uses exit code 3. It must not leak out.
  shim psql 'exit 3'
  must_exit 1 'cannot read' worktree-db clean "$T/wt"
  cd "$T"
  must_exit 1 'from inside its repository' worktree-db clean "$T/typo"
}

test_clean_refuses_main_checkout() {
  hooked_repo
  quiet git worktree add "$T/wt" -b a
  must_fail 'main checkout' worktree-db clean .
  must_fail 'main checkout' worktree-db clean "$T/repo"
  (cd "$T/wt" && must_fail 'main checkout' worktree-db clean ../repo)
  [[ "$(databases | grep -c .)" == 1 ]] || fail 'something was deleted'
}

test_clean_never_widens_a_subdirectory_to_its_worktree() {
  hooked_repo
  quiet git worktree add "$T/wt" -b a
  mkdir -p "$T/wt/nested"
  must_fail 'nothing matched' worktree-db clean "$T/wt/nested"
  (cd "$T/wt/nested" && must_fail 'nothing matched' worktree-db clean .)
  quiet worktree-db check "$T/wt"
}

test_two_clones_on_one_server() {
  local db
  hooked_repo
  git clone -q "$T/repo" "$T/other"
  (cd "$T/other" && quiet worktree-db install)
  quiet git worktree add "$T/wt" -b a
  db="$(db_of "$T/wt")"
  git worktree remove "$T/wt"
  cd "$T/other"
  # The other clone must neither see, reuse nor delete it, even at the same path.
  [[ -z "$(worktree-db list)" ]] || fail 'list shows a database of another clone'
  must_fail 'nothing matched' worktree-db clean "$T/wt"
  quiet git worktree add "$T/wt" -b b
  [[ "$(db_of "$T/wt")" != "$db" ]] || fail 'both clones use one database'
  quiet worktree-db clean "$T/wt"
  exists "$db" || fail 'deleted the database of another clone'
}

test_clean_refuses_a_database_it_did_not_mark() {
  local db marker
  plain_worktree
  quiet worktree-db create "$T/wt"
  db="$(db_of "$T/wt")"
  admin_sql "COMMENT ON DATABASE $db IS 'mine'"
  must_fail 'Refusing to delete' worktree-db clean "$T/wt"
  # Our own clone, but another path
  marker="worktree-db:v1 repo=$(cat .git/worktree-db/id) path="
  admin_sql "COMMENT ON DATABASE $db IS '$marker/other'"
  must_fail 'Refusing to delete' worktree-db clean "$T/wt"
  admin_sql "COMMENT ON DATABASE $db IS NULL"
  must_fail 'Refusing to delete' worktree-db clean "$T/wt"
  must_fail 'already exists' worktree-db create "$T/wt"
  exists "$db" || fail 'database deleted'
  [[ -f "$T/wt/.env.localdb" ]] || fail 'env file deleted'
  admin_sql "DROP DATABASE $db"
}

test_clean_fails_while_connected() {
  local db pid i
  plain_worktree
  quiet worktree-db create "$T/wt"
  db="$(db_of "$T/wt")"
  psql -X -w -q -d "$db" -c 'SELECT pg_sleep(60)' >/dev/null 2>&1 &
  pid=$!
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [[ "$(admin_sql "SELECT count(*) FROM pg_stat_activity WHERE datname = '$db'")" == 0 ]] || break
    sleep 0.3
  done
  must_fail 'could not delete' worktree-db clean "$T/wt"
  [[ -f "$T/wt/.env.localdb" ]] || fail 'env file deleted although the database remains'
  admin_sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$db'" >/dev/null
  wait "$pid" 2>/dev/null || true
}

# ---------------------------------------------------------------- install and hook

test_install_never_overwrites() {
  new_repo "$T/repo"
  cd "$T/repo"
  mkdir -p .git/hooks
  printf '#!/bin/sh\ngit lfs post-checkout "$@"\n' > .git/hooks/post-checkout
  cp .git/hooks/post-checkout "$T/before"
  must_fail 'To merge by hand' worktree-db install --backend neon
  cmp -s .git/hooks/post-checkout "$T/before" || fail 'hook was changed'
  [[ -z "$(git config worktree-db.backend)" ]] || fail 'backend was changed'
  rm .git/hooks/post-checkout
  ln -s "$T/nowhere" .git/hooks/post-checkout
  must_fail 'already exists' worktree-db install
  [[ ! -e "$T/nowhere" ]] || fail 'wrote through a symlink'
}

test_merged_hook_works() {
  local help
  new_repo "$T/repo"
  cd "$T/repo"
  mkdir -p .git/hooks
  printf '#!/bin/sh\necho theirs >> "%s/theirs"\n' "$T" > .git/hooks/post-checkout
  chmod +x .git/hooks/post-checkout
  help="$(worktree-db install 2>&1)" && fail 'install must fail'
  sed -n '/^  case/,/^  esac/p' <<< "$help" >> .git/hooks/post-checkout
  quiet git worktree add "$T/wt" -b a
  quiet worktree-db check "$T/wt"
  [[ -s "$T/theirs" ]] || fail 'their hook did not run'
  unset PGUSER
  must_fail 'PGUSER' git worktree add "$T/wt2" -b b
}

test_install_twice() {
  hooked_repo
  cp .git/hooks/post-checkout "$T/before"
  chmod -x .git/hooks/post-checkout
  quiet worktree-db install --backend neon
  cmp -s .git/hooks/post-checkout "$T/before" || fail 'hook changed'
  [[ -x .git/hooks/post-checkout ]] || fail 'hook is not executable'
  [[ "$(git config worktree-db.backend)" == neon ]] || fail 'backend not saved'
  must_fail 'unknown backend' worktree-db install --backend mysql
}

test_install_respects_hooks_path() {
  new_repo "$T/repo"
  cd "$T/repo"
  # Absolute, set in this repository
  git config core.hooksPath "$T/my hooks"
  quiet worktree-db install
  [[ -x "$T/my hooks/post-checkout" && ! -e .git/hooks/post-checkout ]] || fail 'installed in the wrong place'
  quiet git worktree add "$T/wt" -b a
  quiet worktree-db check "$T/wt"
  # Relative: works once committed
  git config core.hooksPath githooks
  mkdir sub
  (cd sub && worktree-db install >>"$T/log" 2>"$T/err")
  grep -q 'COMMIT githooks/post-checkout' "$T/err" || fail 'no warning about committing'
  git add githooks && git commit -qm hook
  quiet git worktree add "$T/wt2" -b b
  quiet worktree-db check "$T/wt2"
  # Relative and ignored, like Husky: it could never run in a new worktree
  mkdir -p .husky/_ && echo '*' > .husky/_/.gitignore
  git config core.hooksPath .husky/_
  must_fail 'which Git ignores' worktree-db install
  # From the global configuration: it would affect every repository
  git config --unset core.hooksPath
  cp "$GIT_CONFIG_GLOBAL" "$T/global"
  export GIT_CONFIG_GLOBAL="$T/global"
  git config --global core.hooksPath "$T/global hooks"
  must_fail 'every repository' worktree-db install
  [[ ! -e "$T/global hooks" ]] || fail 'installed globally'
}

test_hook_fails_without_the_tool() {
  hooked_repo
  export PATH="$clean_path"
  if command -v worktree-db >/dev/null; then fail 'the tool is installed on this machine, so this test cannot run'; fi
  must_fail 'not on PATH' git worktree add "$T/wt" -b a
}

# ---------------------------------------------------------------- neon, against a stub

neon_repo() {
  export NEON_STUB_DIR="$T/neon" NEON_PROJECT_ID=proj-1
  mkdir "$NEON_STUB_DIR"
  hooked_repo --backend neon
}
neon_branches() { grep -vx main "$NEON_STUB_DIR/branches" || true; }

test_neon_create_check_clean() {
  local name
  neon_repo
  git worktree add "$T/My wt" -b a >"$T/out" 2>&1
  name="$(neon_branches)"
  [[ "$name" =~ ^wt_my_wt_[0-9a-f]{8}_[0-9a-f]{16}$ ]] || fail "bad branch name: $name"
  [[ "$(url_of "$T/My wt" .env.neon)" == *"x=$name" ]] || fail 'bad env file'
  [[ "$(mode_of "$T/My wt/.env.neon")" == 600 ]] || fail 'bad mode'
  [[ -z "$(git -C "$T/My wt" status --porcelain)" ]] || fail 'env file not ignored'
  ! grep -q PASSWORD-ON-STDOUT "$T/out" || fail 'password printed'
  grep -Eq "^branches create .*--expires-at 20[0-9-]+T[0-9:]+Z --schema-only$" "$NEON_STUB_DIR/calls" || fail 'not schema-only with expiry'
  must_fail 'cannot connect' worktree-db check "$T/My wt" # stub.invalid does not resolve
  [[ "$(worktree-db list)" == "ok"$'\t'"$name"* ]] || fail 'list'
  git worktree remove "$T/My wt"
  [[ "$(worktree-db list)" == "orphan"$'\t'"$name"* ]] || fail 'list does not show the orphan'
  quiet worktree-db clean "$T/My wt"
  [[ -z "$(neon_branches)" ]] || fail 'branch still exists'
  must_exit 3 'nothing matched' worktree-db clean "$T/My wt"
}

test_neon_check_connects() {
  neon_repo
  export NEON_STUB_URL="postgresql://$agent:${PGPASSWORD:-p%40ss}@$PGHOST:$PGPORT/$template"
  quiet git worktree add "$T/wt" -b a
  quiet worktree-db check "$T/wt"
  echo main > "$NEON_STUB_DIR/branches"
  must_fail 'not usable: absent' worktree-db check "$T/wt"
}

test_neon_options() {
  neon_repo
  NEON_COPY_DATA=1 NEON_PARENT_BRANCH=dev NEON_DATABASE_NAME=app NEON_ROLE_NAME=low quiet git worktree add "$T/wt" -b a
  grep -q '^branches create .*--parent dev' "$NEON_STUB_DIR/calls" || fail 'parent not passed'
  ! grep -q -- --schema-only "$NEON_STUB_DIR/calls" || fail 'schema-only although data was requested'
  grep -q '^connection-string .*--database-name app --role-name low' "$NEON_STUB_DIR/calls" || fail 'database or role not passed'
}

test_neon_refuses_unset_project_and_stale_branch() {
  local name
  neon_repo
  (unset NEON_PROJECT_ID; must_fail 'NEON_PROJECT_ID is not set' git worktree add "$T/no" -b no)
  quiet git worktree add "$T/wt" -b a
  name="$(neon_branches)"
  git worktree remove "$T/wt"
  must_fail 'already exists (stale' git worktree add "$T/wt" -b b
  [[ ! -e "$T/wt/.env.neon" ]] || fail 'env file points to the stale branch'
  [[ "$(neon_branches)" == "$name" ]] || fail 'stale branch was touched'
}

test_neon_failures_leave_nothing() {
  neon_repo
  export NEON_STUB_FAIL='branches list'
  must_fail 'cannot read the neon databases' git worktree add "$T/a" -b a
  must_fail 'cannot read the neon databases' worktree-db clean "$T/a"
  export NEON_STUB_FAIL='branches create'
  must_fail 'could not create' git worktree add "$T/b" -b b
  export NEON_STUB_FAIL='connection-string'
  must_fail 'rolled back' git worktree add "$T/c" -b c
  export NEON_STUB_FAIL='' NEON_STUB_URL='not a url'
  must_fail 'rolled back' git worktree add "$T/d" -b d
  [[ -z "$(neon_branches)" ]] || fail "branches left: $(neon_branches)"
  [[ -z "$(ls "$T"/*/.env.neon 2>/dev/null)" ]] || fail 'env file left'
}

test_neon_clean_reports_failed_delete() {
  neon_repo
  quiet git worktree add "$T/wt" -b a
  export NEON_STUB_FAIL='branches delete'
  must_fail 'could not delete' worktree-db clean "$T/wt"
  [[ -f "$T/wt/.env.neon" ]] || fail 'env file deleted although the branch remains'
}

# ---------------------------------------------------------------- runner

if [[ $# -gt 0 ]]; then tests="$*"; else tests="$(declare -F | sed -n 's/^declare -f \(test_.*\)/\1/p')"; fi
passed=0 failed=0
for name in $tests; do
  T="$work/$name"
  mkdir "$T"
  set +e
  (trap - EXIT; set -e; "$name") </dev/null
  status=$?
  set -e
  if [[ "$status" == 0 ]]; then
    passed=$((passed + 1)); echo "ok   $name"
  else
    failed=$((failed + 1)); echo "FAIL $name"
    [[ -z "${VERBOSE:-}" || ! -f "$T/log" ]] || sed 's/^/    | /' "$T/log"
  fi
done
echo "$passed passed, $failed failed"
[[ "$failed" == 0 && "$passed" -gt 0 ]]
