#!/bin/bash
#
# Back up the running dolt server.
#   1. Commit each database through the SQL server (the CLI cannot lock a
#      database the server already has open) and dump it as SQL text into
#      backups/<database>.sql if it changed since the last dump.
#   2. Commit the git working tree if it is dirty.
#   3. Push to origin only when local main is ahead; never force-push.
#   4. Pack git's loose objects once they pile up.
# A failed cycle exits non-zero so the caller retries.

set -u

NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
LOCK=/tmp/dolt-sync.lock
STATE_DIR=/data/.sync
# Every changed dump stays in .git as a loose object of a few MB, and git packs
# them on its own only at 6700 objects. Pack past this size in KiB, at most once
# per interval in seconds.
LOOSE_LIMIT=65536
PACK_INTERVAL=21600
failed=0

exec 9>"$LOCK"
if ! flock -n 9; then
    echo "[$NOW] previous sync still running — skipping"
    exit 0
fi

export GIT_TERMINAL_PROMPT=0

ssh_cmd=(ssh -F /dev/null -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
if [ -f /home/dev/.ssh-run/known_hosts ]; then
    ssh_cmd+=(-o "UserKnownHostsFile=/home/dev/.ssh-run/known_hosts")
fi
key_found=0
for key in /home/dev/.ssh-run/id_ed25519 /home/dev/.ssh-run/id_rsa /home/dev/.ssh-run/id_ecdsa; do
    if [ -r "$key" ]; then
        ssh_cmd+=(-i "$key")
        key_found=1
    fi
done
GIT_SSH_COMMAND=$(printf '%q ' "${ssh_cmd[@]}")
export GIT_SSH_COMMAND

# With a token, sync reaches GitHub over HTTPS even from an SSH origin. Scoped to
# this process: Dolt remotes in the server keep using the SSH key.
if [ -n "${GITHUB_TOKEN:-}" ]; then
    export GIT_CONFIG_COUNT=2
    export GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf GIT_CONFIG_VALUE_0=git@github.com:
    export GIT_CONFIG_KEY_1=url.https://github.com/.insteadOf GIT_CONFIG_VALUE_1=ssh://git@github.com/
fi

# windowMemory is per thread. Unbounded, ~100 MB dumps get pack-objects killed for lack of memory.
git_pack=(-c pack.threads=4 -c pack.windowMemory=256m)

mysql_q() {
    mysql --protocol=TCP -h 127.0.0.1 -P 3307 -u root -N --batch "$@"
}

is_system() {
    case "$1" in
        information_schema|mysql|performance_schema|sys) return 0 ;;
        *) return 1 ;;
    esac
}

readme_cell() {
    local value=$1
    value=${value//$'\r'/}
    value=${value//$'\n'/ }
    value=${value//|/\\|}
    if [ -z "$value" ]; then
        printf '%s' "—"
        return
    fi
    printf '%s' "$value"
}

sql_ident() {
    local name=$1
    name=${name//\`/\`\`}
    printf '`%s`' "$name"
}

sql_string() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\'/\'\'}
    printf "'%s'" "$value"
}

# Rows carry several values in one column: split on tabs, empty values would collapse.
SEP=$'\x1f'
db_names=()
declare -A db_prefix=() db_link=() db_pending=() db_hash=()
db_complete=1

load_databases() {
    local err out db has_config has_routes has_mtimes q link sql="" beads prefix pending
    local -a served=() wanted=()
    local -A tables=() seen=()
    db_names=()
    db_prefix=()
    db_link=()
    db_pending=()
    db_complete=1

    err=$(mktemp)
    if ! out=$(mysql_q -e "SHOW DATABASES; SELECT table_schema, SUM(table_name='config'), SUM(table_name='routes'), SUM(table_name='repo_mtimes') FROM information_schema.tables WHERE table_name IN ('config', 'routes', 'repo_mtimes') GROUP BY table_schema" 2>"$err"); then
        echo "[$NOW] dolt: cannot list databases: $(cat "$err")"
        rm -f "$err"
        failed=1
        db_complete=0
        return 1
    fi

    while IFS=$'\t' read -r db has_config has_routes has_mtimes || [ -n "$db" ]; do
        [ -n "$db" ] || continue
        if [ -z "$has_config" ]; then
            served+=("$db")
        else
            tables[$db]="$has_config $has_routes $has_mtimes"
        fi
    done <<< "$out"

    for db in "${served[@]}"; do
        if is_system "$db"; then
            continue
        fi
        read -r has_config has_routes has_mtimes <<< "${tables[$db]:-0 0 0}"
        if [ "$has_config" = 0 ]; then
            echo "skipping: $db" >&2
            continue
        fi
        q=$(sql_ident "$db")
        link="NULLIF((SELECT value FROM $q.config WHERE \`key\`='sync.remote' LIMIT 1), ''), NULLIF((SELECT value FROM $q.config WHERE \`key\`='github.repo' LIMIT 1), ''), NULLIF((SELECT value FROM $q.config WHERE \`key\`='gitlab.repo' LIMIT 1), ''), NULLIF((SELECT url FROM $q.dolt_remotes WHERE name='origin' LIMIT 1), '')"
        if [ "$has_routes" != 0 ]; then
            link="$link, NULLIF((SELECT path FROM $q.routes LIMIT 1), '')"
        fi
        if [ "$has_mtimes" != 0 ]; then
            link="$link, NULLIF((SELECT repo_path FROM $q.repo_mtimes LIMIT 1), '')"
        fi
        sql="${sql}SELECT CONCAT_WS(CHAR(31), $(sql_string "$db"), (SELECT COUNT(*) FROM $q.config WHERE \`key\`='issue_prefix'), COALESCE((SELECT value FROM $q.config WHERE \`key\`='issue_prefix' LIMIT 1), ''), COALESCE($link, ''), (SELECT COUNT(*) FROM $q.dolt_status));"$'\n'
        wanted+=("$db")
    done
    if [ "${#wanted[@]}" -eq 0 ]; then
        rm -f "$err"
        return 0
    fi

    # From stdin with --force each database is its own statement, so one that fails costs only its own row.
    out=$(printf '%s' "$sql" | mysql_q --force 2>"$err") || true
    while IFS=$SEP read -r db beads prefix link pending || [ -n "$db" ]; do
        [ -n "$db" ] || continue
        seen[$db]=1
        if [ "$beads" = 0 ]; then
            echo "skipping: $db" >&2
            continue
        fi
        db_names+=("$db")
        db_prefix[$db]=$prefix
        db_link[$db]=$link
        db_pending[$db]=$pending
    done <<< "$out"

    for db in "${wanted[@]}"; do
        if [ -z "${seen[$db]:-}" ]; then
            echo "[$NOW] dolt: $db status failed: $(grep '^ERROR' "$err" | tr '\n' ' ')"
            failed=1
            db_complete=0
        fi
    done
    rm -f "$err"
}

load_hashes() {
    local db hash sql="" out
    db_hash=()
    if [ "${#db_names[@]}" -eq 0 ]; then
        return 0
    fi
    # DATABASE() names the row: after a failed USE the next SELECT still runs, in the database before it.
    for db in "${db_names[@]}"; do
        sql="${sql}USE $(sql_ident "$db");"$'\n'"SELECT CONCAT_WS(CHAR(31), DATABASE(), DOLT_HASHOF_DB());"$'\n'
    done
    out=$(printf '%s' "$sql" | mysql_q --force 2>/dev/null) || true
    while IFS=$SEP read -r db hash || [ -n "$db" ]; do
        [ -n "$db" ] || continue
        db_hash[$db]=$hash
    done <<< "$out"
}

update_readme_databases() {
    local readme=/repo/README.md
    local start="<!-- databases:start -->"
    local end="<!-- databases:end -->"
    [ -f "$readme" ] || return 0
    # Both marker lines: without the end marker the awk below drops the rest of the file.
    grep -qxF -- "$start" "$readme" || return 0
    grep -qxF -- "$end" "$readme" || return 0
    [ "$db_complete" -eq 1 ] || return 0

    local db prefix rows line blockfile updated
    rows=""
    for db in "${db_names[@]}"; do
        prefix=${db_prefix[$db]}
        if [ -n "$prefix" ]; then
            prefix="\`$(readme_cell "$prefix")\`"
        else
            prefix=$(readme_cell "")
        fi
        line="| \`$db\` | $prefix | $(readme_cell "${db_link[$db]}") |"
        rows="${rows}${line}"$'\n'
    done

    blockfile=$(mktemp)
    {
        printf '%s\n' "$start"
        printf '%s\n' "| Database | Issue prefix | Repository |"
        printf '%s\n' "| --- | --- | --- |"
        printf '%s' "$rows"
        printf '%s\n' "$end"
    } > "$blockfile"

    updated=$(mktemp)
    awk -v start="$start" -v end="$end" -v blockfile="$blockfile" '
        $0 == start {
            while ((getline line < blockfile) > 0) print line
            close(blockfile)
            skip = 1
            next
        }
        $0 == end { skip = 0; next }
        skip { next }
        { print }
    ' "$readme" > "$updated"

    if cmp -s "$readme" "$updated"; then
        rm -f "$blockfile" "$updated"
        return 0
    fi
    mv "$updated" "$readme"
    rm -f "$blockfile"
    echo "[$NOW] readme: updated database list"
}

# Rows of the events table (bd's change log, mostly full issue copies) are left out;
# its CREATE TABLE stays. Consecutive INSERTs into one table become one statement,
# one row per line. A statement ends at a row-length boundary once it passes 512 KB,
# so an unrelated row change does not move it, and always before 8 MB, under the
# mysql client's 16 MB max_allowed_packet used by restore.
compact_dump() {
    awk -v skip='`events`' '
        function close_stmt() {
            if (pending != "") print pending ";"
            pending = ""; head = ""; size = 0
        }
        /^INSERT INTO `[^`]+` \(.*\) VALUES \(/ {
            if ($3 == skip) next
            i = index($0, ") VALUES (")
            h = substr($0, 1, i + 7)
            row = substr($0, i + 9)
            sub(/;$/, "", row)
            if (h != head) {
                close_stmt()
                head = h
                print h
            } else {
                print pending ","
            }
            pending = row
            size += length(row) + 2
            if ((size >= 524288 && length(row) % 32 == 0) || size >= 8388608) close_stmt()
            next
        }
        { close_stmt(); print }
        END { close_stmt() }
    '
}

# What the backup was made from and what it holds. The script's own checksum is in
# it so that a change to the dump format dumps every database again.
dump_state() {
    local db=$1 hash=$2
    [ -n "$hash" ] && [ -f "/repo/backups/$db.sql" ] || return 1
    printf '%s %s %s\n' "$hash" "$(sha256sum < "$0")" "$(sha256sum < "/repo/backups/$db.sql")"
}

dump_dolt() {
    local db=$1 hash=$2 tmp out state
    if state=$(dump_state "$db" "$hash") && [ "$state" = "$(cat "$STATE_DIR/$db.dump" 2>/dev/null)" ]; then
        return
    fi
    tmp=$(mktemp -d)
    # One row per INSERT line, so git stores only the rows that changed.
    if ! out=$(cd "/data/$db" && dolt dump -r sql --no-batch -fn "$tmp/dump.sql" 2>&1); then
        echo "[$NOW] dolt: $db dump failed: $out"
        rm -rf "$tmp"
        failed=1
        return
    fi
    if ! compact_dump < "$tmp/dump.sql" > "$tmp/compact.sql"; then
        echo "[$NOW] dolt: $db dump compaction failed"
        rm -rf "$tmp"
        failed=1
        return
    fi
    mkdir -p /repo/backups
    if ! mv "$tmp/compact.sql" "/repo/backups/$db.sql"; then
        echo "[$NOW] dolt: $db backup could not be written"
        rm -rf "$tmp"
        failed=1
        return
    fi
    rm -rf "$tmp"
    if state=$(dump_state "$db" "$hash"); then
        printf '%s\n' "$state" > "$STATE_DIR/$db.dump"
    fi
    dumped="${dumped} ${db}"
}

flush_dolt() {
    local db out committed="" dumped=""
    for db in "${db_names[@]}"; do
        # DOLT_COMMIT on a clean database is an error and spams the server log.
        if [ "${db_pending[$db]}" = "0" ]; then
            continue
        fi
        mysql_q --database="$db" -e "CALL DOLT_ADD('-A');" >/dev/null 2>&1 || true
        if out=$(mysql_q --database="$db" -e "CALL DOLT_COMMIT('-am', 'auto-sync: $NOW');" 2>&1); then
            committed="${committed} ${db}"
        elif ! printf '%s' "$out" | grep -qiE 'nothing to commit|no changes'; then
            echo "[$NOW] dolt: $db commit failed: $out"
            failed=1
        fi
    done

    # Read before the dumps: a write during one then shows up as a change next cycle.
    load_hashes
    for db in "${db_names[@]}"; do
        dump_dolt "$db" "${db_hash[$db]:-}"
    done

    if [ -n "$committed" ]; then
        echo "[$NOW] dolt committed:${committed}"
    fi
    if [ -n "$dumped" ]; then
        echo "[$NOW] dolt dumped:${dumped}"
    fi
}

git_sync() {
    cd /repo
    if ! git config --global --get-all safe.directory 2>/dev/null | grep -qx '/repo'; then
        git config --global --add safe.directory /repo
    fi

    local status
    if ! status=$(git status --porcelain 2>&1); then
        echo "[$NOW] git status failed: $status"
        failed=1
        return
    fi

    if [ -n "$status" ]; then
        local oversized="" path bytes
        while IFS= read -r -d '' path; do
            [ -f "$path" ] || continue
            bytes=$(wc -c < "$path" 2>/dev/null || echo 0)
            bytes=${bytes//[[:space:]]/}
            if [ "${bytes:-0}" -ge 100000000 ]; then
                oversized="${oversized}
${path} (${bytes} bytes)"
            fi
        done < <(git ls-files -co --exclude-standard -z)
        if [ -n "$oversized" ]; then
            echo "[$NOW] git: not committing. GitHub rejects a file of 100 MB or more:${oversized}"
            failed=1
            return
        fi
        echo "[$NOW] git: committing"
        git add -A
        # A host git command that rewrites the index while add reads it makes add see no
        # tracked files. It then leaves out every tracked file .gitignore matches, and
        # the commit would delete them.
        local lost=""
        while IFS= read -r -d '' path; do
            if [ -e "$path" ]; then
                lost="${lost}
${path}"
            fi
        done < <(git diff --cached --no-renames --diff-filter=D --name-only -z | git check-ignore --no-index --stdin -z 2>/dev/null)
        if [ -n "$lost" ]; then
            git reset -q
            echo "[$NOW] git: not committing (will retry). The index lost ignored files that still exist:${lost}"
            failed=1
            return
        fi
        if ! git commit -m "auto-sync: $NOW"; then
            echo "[$NOW] git: commit failed"
            failed=1
            return
        fi
    fi

    if ! git remote get-url origin >/dev/null 2>&1; then
        echo "[$NOW] git: no remote origin — skipping push"
        return
    fi

    if [ -z "${GITHUB_TOKEN:-}" ] && [ "$key_found" -eq 0 ]; then
        echo "[$NOW] git: no GITHUB_TOKEN and no readable SSH private key — skipping fetch/push"
        failed=1
        return
    fi

    local fetch_out
    if ! fetch_out=$(timeout 120 git fetch origin main 2>&1); then
        echo "[$NOW] git: fetch failed (will retry): $fetch_out"
        failed=1
    elif [ -n "$fetch_out" ]; then
        echo "$fetch_out"
    fi

    local dirty=0
    if [ -n "$(git status --porcelain 2>/dev/null || true)" ]; then
        dirty=1
    fi

    if [ "$dirty" -eq 0 ] && git rev-parse --verify --quiet origin/main >/dev/null; then
        if ! git merge-base --is-ancestor origin/main HEAD; then
            if git merge-base --is-ancestor HEAD origin/main; then
                echo "[$NOW] git: rebasing onto origin/main"
                if ! git rebase origin/main; then
                    echo "[$NOW] git: rebase failed — aborting, will retry"
                    git rebase --abort || true
                    failed=1
                    return
                fi
            else
                echo "[$NOW] git: history has diverged from origin/main — not rebasing or pushing"
                failed=1
                return
            fi
        fi
    fi

    if ! git rev-parse --verify --quiet origin/main >/dev/null; then
        echo "[$NOW] git: origin/main is missing — skipping push"
        failed=1
        return
    fi

    local push_out
    local ahead
    ahead=$(git rev-list --count origin/main..HEAD 2>/dev/null || echo "")
    if [ -z "$ahead" ]; then
        echo "[$NOW] git: cannot compare with origin/main"
        failed=1
        return
    fi
    if [ "$ahead" = "0" ]; then
        if [ -z "$status" ]; then
            echo "[$NOW] git: nothing to commit or push"
        fi
        return
    fi

    echo "[$NOW] git: pushing $ahead commit(s)"
    if ! push_out=$(timeout 600 git "${git_pack[@]}" push origin HEAD:main 2>&1); then
        echo "[$NOW] git: push failed (will retry): $push_out"
        failed=1
        return
    fi
    [ -n "$push_out" ] && echo "$push_out"
    echo "[$NOW] git: push done"
}

git_compact() {
    cd /repo || return 0
    local loose last out
    loose=$(git count-objects -v 2>/dev/null | sed -n 's/^size: //p')
    if [ -z "$loose" ] || [ "$loose" -lt "$LOOSE_LIMIT" ]; then
        return 0
    fi
    last=$(stat -c %Y "$STATE_DIR/.git-pack" 2>/dev/null || echo 0)
    if [ $(( $(date +%s) - last )) -lt "$PACK_INTERVAL" ]; then
        return 0
    fi
    touch "$STATE_DIR/.git-pack"
    echo "[$NOW] git: packing $(( loose / 1024 )) MB of loose objects"
    if ! out=$(git "${git_pack[@]}" gc --quiet 2>&1); then
        echo "[$NOW] git: gc failed: $out"
        failed=1
    fi
}

mkdir -p "$STATE_DIR"

if [ "${1:-}" = "--readme-databases" ]; then
    if load_databases; then
        update_readme_databases
    fi
    exit 0
fi

if load_databases; then
    flush_dolt
    update_readme_databases
fi
git_sync
git_compact
exit "$failed"
