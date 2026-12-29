# Beads Dolt

Dolt server that stores one Beads database per project and pushes changes to GitHub.

It runs in Docker and checks for changes every 30 minutes by default.

Fork this repository for your own server and keep that fork private. Once the server is running, its git history contains an SQL dump of every database. This repository does not.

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

3. Run `make setup` and paste the token when it asks for `GITHUB_TOKEN`. Enter keeps every other value. It writes `.env`, which git ignores.

```bash
make setup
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

2. Create `.ssh` in the clone and copy the private key into it as `id_ed25519`, `id_rsa`, or `id_ecdsa`. The [SSH key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh) must be able to push to your fork and have no passphrase, because sync cannot ask for one. [`docker-compose.yml`](docker-compose.yml) mounts that directory into the container, and git ignores it. To keep the key in another directory, set [`SSH_DIR`](#-configuration).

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

2. Check that the server is up. Restore fails while the server is still starting.

```bash
make test
```

This runs inside the container. A running server prints `✅ Dolt is serving on port 3307`, or the port set in `DOLT_PORT`.

3. Load the databases from `backups/`. A new fork has none yet, and a database the server already serves is left as it is.

```bash
make restore
```

`make list` lists what the server is serving. The next sync adds the restored databases to the table under [Databases](#-databases).

4. Connect each project by following [Switch an existing project](#switch-an-existing-project). One project uses one database.

## 📚 Databases

[`bin/sync.sh`](bin/sync.sh) rewrites the table between the markers from the Beads databases this server is serving. Only a database with an `issue_prefix` in its `config` table is listed, committed and backed up. A repository is filled in from the first value it finds: `sync.remote`, `github.repo`, `gitlab.repo`, a Dolt remote named `origin`, a route, or a repo path. Edit the text outside the markers. The next sync replaces the table.

<!-- databases:start -->
| Database | Issue prefix | Repository |
| --- | --- | --- |
<!-- databases:end -->

## 💻 Usage

| Command | Description |
|---------|-------------|
| `make` / `make help` | List every command and its arguments |
| `make setup` | Write `.env`. Asks for each [setting](#-configuration) and keeps the current value on Enter |
| `make start` | Start the server in the background |
| `make test` | Check that the server is accepting connections |
| `make stop` | Stop and remove the container |
| `make build` | Build the Docker image |
| `make rebuild` | Build from scratch (no cache), then start |
| `make restart` | Stop then start |
| `make shell` | Open a bash shell in the container |
| `make mysql` | Connect to the dolt server via mysql |
| `make logs` | Tail the sync log |
| `make sync` | Run one sync cycle now, without waiting for `SYNC_INTERVAL`. The output also goes to the sync log |
| `make list` | List each database, its issue prefix, and its repository URL when one is stored |
| `make issues` | List issues in every database |
| `make issues DB=<database>` | List issues in one database |
| `make stats` | Print a table of issue counts for every database, by status, priority, and total |
| `make purge DB=<database>` | Drop one database after you type its name |
| `make db-rename FROM=<database> TO=<new name> [REPO=<url>]` | Rename a database (`beads_` is added to the new name when missing), and optionally set its repository, after a confirmation that defaults to no |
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

# Project names. For SERVER_HOST from another container, see Configuration.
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

Each sync writes an SQL dump of every changed database to `backups/<database>.sql`, with one row per line in `INSERT` statements that are split when they grow large, and git commits only the rows that changed. The dump leaves out the rows of the `events` table, Beads' change log, which holds a full copy of an issue for every update and would push large databases past GitHub's 100 MB file limit. Restore loads a dump into the running server, so no restart is needed. It restores the issues, comments, labels and dependencies, but not the change log or the Dolt commit history.

```bash
make restore DB=<database>
```

`<database>` is a file name under `backups/` without `.sql`, such as `beads_myproject`. A database the server already serves is refused with `Database <database> is already served. Not restored.` Drop it first with `make purge DB=<database>` only if the backup should replace it, because purge also deletes `backups/<database>.sql`. Copy that file out of the way before the purge, and copy it back before the restore. A name with no backup prints `No backup for <database> under <path>/backups.`

## 🔩 Configuration

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `GITHUB_TOKEN` | For HTTPS | — | Fine-grained token for the git fetch and push over HTTPS. Required for [Install and push via HTTPS](#install-and-push-via-https), not needed with an SSH key. When it is set, sync uses it for GitHub even if a key exists. With no token and no SSH key the server runs and sync commits locally, but nothing is pushed. |
| `DOLT_DATA_DIR` | No | `./data` | Host directory for the live databases, such as `/var/lib/dolt/data` on a dedicated partition. It must exist and be writable by uid 1000, otherwise the server does not start. Changing it does not move existing databases. A directory inside this clone other than `./data` must be added to `.gitignore`, otherwise sync commits and pushes the databases. |
| `BACKUP_REPO_DIR` | No | `.` | Host git repository that sync commits and pushes. It must be writable by uid 1000, otherwise sync cannot write the backups or commit. It holds `backups/<database>.sql`, and `make restore`, `make purge` and `make db-rename` use the backups there. A repository other than this clone gets the databases table only if its `README.md` has the `databases:start` and `databases:end` markers. |
| `SSH_DIR` | No | `./.ssh` | Host directory with the SSH private key and `known_hosts` for Git and Dolt remotes. A directory inside this clone other than `./.ssh` must be added to `.gitignore`, otherwise sync commits and pushes the key. |
| `ENTRYPOINT_SCRIPT` | No | `./bin/entrypoint.sh` | Host file that runs as the container's entrypoint. The server does not start when it is missing. |
| `SYNC_SCRIPT` | No | `./bin/sync.sh` | Host file that runs as the sync. The server does not start when it is missing. |
| `TMP_SIZE` | No | `2g` | Size of the container's `/tmp`, a RAM mount where sync prepares the dumps. |
| `DOLT_BIND_ADDRESS` | No | `127.0.0.1` | Host address the server is published on. The server's `root` user has no password, so any other address, such as `0.0.0.0`, opens every database to the network. |
| `DOLT_PORT` | No | `3307` | Host port the server is published on. Inside the container the server stays on `3307`. |
| `CONTAINER_NAME` | No | `beads_dolt` | Name of the container. |
| `COMMIT_NAME` | No | `dev` | Author name of the sync's git commits. |
| `COMMIT_EMAIL` | No | `dev@dolt.local` | Author email of the sync's git commits. |
| `DOLT_LOGLEVEL` | No | `warning` | Server log level: `trace`, `debug`, `info`, `warning`, `error` or `fatal`. |
| `SYNC_INTERVAL` | No | `1800` | Seconds between sync cycles. 30 minutes. |

`make setup` writes every variable to `.env`. It asks for each one, shows the current value (the token only as set or empty), and keeps it on Enter. Without a terminal, or as `./bin/setup.sh --defaults`, it asks nothing: it keeps what `.env` holds and takes the default from [`.env.example`](.env.example) for the rest. A relative path starts at this clone.

In a terminal, `make setup` offers to create a missing `DOLT_DATA_DIR`. It creates a missing `SSH_DIR` and warns about settings that stop the server or the push. A variable in the shell overrides `.env` for one run, except `GITHUB_TOKEN`, which the container reads only from `.env`. `make restart` applies a change.

```bash
SYNC_INTERVAL=300 make start
```

`SYNC_SCHEDULE` is ignored.

The server takes its settings from the `dolt sql-server` flags in [`bin/entrypoint.sh`](bin/entrypoint.sh). Dolt writes a `config.yaml` into the data directory when there is none, but the server does not read it.

To change another setting, such as TLS, uncomment and set its lines in that `config.yaml`, together with the listener's `host: 0.0.0.0` and `port: 3307`, and add `--config config.yaml` to the `dolt sql-server` line. The server then takes every setting from that file and ignores the other flags, `DOLT_LOGLEVEL` included. `make restart` applies it. The full option list is the [Dolt server configuration](https://docs.dolthub.com/sql-reference/server/configuration).

From another container on Docker Desktop, use `host.docker.internal`, which Docker resolves to this machine:

```bash
bd dolt set host host.docker.internal
bd dolt set port 3307
bd dolt set user root
bd dolt set database <database>
```

On Linux, a container does not reach a port published on `127.0.0.1` that way. Run that container on the host network, with `docker run --network host` or `network_mode: host` in Compose, and keep host `127.0.0.1`.

Add a Dolt remote through the running server. `<remote-url>` is an address such as `https://doltremoteapi.dolthub.com/<org>/<database>` or `ssh://git@github.com:<org>/<database>.git`.

```sql
USE <database>;
CALL dolt_remote('add', 'origin', '<remote-url>');
SELECT * FROM dolt_remotes;
```

The sync cycle does not pull or push Dolt remotes. Use `bd dolt push` and `bd dolt pull` from the project.

`GITHUB_TOKEN` applies only to the sync. A private Dolt remote on an SSH URL uses the key in `.ssh`. It reads `known_hosts` from that directory only, so add the server's host key there, also for `github.com` and `gitlab.com`.

An existing install needs `make rebuild` after an update that changes the [`Dockerfile`](Dockerfile), such as the one that added `gh` or the one that turned off usage metrics.

| Host | Container | Purpose |
| --- | --- | --- |
| `DOLT_DATA_DIR`, or `./data` | `/data` | Live databases, not committed, with `config.yaml` and the sync log and state in `.sync` |
| `BACKUP_REPO_DIR`, or `.` | `/repo` | Git repository, including the committed backups in `backups/` |
| `SSH_DIR`, or `./.ssh` | `/home/dev/.ssh` | Optional SSH key and `known_hosts` for Git and Dolt remotes |
| `ENTRYPOINT_SCRIPT`, or [`bin/entrypoint.sh`](bin/entrypoint.sh) | `/usr/local/bin/entrypoint.sh` | Process entrypoint, read-only |
| `SYNC_SCRIPT`, or [`bin/sync.sh`](bin/sync.sh) | `/usr/local/bin/sync.sh` | Sync script, read-only |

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

[`bin/entrypoint.sh`](bin/entrypoint.sh) starts the SQL server on port 3307 and serves each database directory under `/data`, which is `DOLT_DATA_DIR` on the host. [`bin/sync.sh`](bin/sync.sh) runs on startup and then every `SYNC_INTERVAL` seconds. For each Beads database it makes a Dolt commit and writes the SQL dump to `backups/<database>.sql` if the database changed since the last dump. Dolt collects its own garbage. The sync log and this state are in `/data/.sync`, and the log rotates past 10 MB. Dumps are prepared in `/tmp`, a RAM mount of `TMP_SIZE`, 2 GB by default.

Then sync commits every change in the repository that git does not ignore. It commits and pushes nothing while such a file is 100 MB or more. It skips the commit and retries on the next cycle when git's index has lost tracked files that `.gitignore` matches and that are still on disk.

It pushes when `main` is ahead of `origin/main`, and updates `main` when only `origin/main` has new commits. It never force-pushes: if local `main` and `origin/main` have diverged, the cycle stops and reports it. Last, it packs git's loose objects once they pass 64 MB, at most every 6 hours.

Stopping the container ends a running cycle, and the cycle at the next start does the remaining work. The image turns off Dolt usage metrics and `gh` telemetry: nothing reports usage.

## 📄 License

[MIT](LICENSE)
