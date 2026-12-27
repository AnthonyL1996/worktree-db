#!/usr/bin/env python3
"""Break the tool on purpose and confirm that the suite notices.

Usage: tests/mutate.py [mutation name ...]

Each entry replaces one piece of text in a copy of worktree-db and names the test
that must then fail. A mutation counts as caught only if the copy is still valid
Bash and that named test reports FAIL. The unbroken tool must pass the same tests first.
"""
import os
import pathlib
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
TOOL = HERE.parent / "worktree-db"

# name, text to replace (must occur exactly once), replacement, test that must fail
MUTATIONS = [
    ("superuser guard removed", '"$super" != f && ', "-n '' && ", "test_refuses_superuser"),
    ("superuser membership ignored", "WHERE pg_has_role(current_user, oid, 'MEMBER')",
     "WHERE rolname = current_user", "test_refuses_superuser"),
    ("PGUSER falls back to postgres", "postgres_setup() {\n", 'postgres_setup() {\n  : "${PGUSER:=postgres}"\n',
     "test_refuses_without_pguser"),
    ("stale check removed (postgres)", '[[ "$state" == absent ]] ||\n    die "$NAME already exists',
     'true ||\n    die "$NAME already exists', "test_refuses_stale_database"),
    ("stale check removed (neon)", '[[ "$state" == absent ]] ||\n    die "$NAME already exists',
     'true ||\n    die "$NAME already exists', "test_neon_refuses_unset_project_and_stale_branch"),
    ("clean ignores a missing database", 'absent) nothing_matched', 'absent) exit 0; nothing_matched',
     "test_clean_fails_when_nothing_matched"),
    ("clean accepts the main checkout", 'is_linked || die "$ROOT is the main checkout. Refusing',
     'true || die "$ROOT is the main checkout. Refusing', "test_clean_refuses_main_checkout"),
    ("clean widens a subdirectory", 'if [[ "$top" == "$ROOT" ]]; then', 'if [[ -n "$top" ]]; then ROOT="$top"',
     "test_clean_never_widens_a_subdirectory_to_its_worktree"),
    ("clean ignores the ownership comment", '    *) die "$NAME exists, but its comment', '    *) : "$NAME exists, but its comment',
     "test_clean_refuses_a_database_it_did_not_mark"),
    ("clean leaves the env file", '  remove_env_file || die "deleted', '  true || die "deleted',
     "test_clean_deletes_database_and_env_file"),
    ("every clone has the same ID", 'REPO_ID="$(cat "$file")"', 'REPO_ID=00000000000000000000000000000000', "test_two_clones_on_one_server"),
    ("logical instead of physical paths", '(cd "$1" 2>/dev/null && pwd -P)', '(cd "$1" 2>/dev/null && pwd -L)',
     "test_same_worktree_through_different_paths"),
    ("name too long for Postgres", 'slug="${slug:0:32}"', 'slug="${slug:0:60}"', "test_awkward_names"),
    ("URL not encoded", '$(urlencode "$PGUSER")@', "$PGUSER@", "test_user_and_socket_directory_in_url"),
    ("neon delete does nothing", 'neon_delete() { neon branches delete "$NAME" --project-id "$NEON_PROJECT_ID" >/dev/null; }',
     "neon_delete() { :; }", "test_neon_create_check_clean"),
    ("neon delete failure hidden", '--project-id "$NEON_PROJECT_ID" >/dev/null; }',
     '--project-id "$NEON_PROJECT_ID" >/dev/null || true; }', "test_neon_clean_reports_failed_delete"),
    ("neon password printed", 'neon branches create "${args[@]}" >/dev/null', 'neon branches create "${args[@]}"',
     "test_neon_create_check_clean"),
    ("install overwrites hooks", 'if [[ -e "$hook" || -L "$hook" ]]; then', 'rm -f "${hook:?}"; if false; then',
     "test_install_never_overwrites"),
    ("install ignores core.hooksPath", 'dir="$configured"', 'dir="$COMMON/hooks"', "test_install_respects_hooks_path"),
    ("env file readable by others", "umask 077", "umask 022", "test_env_file_is_private"),
    ("rollback removed (postgres)", "  trap rollback EXIT\n", "", "test_rolls_back_when_the_env_file_cannot_be_written"),
    ("rollback removed (neon)", "  trap rollback EXIT\n", "", "test_neon_failures_leave_nothing"),
    ("signals ignored after creation", "trap 'INTERRUPTED=1' INT TERM HUP", "trap ':' INT TERM HUP",
     "test_rolls_back_when_interrupted"),
    ("rollback deletes a database it did not create", "  trap rollback EXIT\n", "  CREATED=1\n  trap rollback EXIT\n",
     "test_failed_create_never_deletes_what_another_process_made"),
    ("hook succeeds without the tool", "Do not start a worker here.\" >&2\n  exit 1", "Do not start a worker here.\" >&2\n  exit 0",
     "test_hook_fails_without_the_tool"),
    ("check does not connect", '"${BACKEND}_reachable" || die', "true || die", "test_check_notices_problems"),
    ("decoding interprets backslashes", '  local rest="$1" hex\n', '  printf \'%b\' "${1//%/\\\\x}"; return\n  local rest="$1" hex\n',
     "test_urldecode_decodes_percent_pairs_only"),
    ("list passes on any comment", "~ '^(/|[A-Za-z0-9._~-]|%[0-9A-F]{2})+$'", "IS NOT NULL",
     "test_list_cannot_be_forged_through_a_comment"),
    ("list passes on any database name", " AND datname ~ '^wt_[a-z0-9_]+$'", "", "test_list_cannot_be_forged_through_a_comment"),
    ("list believes the path in a comment", '&& "$NAME" == "$name" ]]', "]]", "test_list_cannot_be_forged_through_a_comment"),
    ("control characters printed raw", "    *[[:cntrl:]]* | ", "    no-such-text | ", "test_control_characters_in_paths_are_printed_escaped"),
    ("C1 control characters printed raw", "      C2[89]*)", "      no-such-text)", "test_control_characters_in_paths_are_printed_escaped"),
    ("server program and file roles allowed", "bool_or(rolsuper OR rolname IN\n  ('pg_execute_server_program', 'pg_write_server_files', 'pg_read_server_files'))",
     "bool_or(rolsuper)", "test_refuses_superuser"),
    ("clean exits 1 when nothing matched", "Nothing was deleted.\"\n  exit 3", "Nothing was deleted.\"\n  exit 1",
     "test_clean_fails_when_nothing_matched"),
    ("clean exits 3 although an env file exists", 'if [[ -e "$ROOT/$ENV_FILE" || -L "$ROOT/$ENV_FILE" ]]; then\n    die "$1, but', 'if false; then\n    die "$1, but',
     "test_clean_fails_when_nothing_matched"),
    ("marker compared by prefix only", "WHEN c = :'marker'", "WHEN left(c, 58) = left(:'marker', 58)",
     "test_clean_refuses_a_database_it_did_not_mark"),
    ("hook runs on every checkout", """case "${1:-}" in '' | *[!0]*) exit 0 ;; esac""", ":", "test_hook_ignores_other_checkouts"),
    ("noclobber removed", "    umask 077\n    set -C\n", "    umask 077\n", "test_env_file_that_appears_during_create"),
    ("Git variables of the caller obeyed", "unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR", "unset GIT_COMMON_DIR", "test_ignores_misleading_environment"),
    ("PGHOSTADDR obeyed", "unset PGHOSTADDR PGSERVICE", "unset PGSERVICE", "test_ignores_misleading_environment"),
    ("PGSERVICE obeyed", "unset PGHOSTADDR PGSERVICE PGSERVICEFILE", "unset PGHOSTADDR", "test_ignores_misleading_environment"),
    ("rollback keeps the env file", '[[ -z "$ENV_WRITTEN" ]] || remove_env_file', "true || remove_env_file",
     "test_rolls_back_a_half_written_env_file"),
    ("newline paths accepted", "*$'\\n'*) die 'paths that", "no-such-text) die 'paths that", "test_refuses_newline_in_path"),
    ("check accepts a symlinked env file", '[[ -f "$file" && ! -L "$file" ]]', '[[ -f "$file" ]]', "test_check_notices_problems"),
    ("repository ID not atomic", 'ln "$tmp" "$dir/id" 2>/dev/null || true', 'sleep 0.$((RANDOM % 5 + 4)); cp "$tmp" "$dir/id"',
     "test_six_parallel_worktrees"),
]


def run(tool, tests):
    env = dict(os.environ, WORKTREE_DB_TOOL=str(tool))
    result = subprocess.run([str(HERE / "run.sh"), *tests], env=env, text=True, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
    return result.returncode, result.stdout


def main():
    if not os.environ.get("PGHOST"):  # one server for the whole run
        script = str(HERE / "with-postgres.sh")
        os.execv(script, [script, sys.executable, *sys.argv])

    wanted = sys.argv[1:]
    unknown = set(wanted) - {m[0] for m in MUTATIONS}
    if unknown:
        sys.exit(f"unknown mutation: {sorted(unknown)}")
    chosen = [m for m in MUTATIONS if not wanted or m[0] in wanted]

    code, output = run(TOOL, sorted({m[3] for m in chosen}))
    if code != 0:
        sys.exit(f"The unbroken tool fails, so mutations prove nothing:\n{output}")

    source, survived = TOOL.read_text(), 0
    with tempfile.TemporaryDirectory() as folder:
        broken = pathlib.Path(folder) / "worktree-db"
        for name, old, new, test in chosen:
            if source.count(old) != 1:
                sys.exit(f"{name}: the text to replace occurs {source.count(old)} times. Update tests/mutate.py.")
            broken.write_text(source.replace(old, new))
            broken.chmod(0o755)
            subprocess.run(["bash", "-n", str(broken)], check=True)
            code, output = run(broken, [test])
            if code != 0 and f"FAIL {test}" in output:
                print(f"caught    {name}  ({test})", flush=True)
            else:
                survived += 1
                print(f"SURVIVED  {name}  ({test})\n{output}", flush=True)
    print(f"{len(chosen) - survived} of {len(chosen)} mutations caught")
    sys.exit(1 if survived else 0)


main()
