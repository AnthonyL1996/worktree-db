# worktree-db

One Postgres database or [Neon](https://neon.com) branch per Git worktree, so that several coding agents can run migrations and tests at the same time without sharing data.

It is one Bash script and one thin Git hook. `git worktree add` creates the database and writes its URL to an env file. `worktree-db clean` deletes both.

**Status:** not yet released. The Postgres part is tested on Postgres 16. The Neon part has only run against a stub CLI, **never against a live Neon project**. See [What is not tested](#what-is-not-tested).

## Quick start (Postgres)

You need Bash, Git 2.18 or newer, and the Postgres client programs `psql`, `createdb` and `dropdb`.

1. Put the script on your `PATH`:

   ```bash
   git clone https://github.com/AnthonyL1996/worktree-db
   mkdir -p ~/.local/bin
   ln -s "$PWD/worktree-db/worktree-db" ~/.local/bin/worktree-db
   ```

2. Once per server, as an administrator, create a plain role and a template database:

   ```sql
   CREATE ROLE agent LOGIN CREATEDB;   -- not a superuser
   CREATE DATABASE app_template OWNER agent;
   ```

   If the server asks for a password, set one and put it in `~/.pgpass`. Then run your migrations against `app_template`. Use invented or sanitised data only.

3. In your repository:

   ```bash
   export PGUSER=agent
   worktree-db install
   git worktree add ../lane-1 -b lane-1
   worktree-db check ../lane-1 && echo "ready for a worker"
   ```

`../lane-1/.env.localdb` now holds `DATABASE_URL=postgresql://agent@127.0.0.1:5432/wt_lane_1_...`. Load it with your dotenv library. It is not a shell script: a Neon URL contains `&`.

When the work is done:

```bash
worktree-db clean ../lane-1
git worktree remove ../lane-1
```

The other order works too, if you run `clean` from inside the repository.

**Always run `check` before you start a worker.** If the hook fails, `git worktree add` exits with an error, but Git still leaves the worktree on disk.

## Quick start (Neon)

Install and sign in to the [Neon CLI](https://neon.com/docs/cli), then:

```bash
export NEON_PROJECT_ID=your-project-id
worktree-db install --backend neon
git worktree add ../lane-1 -b lane-1
```

The URL goes to `.env.neon`. `check` also needs `psql`.

## Commands

| Command | What it does |
|---|---|
| `worktree-db install [--backend postgres\|neon]` | Installs the `post-checkout` hook and saves the backend, if given. Respects `core.hooksPath`. Never overwrites a hook: it prints the lines to merge and fails. Safe to run again. |
| `worktree-db create [path]` | Creates the database for a linked worktree. Default: the current one. |
| `worktree-db check [path]` | Exits with 0 only if the env file holds the expected URL and the database accepts a connection. |
| `worktree-db list` | One tab-separated line per worktree: state, name, path, note. |
| `worktree-db clean <path>` | Deletes the database and env file of that worktree. Fails with exit code 3, and only then 3, if there is neither a database nor an env file for that path. |

States in `list`:

- `ok`: the database and an env file exist. `list` does not connect or compare the URL. Use `check` for that.
- `missing`: the database or the env file is missing. The note says which.
- `orphan`: a database made by this clone whose worktree is gone. The path is unknown on Neon, and on Postgres if someone changed the comment.

Control characters in paths are printed as `\xNN`.

`clean` exits with 1 for every other failure. That includes a missing database whose env file still exists, because the server settings may be wrong. If the worktree is gone too, the tool cannot tell wrong settings from "already cleaned", and you get 3.

`list` shows what is on the server that your settings point to now.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `WORKTREE_DB_BACKEND` | `git config worktree-db.backend`, then `postgres` | `postgres` or `neon` |
| `PGUSER` | none, required | A non-superuser role with `CREATEDB` that owns the template |
| `PGHOST`, `PGPORT` | `127.0.0.1`, `5432` | One host or socket directory. Not a list. |
| `PG_TEMPLATE_DB` | `app_template` | Database to copy |
| `WORKTREE_DB_ALLOW_SUPERUSER` | unset | `1` accepts a superuser role |
| `NEON_PROJECT_ID` | none, required for Neon | Neon project |
| `NEON_PARENT_BRANCH` | the project's default branch | Branch to copy |
| `NEON_COPY_DATA` | unset | `1` copies rows too. Never use it with production data. |
| `NEON_DATABASE_NAME`, `NEON_ROLE_NAME` | chosen by the CLI | Needed if the choice is ambiguous |

The Postgres URL holds no password and no SSL options. Your application must get those elsewhere, for example from `~/.pgpass` and `PGSSLMODE`. With a socket directory, the host is percent-encoded. `libpq` accepts that, but some other drivers do not.

## How it decides what is yours

- A random ID in `.git/worktree-db/id` identifies the clone.
- The name comes from that ID and the physical path of the worktree: `wt_<directory name>_<clone>_<hash>`, at most 61 characters. All commands use the same function.
- Two clones made with `git clone` therefore do not share a database, even at the same path on two machines that use one server.
- **A copy of the `.git` directory has the same ID** (`cp -a`, a restored backup, a container or disk image). Then only the path tells the copies apart: at the same path on one server they share a name, and `list` in one shows databases of the other as orphans. If you keep both, run `rm .git/worktree-db/id` in the new copy before you use it. It gets a new ID on the next `create`. If the copy replaces the original, keep the ID.
- Each Postgres database also carries a comment with the clone ID and path. `clean` deletes nothing unless that comment matches. Neon has no comment, so there the name decides.

If you delete a clone, its databases stay behind and no other clone can list them. Find them with:

```sql
SELECT datname, shobj_description(oid, 'pg_database') FROM pg_database WHERE datname LIKE 'wt\_%';
```

## Limits

**Postgres**

- `createdb -T` fails while anything is connected to the template. Close your migration tool and `psql` sessions first.
- Every worktree gets a full copy of the template. Keep it small.
- `clean` fails while something is connected to the database. Stop the worker first.

**Neon** (from the [schema-only](https://neon.com/docs/guides/branching-schema-only) and [plans](https://neon.com/docs/introduction/plans.md) pages, checked 2026-12-27)

- Schema-only branches are the default here. They copy no rows, so **migration history is empty** (`_prisma_migrations`, `flyway_schema_history` and so on). Baseline your migration tool first, or copy a sanitised parent with `NEON_COPY_DATA=1`.
- Each one counts as a root branch. A project may have 3 on Free, 5 on Launch and 25 on Scale, including `main`. That leaves 2, 4 or 24 worktrees.
- Neon describes schema-only branches as beta.
- The tool sets branches to expire after 7 days. A longer job loses its database.

**Git**

- `git worktree add --no-checkout` and `--orphan` do not run the hook. Run `worktree-db create` yourself.
- After `git worktree move`, clean the **old** path, delete the env file in the new one, and run `create`.
- With a relative `core.hooksPath`, commit the hook. New worktrees only contain committed files.
- If Git ignores that directory, as with Husky, or if the path comes from your global Git config, `install` refuses and explains the options.
- On a case-insensitive disk, copy the path from `worktree-db list`.
- Paths with a newline are not supported.
- If the tool is killed with `SIGKILL`, or the machine stops, a half-made database can remain. `create` then refuses, and `clean` prints the command to delete it if it was not marked yet.

## Security notes

- This separates workers from each other's **mistakes**. It is not a security boundary.
- An agent role can reach and drop every database that it owns, including those of other workers and the template. Use a separate server or container per worker if you do not trust them.
- The tool refuses a role that is a superuser or belongs to one. It also refuses `pg_execute_server_program`, `pg_write_server_files` and `pg_read_server_files`, direct or inherited: they reach the server's own files or programs.
- This is not a full audit. For example, on Postgres 15 and older, do not give the role `CREATEROLE`: it could grant itself those roles.
- The comment on a database is a claim by whoever owns it. `list` shows its path only if it fits the name.
- The worker can read its env file. The file has mode 0600 and is listed in `.git/info/exclude`. A Neon URL contains a password.
- By default, the Neon CLI picks the role. That is `neondb_owner` if there are several. Set `NEON_ROLE_NAME` to use one with fewer rights.

## Alternatives

- Neon has its own [guide for worktrees and branches](https://neon.com/guides/git-worktrees-neon-branching), also built on a `post-checkout` hook.
- [PGlite](https://github.com/electric-sql/pglite) runs Postgres inside a JavaScript process, for one connection at a time. That may be enough for unit tests.
- Neon's [local control plane](https://github.com/neondatabase/neon/blob/main/control_plane/README.md) is a tool for its developers. Its README says that it is not suitable for production.

## Tests

```bash
pip install -r tests/requirements.txt   # ShellCheck
tests/lint.sh
tests/run.sh       # starts and stops its own temporary Postgres on port 5601
tests/mutate.py    # breaks the tool on purpose and expects a red suite each time
```

`tests/run.sh` uses the server in `PGHOST` instead, if set. It then needs an administrator role (`TEST_PGADMIN`, default `postgres`). It creates a role and databases there, and removes them. Do not point it at a server that matters. Set `TEST_PGPORT` to use another port.

### What is not tested

- **Neon has never been run live.** The stub follows the documented CLI commands. It cannot show that the real service behaves the same way.
- macOS and its Bash 3.2. The script avoids newer Bash features, and CI has a macOS job, but that job has not run yet.
- Postgres versions other than 16, SSL connections, IPv6 and Windows.

## Licence

[MIT](LICENSE). The hooks started as templates in [not-for-humans](https://github.com/AnthonyL1996/not-for-humans), a playbook for running coding agents.
