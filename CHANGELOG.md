# Changelog

## Unreleased

This will become 0.1.0. Nothing has been released yet.

### Added

- `install`, `create`, `check`, `list` and `clean` commands for Postgres and Neon.
- A thin `post-checkout` hook that calls `worktree-db create` for new linked worktrees.
- A test suite, a stub Neon CLI and a mutation script.

### Changed from the templates in not-for-humans

- One naming function replaces the copies in each hook and in the cleanup script. Names now include a random ID per clone. **Databases and branches made by the old templates are not recognised: delete them by hand.**
- `clean` fails with exit code 3 when nothing matched. The old script reported success.
- `install` never overwrites an existing hook.
- A failed or interrupted `create` removes what it made.
- Superuser roles are refused, and so are roles that can run programs or use files on the server.
- `list` ignores comments and names that the tool could not have written, and prints control characters escaped.
- The notes on migration history and busy templates are back.
