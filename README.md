# Beads Dolt

Dolt server that stores one Beads database per project and pushes changes to GitHub.

Fork this repository for your own server and keep that fork private. Once the server is running, its git history contains an SQL dump of every database. This repository does not.

It runs in Docker and checks for changes every 30 minutes.

## 📑 Contents

- [Requirements](#-requirements)
- [Installation](#-installation)
- [Databases](#-databases)
- [Usage](#-usage)
- [Configuration](#-configuration)
- [Architecture](#-architecture)
- [License](#-license)

## 📦 Requirements

- [Docker](https://docs.docker.com/get-started/get-docker/) with the `docker compose` command
- [Git](https://git-scm.com/downloads)
- [GNU Make](https://www.gnu.org/software/make/)
- [Beads](https://github.com/gastownhall/beads/blob/main/docs/getting-started/installation.md) (`bd`)
- A [fine-grained GitHub token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens#creating-a-fine-grained-personal-access-token) or an [SSH key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh) that can push to your fork

## 🔧 Installation

Pick how sync pushes to your Git remote, then [start the server](#start-the-server). GitHub accepts a token only over HTTPS and an SSH key only over SSH, so the clone URL and the credential go together. HTTPS with a token works for GitHub only. SSH with a key works for any Git server, such as GitHub, GitLab, or a local one. With both set, sync uses the token for GitHub URLs and the key for every other host.

### Install and push via HTTPS

1. Fork this repository and clone your fork over HTTPS.

```bash
git clone https://github.com/<you>/beads-dolt.git
cd beads-dolt
```

2. Create a [fine-grained personal access token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens#creating-a-fine-grained-personal-access-token) for your profile. Open [Generate new token](https://github.com/settings/personal-access-tokens/new), or go to **Settings** → **Developer settings** → **Personal access tokens** → **Fine-grained tokens** → **Generate new token**.

| Field | Value |
| --- | --- |
| **Token name** | Any name, such as `beads-dolt-sync` |
| **Expiration** | Your choice. Sync stops fetching and pushing when the token expires |
| **Resource owner** | Your profile |
| **Repository access** | **Only select repositories**, then your fork |
| **Permissions** | **Contents**: **Read and write** |

Click **Generate token** and copy the token.

3. Create `.env` and set `GITHUB_TOKEN` to the token. Git ignores this file.

```bash
cp .env.example .env
```

[`docker-compose.yml`](docker-compose.yml) loads `.env` into the container. [`gh`](https://cli.github.com/) in the container gives the token to git over HTTPS. A GitHub clone with an SSH `origin` works too, because sync switches it to HTTPS.

Continue with [Start the server](#start-the-server).

### Install and push via SSH

1. Fork this repository and clone your fork over SSH.

```bash
git clone git@github.com:<you>/beads-dolt.git
cd beads-dolt
```

To switch an existing HTTPS clone, run `git remote set-url origin git@<host>:<owner>/<repo>.git`.

2. Create `.ssh` in the clone and copy the private key into it as `id_ed25519`, `id_rsa`, or `id_ecdsa`. The [SSH key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh) must be able to push to your fork. [`docker-compose.yml`](docker-compose.yml) mounts that directory into the container, and git ignores it.

3. Trust the Git server. The container trusts `github.com` and `gitlab.com`. For any other host, add its host key.

```bash
ssh-keyscan -p <port> <host> >> .ssh/known_hosts
```

`<host>` and `<port>` are the Git server's address and SSH port.

Without `GITHUB_TOKEN`, sync uses the key for GitHub too. Continue with [Start the server](#start-the-server).

### Start the server

1. Start the server.

```bash
make start
```

2. Load the databases from `backups/`. A new fork has none yet, and a database the server already serves is left as it is.

```bash
make restore
```

3. Check that the server is up.

```bash
make test
```

This runs inside the container. A running server prints `✅ Dolt is serving on port 3307`. `make databases` lists what it is serving.

4. Connect each project by following [Switch an existing project](#switch-an-existing-project). One project uses one database.

## 📚 Databases

[`bin/sync.sh`](bin/sync.sh) rewrites the table between the markers from the databases this server is serving. A repository is filled in from the first value it finds: `sync.remote`, `github.repo`, `gitlab.repo`, a Dolt remote named `origin`, a route, or a repo path. Edit the text outside the markers. The next sync replaces the table.

<!-- databases:start -->
| Database | Issue prefix | Repository |
| --- | --- | --- |
<!-- databases:end -->

## 💻 Usage

| Command | Description |
|---------|-------------|
| `make start` | Start the server in the background |
| `make test` | Check that the server is accepting connections |
| `make stop` | Stop and remove the container |
| `make build` | Build the Docker image |
| `make rebuild` | Build from scratch (no cache) |
| `make restart` | Stop then start |
| `make shell` | Open a bash shell in the container |
| `make mysql` | Connect to the dolt server via mysql |
| `make logs` | Tail the sync log |
| `make sync` | Run one sync cycle now, without waiting for `SYNC_INTERVAL`. The output also goes to the sync log |
| `make databases` | List each database, its issue prefix, and its repository URL when one is stored |
| `make issues` | List issues in every database |
| `make issues DB=<database>` | List issues in one database |
| `make stats` | Print a table of issue counts for every database, by status, priority, and total |
| `make purge DB=<database>` | Drop one database after you type its name |
| `make db-rename` | Ask which database to rename, the new name, and an optional repository. Confirmation defaults to no |
| `make restore` | Load every database in `backups/` that the server is not serving |
| `make restore DB=<database>` | Load one database from `backups/<database>.sql` |

`make purge` also deletes the database's backup under `backups/`, so `make restore` can't bring it back. `make db-rename` stops the server while it renames, and the issue prefix stays the same. To turn off colors in `make issues`, set `NO_COLOR`.

| Command | Description |
| --- | --- |
| `bd dolt show` | Print the mode and connection. Embedded mode prints `Mode: embedded` |
| `bd dolt commit` | Commit pending Beads changes |
| `bd dolt push` | Push the project's database to its Dolt remote |
| `bd dolt pull` | Pull the project's database from its Dolt remote |

`bd dolt set` and `bd dolt test` run after the project has left embedded mode. Until then they exit with `not supported in embedded mode (no Dolt server)`.

### Switch an existing project

Run this in the project directory.

```bash
# Save the issues. The next section deletes the embedded database.
bd export --all -o .beads/issues.jsonl
git add .beads/issues.jsonl
git commit -m "backup beads issues before moving to the dolt server"

# Project names. Use host.docker.internal for SERVER_HOST from another container.
PREFIX=$(bd config get issue_prefix)
DB_PREFIX=beads_
DATABASE="${DB_PREFIX}${PREFIX}"
SERVER_HOST=127.0.0.1
SERVER_PORT=3307

# Move the project onto this server.
bd init --reinit-local --server --external \
  --server-host "$SERVER_HOST" \
  --server-port "$SERVER_PORT" \
  --server-user root \
  --database "$DATABASE" \
  --prefix "$PREFIX" \
  --skip-agents \
  --non-interactive \
  --destroy-token="DESTROY-${PREFIX}"

# Load the saved issues.
bd import .beads/issues.jsonl
bd dolt show
```

After the import, `.beads/issues.jsonl` can be deleted from the project. The issues now live on this server.

Optional: keep `.beads/issues.jsonl` updating in the project as an extra backup. This is not recommended, because agents can still read the exported file and waste tokens on it. The server already writes every database to `backups/`.

```bash
bd config set export.auto true
bd config set export.git-add true
```

### Restore a database

Each sync writes an SQL dump of every database to `backups/<database>.sql`, one `INSERT` per table with one row per line, and git commits only the rows that changed. The dump leaves out the rows of the `events` table, Beads' change log, which holds a full copy of an issue for every update and would push large databases past GitHub's 100 MB file limit. Restore loads a dump into the running server, so no restart is needed. It restores the issues, comments, labels and dependencies, but not the change log or the Dolt commit history.

```bash
make restore DB=<database>
```

`<database>` is a file name under `backups/` without `.sql`, such as `beads_pl`. A database the server already serves is refused with `Database <database> is already served. Not restored.` Drop it first with `make purge DB=<database>` only if the backup should replace it, because purge also deletes `backups/<database>.sql`. Copy that file out of the way before the purge. A name with no backup prints `No backup for <database> under backups/.`

## 🔩 Configuration

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `SYNC_INTERVAL` | No | `1800` | Seconds between sync cycles. 30 minutes. [`docker-compose.yml`](docker-compose.yml) passes it to [`bin/entrypoint.sh`](bin/entrypoint.sh). |
| `GITHUB_TOKEN` | For HTTPS | — | Fine-grained token for the git fetch and push over HTTPS. Required for [Install and push via HTTPS](#install-and-push-via-https), not used with an SSH key. Set it in `.env`. With no token and no SSH key the server runs and sync commits locally, but nothing is pushed. |
| `BACKUP_KEEP` | No | `600` | Auto-sync commits kept in git history. Older ones are folded away, and their dumps survive only in the commit after them. |

Set each variable in `.env`, starting from [`.env.example`](.env.example). A variable in the shell overrides `.env` for one run, and `make restart` applies a change.

```bash
SYNC_INTERVAL=300 make start
```

`SYNC_SCHEDULE` is ignored.

The server listens on port `3307`. To change it, edit the port in [`docker-compose.yml`](docker-compose.yml), [`bin/entrypoint.sh`](bin/entrypoint.sh), and [`bin/sync.sh`](bin/sync.sh).

On startup the server writes `data/config.yaml`. That file holds logging, TLS, and the other [Dolt server configuration](https://docs.dolthub.com/sql-reference/server/configuration) options.

The commit author is `dev <dev@dolt.local>`. Change the `dolt config` lines in the [`Dockerfile`](Dockerfile) and rebuild.

From another container, Docker already resolves `host.docker.internal` to this machine:

```bash
bd dolt set host host.docker.internal
bd dolt set port 3307
bd dolt set user root
bd dolt set database <database>
```

Add a Dolt remote through the running server. `<remote-url>` is an address such as `https://doltremoteapi.dolthub.com/<org>/<database>` or `ssh://git@github.com:<org>/<database>.git`.

```sql
USE <database>;
CALL dolt_remote('add', 'origin', '<remote-url>');
SELECT * FROM dolt_remotes;
```

The sync cycle does not pull or push Dolt remotes. Use `bd dolt push` and `bd dolt pull` from the project.

`GITHUB_TOKEN` applies only to the sync. A private Dolt remote on an SSH URL uses the key in `.ssh`.

An install from before token support needs `make rebuild` to add `gh` to the image.

| Host | Container | Purpose |
| --- | --- | --- |
| `./data` | `/data` | Live databases, not committed, and server config |
| `.` | `/repo` | Git repository, including the committed backups in `backups/` |
| `.ssh` | `/home/dev/.ssh` | Optional SSH key and `known_hosts` for Git and Dolt remotes |
| [`bin/entrypoint.sh`](bin/entrypoint.sh) | `/usr/local/bin/entrypoint.sh` | Process entrypoint |
| [`bin/sync.sh`](bin/sync.sh) | `/usr/local/bin/sync.sh` | Sync script |

## 🧱 Architecture

```mermaid
flowchart LR
  client[Beads client] --> server[Dolt SQL server]
  server --> databases[data databases]
  loop[Sync loop] --> server
  server --> backups[backups folder]
  backups --> repo[Git repository]
  loop --> repo
  repo --> github[GitHub]
```

[`bin/entrypoint.sh`](bin/entrypoint.sh) starts the SQL server on port 3307 and serves each database directory under `data/`. [`bin/sync.sh`](bin/sync.sh) runs on startup and then every `SYNC_INTERVAL` seconds. For each database it makes a Dolt commit, writes the SQL dump to `backups/<database>.sql`, and runs garbage collection. Then it commits a dirty git tree and pushes when `main` is ahead of `origin/main`. Once there are more than `BACKUP_KEEP` auto-sync commits, the oldest ones are folded into the commit after them and the folded history is force-pushed. Local `main` moves to it only after the push succeeds. Your own commits are kept.

## 📄 License

[MIT](LICENSE)
