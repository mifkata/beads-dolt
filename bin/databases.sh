#!/bin/bash
# List databases, list their issues, count them, rename one after confirmation, drop one after the name is typed, or restore from backups/.

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

usage() {
    cat <<'EOF'
Usage:
  databases.sh list
  databases.sh issues [--no-color] [database]
  databases.sh stats [--no-color]
  databases.sh purge <database>
  databases.sh rename <database> <new name> [repository]
  databases.sh restore [database]

Issue lines use color in a terminal. --no-color, or a set NO_COLOR variable, prints plain text.
purge drops one database and its backup. Type that database's name when asked.
rename adds the beads_ prefix to the new name when it is missing, asks for confirmation, which defaults to no, then stops the server while it renames.
restore loads a database from backups/<database>.sql; without a name, every backup the server is not serving.
EOF
}

# Bright colors for a dark terminal: cyan id, status by state, magenta type.
use_color=1
if [ -n "${NO_COLOR+x}" ] || [ ! -t 1 ]; then
    use_color=0
fi
positional=()
for arg in "$@"; do
    if [ "$arg" = "--no-color" ]; then
        use_color=0
        continue
    fi
    positional+=("$arg")
done
if [ "${#positional[@]}" -gt 0 ]; then
    set -- "${positional[@]}"
else
    set --
fi

mysql_q() {
    docker compose exec -T dolt mysql --protocol=TCP -h 127.0.0.1 -P 3307 -u root -N --batch "$@" </dev/null
}

is_system() {
    case "$1" in
        information_schema|mysql|performance_schema|sys) return 0 ;;
        *) return 1 ;;
    esac
}

is_beads() {
    local db=$1 found
    found=$(mysql_q --database="$db" -e "SELECT 1 FROM config WHERE \`key\`='issue_prefix' LIMIT 1" 2>/dev/null || true)
    [ -n "$found" ]
}

quote_ident() {
    local name=$1
    name=${name//\`/\`\`}
    printf '`%s`' "$name"
}

sql_literal() {
    local value=$1
    value=${value//\'/\'\'}
    printf '%s' "$value"
}

ask() {
    local reply
    printf '%s' "$1" >&2
    IFS= read -r reply || true
    reply=${reply%$'\r'}
    printf '%s' "$reply"
}

# One line per Beads database: name, issue prefix, repository ("—" when none).
database_rows() {
    local schemas line db has_config has_routes has_mtimes q sql="" repo
    schemas=$(mysql_q -e "SELECT s.schema_name, COALESCE(SUM(t.table_name='config'), 0), COALESCE(SUM(t.table_name='routes'), 0), COALESCE(SUM(t.table_name='repo_mtimes'), 0) FROM information_schema.schemata s LEFT JOIN information_schema.tables t ON t.table_schema = s.schema_name AND t.table_name IN ('config', 'routes', 'repo_mtimes') GROUP BY s.schema_name ORDER BY s.schema_name") || return 1
    while IFS=$'\t' read -r db has_config has_routes has_mtimes; do
        [ -n "$db" ] || continue
        if is_system "$db"; then
            continue
        fi
        if [ "$has_config" = 0 ]; then
            echo "skipping: $db" >&2
            continue
        fi
        q=$(quote_ident "$db")
        repo="(SELECT value FROM $q.config WHERE \`key\`='sync.remote' LIMIT 1), (SELECT value FROM $q.config WHERE \`key\`='github.repo' LIMIT 1), (SELECT value FROM $q.config WHERE \`key\`='gitlab.repo' LIMIT 1), (SELECT url FROM $q.dolt_remotes WHERE name='origin' LIMIT 1)"
        if [ "$has_routes" != 0 ]; then
            repo="$repo, (SELECT path FROM $q.routes LIMIT 1)"
        fi
        if [ "$has_mtimes" != 0 ]; then
            repo="$repo, (SELECT repo_path FROM $q.repo_mtimes LIMIT 1)"
        fi
        [ -z "$sql" ] || sql="$sql UNION ALL "
        sql="$sql SELECT '$(sql_literal "$db")', COALESCE((SELECT value FROM $q.config WHERE \`key\`='issue_prefix' LIMIT 1), ''), COALESCE(NULLIF(COALESCE($repo), ''), '—')"
    done <<< "$schemas"
    [ -n "$sql" ] || return 0
    mysql_q -e "$sql" | while IFS=$'\t' read -r db prefix repo; do
        if [ -z "$prefix" ]; then
            echo "skipping: $db" >&2
            continue
        fi
        printf '%s\t%s\t%s\n' "$db" "$prefix" "$repo"
    done
}

user_databases() {
    database_rows | cut -f1
}

config_value() {
    local db=$1 key=$2 value
    value=$(mysql_q --database="$db" -e "SELECT value FROM config WHERE \`key\`='$key' LIMIT 1" 2>/dev/null || true)
    value=${value%%$'\n'*}
    value=${value%$'\r'}
    printf '%s' "$value"
}

prefix_of() {
    local value
    value=$(config_value "$1" issue_prefix)
    if [ -z "$value" ]; then
        printf '%s' "—"
        return
    fi
    printf '%s' "$value"
}

repo_of() {
    local db=$1 value sql
    local -a queries=(
        "SELECT value FROM config WHERE \`key\`='sync.remote' LIMIT 1"
        "SELECT value FROM config WHERE \`key\`='github.repo' LIMIT 1"
        "SELECT value FROM config WHERE \`key\`='gitlab.repo' LIMIT 1"
        "SELECT url FROM dolt_remotes WHERE name='origin' LIMIT 1"
        "SELECT path FROM routes LIMIT 1"
        "SELECT repo_path FROM repo_mtimes LIMIT 1"
    )
    for sql in "${queries[@]}"; do
        value=$(mysql_q --database="$db" -e "$sql" 2>/dev/null || true)
        value=${value%%$'\n'*}
        value=${value%$'\r'}
        if [ -n "$value" ]; then
            printf '%s' "$value"
            return
        fi
    done
    printf '%s' "—"
}

require_database() {
    local only=$1 name
    while IFS= read -r name; do
        if [ "$name" = "$only" ]; then
            return 0
        fi
    done < <(user_databases)
    echo "Database $only was not found. Available options:" >&2
    cmd_list >&2
    exit 1
}

cmd_list() {
    local db prefix repo
    while IFS=$'\t' read -r db prefix repo; do
        [ -n "$db" ] || continue
        printf '%-24s %-12s %s\n' "$db" "$prefix" "$repo"
    done < <(database_rows)
}

# Names of the served databases that have an issues table, one per line.
issue_databases() {
    mysql_q -e "SELECT table_schema FROM information_schema.tables WHERE table_name='issues'"
}

# Reads rows of database, id, status, priority, type, title. An empty database prints the bare id.
print_issues() {
    awk -F '\t' -v color="$use_color" '
        function paint(code, text) {
            if (color == 1) return "\033[" code "m" text "\033[0m"
            return text
        }
        function status_sgr(status) {
            if (status == "open") return 93
            if (status == "in_progress") return 94
            if (status == "blocked") return 91
            if (status == "closed") return 92
            return 97
        }
        {
            shown = $2
            if ($1 != "") shown = $1 "/" $2
            printf "%s [%s][P%s](%s): %s\n", paint(96, shown), paint(status_sgr($3), toupper($3)), $4, paint(95, $5), $6
        }
    '
}

cmd_issues() {
    local only=${1:-} dbs db have label sql=""
    if [ -n "$only" ]; then
        require_database "$only"
        dbs=$only
    else
        dbs=$(user_databases)
    fi
    have=$(issue_databases) || exit 1
    while IFS= read -r db; do
        [ -n "$db" ] || continue
        if ! printf '%s\n' "$have" | grep -Fxq "$db"; then
            echo "# $db $(prefix_of "$db")"
            echo "no issues table"
            continue
        fi
        label="'$(sql_literal "$db")'"
        if [ -n "$only" ]; then
            label="''"
        fi
        sql="$sql SELECT $label, id, status, priority, issue_type, REPLACE(REPLACE(title, CHAR(9), ' '), CHAR(10), ' ') FROM $(quote_ident "$db").issues ORDER BY id;"
    done <<< "$dbs"
    [ -n "$sql" ] || return 0
    mysql_q -e "$sql" | print_issues
}

print_stats_table() {
    awk -F '\t' -v bold="$use_color" '
        function srank(s) {
            if (s == "OPEN") return 1
            if (s == "IN_PROGRESS") return 2
            if (s == "BLOCKED") return 3
            if (s == "DEFERRED") return 4
            if (s == "CLOSED") return 5
            return 9
        }
        function slabel(s) {
            if (s == "OPEN") return "OPEN"
            if (s == "IN_PROGRESS") return "PROG"
            if (s == "BLOCKED") return "BLKD"
            if (s == "DEFERRED") return "DEFR"
            if (s == "CLOSED") return "CLSD"
            return s
        }
        function fit(col, text) {
            text = text ""
            if (length(text) > width[col]) width[col] = length(text)
        }
        function field(col, text, right,    i, n, out) {
            text = text ""
            n = width[col] - length(text)
            out = ""
            if (right) {
                for (i = 0; i < n; i++) out = out " "
                out = out text
            } else {
                out = text
                for (i = 0; i < n; i++) out = out " "
            }
            return out
        }
        function repeat(ch, n,    i, s) {
            s = ""
            for (i = 0; i < n; i++) s = s ch
            return s
        }
        function rule(left, mid, right,    c, line) {
            line = left
            for (c = 1; c <= ncols; c++) {
                line = line repeat("─", width[c])
                if (c < ncols) line = line mid
            }
            return line right
        }
        function join_row(numeric,    c, line) {
            line = "│"
            for (c = 1; c <= ncols; c++) line = line field(c, cells[c], numeric && c > 1) "│"
            return line
        }
        function show(text, do_bold) {
            if (do_bold && bold) print "\033[1m" text "\033[0m"
            else print text
        }
        {
            if (!($1 in dbseen)) {
                dbseen[$1] = 1
                dbs[++ndb] = $1
            }
            if ($2 == "status") {
                if (!($3 in sseen)) {
                    sseen[$3] = 1
                    statuses[++ns] = $3
                }
                sc[$1, $3] = $4 + 0
            } else if ($2 == "priority") {
                if (!($3 in pseen)) {
                    pseen[$3] = 1
                    priorities[++np] = $3
                }
                pc[$1, $3] = $4 + 0
            } else if ($2 == "total") {
                total[$1] = $4 + 0
            }
        }
        function sort_statuses(    i, j, tmp) {
            for (i = 1; i <= ns; i++) {
                for (j = i + 1; j <= ns; j++) {
                    if (srank(statuses[j]) < srank(statuses[i]) || (srank(statuses[j]) == srank(statuses[i]) && statuses[j] < statuses[i])) {
                        tmp = statuses[i]
                        statuses[i] = statuses[j]
                        statuses[j] = tmp
                    }
                }
            }
        }
        function sort_priorities(    i, j, tmp) {
            for (i = 1; i <= np; i++) {
                for (j = i + 1; j <= np; j++) {
                    if (priorities[j] + 0 < priorities[i] + 0) {
                        tmp = priorities[i]
                        priorities[i] = priorities[j]
                        priorities[j] = tmp
                    }
                }
            }
        }
        function status_sum(name,    d, sum) {
            sum = 0
            for (d = 1; d <= ndb; d++) sum += sc[dbs[d], name]
            return sum
        }
        function priority_sum(name,    d, sum) {
            sum = 0
            for (d = 1; d <= ndb; d++) sum += pc[dbs[d], name]
            return sum
        }
        function total_sum(    d, sum) {
            sum = 0
            for (d = 1; d <= ndb; d++) sum += total[dbs[d]]
            return sum
        }
        function measure_row(db,    col, i) {
            fit(1, db)
            col = 2
            for (i = 1; i <= ns; i++) fit(col++, sc[db, statuses[i]] + 0)
            for (i = 1; i <= np; i++) fit(col++, pc[db, priorities[i]] + 0)
            fit(col, total[db] + 0)
        }
        END {
            if (ndb == 0) exit
            sort_statuses()
            sort_priorities()
            headers[++ncols] = "Database"
            for (i = 1; i <= ns; i++) headers[++ncols] = slabel(statuses[i])
            for (i = 1; i <= np; i++) headers[++ncols] = "P" priorities[i]
            headers[++ncols] = "Total"
            for (c = 1; c <= ncols; c++) width[c] = length(headers[c])
            for (d = 1; d <= ndb; d++) measure_row(dbs[d])
            fit(1, "Total")
            col = 2
            for (i = 1; i <= ns; i++) fit(col++, status_sum(statuses[i]))
            for (i = 1; i <= np; i++) fit(col++, priority_sum(priorities[i]))
            fit(col, total_sum())
            show(rule("┌", "┬", "┐"), 0)
            for (c = 1; c <= ncols; c++) cells[c] = headers[c]
            show(join_row(1), 1)
            for (d = 1; d <= ndb; d++) {
                show(rule("├", "┼", "┤"), 0)
                cells[1] = dbs[d]
                col = 2
                for (i = 1; i <= ns; i++) cells[col++] = sc[dbs[d], statuses[i]] + 0
                for (i = 1; i <= np; i++) cells[col++] = pc[dbs[d], priorities[i]] + 0
                cells[col] = total[dbs[d]] + 0
                show(join_row(1), 0)
            }
            show(rule("├", "┼", "┤"), 0)
            cells[1] = "Total"
            col = 2
            for (i = 1; i <= ns; i++) cells[col++] = status_sum(statuses[i])
            for (i = 1; i <= np; i++) cells[col++] = priority_sum(priorities[i])
            cells[col] = total_sum()
            show(join_row(1), 1)
            show(rule("└", "┴", "┘"), 0)
        }
    ' "$stats_file"
}

cmd_stats() {
    local dbs db have q label sql=""
    dbs=$(user_databases)
    have=$(issue_databases) || exit 1
    while IFS= read -r db; do
        [ -n "$db" ] || continue
        if ! printf '%s\n' "$have" | grep -Fxq "$db"; then
            echo "$db: no issues table" >&2
            continue
        fi
        q=$(quote_ident "$db")
        label="'$(sql_literal "$db")'"
        sql="$sql SELECT $label, 'status', UPPER(status), COUNT(*) FROM $q.issues GROUP BY status; SELECT $label, 'priority', priority, COUNT(*) FROM $q.issues GROUP BY priority; SELECT $label, 'total', 'total', COUNT(*) FROM $q.issues;"
    done <<< "$dbs"
    [ -n "$sql" ] || return 0
    stats_file=$(mktemp)
    mysql_q -e "$sql" > "$stats_file"
    print_stats_table
    rm -f "$stats_file"
}

set_repository() {
    local db=$1 url=$2 literal
    literal=$(sql_literal "$url")
    mysql_q --database="$db" -e "INSERT INTO config (\`key\`, value) VALUES ('sync.remote', '$literal') ON DUPLICATE KEY UPDATE value='$literal'"
}

rename_dump() {
    local from=$1 to=$2 first
    IFS= read -r first < "$backups/$from.sql"
    {
        printf '%s\n' "${first//\`$from\`/\`$to\`}"
        tail -n +2 "$backups/$from.sql"
    } > "$backups/$to.sql"
    rm -f "$backups/$from.sql"
}

# The host side of a mount, resolved by compose so .env and the shell count the same way as for the mount.
host_dir() {
    local name=$1 fallback=$2 env dir
    env=$(docker compose config --environment) || return 1
    dir=$(printf '%s\n' "$env" | sed -n "s/^$name=//p")
    printf '%s\n' "${dir:-$fallback}"
}

data_dir() {
    host_dir DOLT_DATA_DIR "$ROOT/data"
}

backups_dir() {
    local repo
    repo=$(host_dir BACKUP_REPO_DIR "$ROOT") || return 1
    printf '%s\n' "${repo%/}/backups"
}

cmd_rename() {
    local from=${1:-} to=${2:-} repo=${3:-} served answer i data
    if [ -z "$from" ] || [ -z "$to" ]; then
        echo "Usage: make db-rename FROM=<database> TO=<new name> [REPO=<url>]" >&2
        exit 1
    fi
    if [[ "$to" != beads_* ]]; then
        to="beads_$to"
    fi
    if [ "$to" = "beads_" ] || is_system "$to" || [ "$to" = "." ] || [ "$to" = ".." ] || [[ "$to" == */* ]]; then
        echo "Refusing destination name '$to'." >&2
        exit 1
    fi
    if [ "$from" = "$to" ]; then
        echo "Database $from is already named $to." >&2
        exit 1
    fi
    served=$(mysql_q -e "SHOW DATABASES") || exit 1
    data=$(data_dir) || exit 1
    backups=$(backups_dir) || exit 1
    if ! printf '%s\n' "$served" | grep -Fxq "$from"; then
        echo "Database $from was not found. See make list." >&2
        exit 1
    fi
    if printf '%s\n' "$served" | grep -Fxq "$to" || [ -e "$data/$to" ]; then
        echo "Database $to already exists." >&2
        exit 1
    fi
    if [ ! -d "$data/$from" ]; then
        echo "Database $from has no directory under $data." >&2
        exit 1
    fi
    if [ -n "$repo" ]; then
        answer=$(ask "Rename $from to $to and set its repository to $repo? [y/N] ")
    else
        answer=$(ask "Rename $from to $to? [y/N] ")
    fi
    if [ "$answer" != "y" ] && [ "$answer" != "Y" ]; then
        echo "Not renamed." >&2
        exit 1
    fi
    echo "Stopping the server to rename $from."
    if ! docker compose stop; then
        echo "Could not stop the server. Not renamed." >&2
        exit 1
    fi
    if [ -e "$data/$to" ] || ! mv "$data/$from" "$data/$to"; then
        docker compose start >/dev/null
        echo "Rename failed. The server was started again." >&2
        exit 1
    fi
    if [ -f "$backups/$from.sql" ]; then
        rename_dump "$from" "$to"
    fi
    echo "Starting the server."
    if ! docker compose start; then
        echo "Renamed the directory to $to, but the server did not start." >&2
        exit 1
    fi
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        if mysql_q -e "SHOW DATABASES" 2>/dev/null | grep -Fxq "$to"; then
            if [ -n "$repo" ] && ! set_repository "$to" "$repo"; then
                echo "Renamed $from to $to, but the repository was not saved." >&2
                exit 1
            fi
            echo "Renamed $from to $to."
            return 0
        fi
        sleep 1
    done
    echo "Renamed the directory to $to, but the server is not serving it yet." >&2
    exit 1
}

cmd_purge() {
    local db=${1:-} answer drop_sql data
    if [ -z "$db" ]; then
        echo "Usage: make purge DB=<database>" >&2
        exit 1
    fi
    require_database "$db"
    data=$(data_dir) || exit 1
    backups=$(backups_dir) || exit 1
    printf 'Type %s to drop it: ' "$db"
    IFS= read -r answer || true
    answer=${answer%$'\r'}
    if [ "$answer" != "$db" ]; then
        echo "Not dropped." >&2
        exit 1
    fi
    printf -v drop_sql 'DROP DATABASE %s' "$(quote_ident "$db")"
    mysql_q -e "$drop_sql"
    # Dolt keeps a copy under .dolt_dropped_databases. Remove that copy
    # so the next sync does not commit the database that was just dropped.
    rm -rf "$data/.dolt_dropped_databases/$db" "$data/.dolt_dropped_databases/$db.backup."* "$backups/$db.sql"
    echo "Dropped $db."
}

restore_one() {
    local db=$1
    if [ ! -f "$backups/$db.sql" ]; then
        echo "No backup for $db under $backups." >&2
        return 1
    fi
    if user_databases | grep -Fxq "$db"; then
        echo "Database $db is already served. Not restored." >&2
        return 1
    fi
    if ! docker compose exec -T dolt mysql --protocol=TCP -h 127.0.0.1 -P 3307 -u root < "$backups/$db.sql"; then
        echo "Could not restore $db." >&2
        return 1
    fi
    echo "Restored $db."
}

cmd_restore() {
    local db=${1:-} file served failed=0
    backups=$(backups_dir) || exit 1
    if [ -n "$db" ]; then
        restore_one "$db" || exit 1
        return 0
    fi
    served=$(user_databases)
    for file in "$backups"/*.sql; do
        [ -f "$file" ] || continue
        db=$(basename "$file" .sql)
        if printf '%s\n' "$served" | grep -Fxq "$db"; then
            continue
        fi
        restore_one "$db" || failed=1
    done
    [ "$failed" -eq 0 ] || exit 1
}

cmd=${1:-}
case "$cmd" in
    list) cmd_list ;;
    issues) cmd_issues "${2:-}" ;;
    stats) cmd_stats ;;
    purge) cmd_purge "${2:-}" ;;
    rename) cmd_rename "${2:-}" "${3:-}" "${4:-}" ;;
    restore) cmd_restore "${2:-}" ;;
    *) usage >&2; exit 1 ;;
esac
