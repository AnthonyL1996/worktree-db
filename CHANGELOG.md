# Changelog

## Unreleased

This will become 0.1.0. Nothing has been released yet.

### Added

- `install`, `create`, `check`, `list` and `clean` commands for Postgres and Neon.
- A thin `post-checkout` hook that calls `worktree-db create` for new linked worktrees.
- A test suite, a stub Neon CLI and a mutation script.

### Changed from the templates in not-for-humans

- One naming function replaces the copies in each hook and in the cleanup script. Names now include a random ID per clone. **Databases and branches made by the old templates are not recognised: delete them by hand.**
- `clean` fails when nothing matched. The old script reported success.
- `install` never overwrites an existing hook.
- A failed or interrupted `create` removes what it made.
- Superuser roles are refused.
- The notes on migration history and busy templates are back.
