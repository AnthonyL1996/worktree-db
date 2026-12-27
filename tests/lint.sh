#!/usr/bin/env bash
# Static checks. Needs shellcheck: pip install -r tests/requirements.txt
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
bash -n worktree-db
shellcheck worktree-db tests/*.sh tests/stub-neon
# The hook that install writes, and the lines that it tells people to merge
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT
sed -n "/<<'HOOK'\$/,/^HOOK\$/p" worktree-db | sed '1d;$d' > "$tmp/hook"
{ echo '#!/bin/sh'; sed -n "/<<'HELP'\$/,/^HELP\$/p" worktree-db | sed -n '/^  case/,/^  esac/p'; } > "$tmp/merge"
[[ "$(wc -l < "$tmp/hook")" -gt 10 && "$(wc -l < "$tmp/merge")" -gt 5 ]] || { echo 'could not extract the hook' >&2; exit 1; }
shellcheck "$tmp/hook" "$tmp/merge"
# Features that bash 3.2 (macOS) does not have. This is a word search, not a real run on 3.2.
if grep -nE 'declare -A|local -A|mapfile|readarray|\$\{[a-zA-Z_]+(,,|\^\^|@[A-Z])|&>>|\|&|coproc|local -n|wait -n|EPOCH' worktree-db tests/*.sh | grep -vE '^tests/lint.sh|^[^:]+:[0-9]+:[[:space:]]*#'; then
  echo 'needs a newer bash than 3.2' >&2
  exit 1
fi
echo 'lint ok'
