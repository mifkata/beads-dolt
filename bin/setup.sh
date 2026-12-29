#!/bin/bash
# Write .env from .env.example. Asks for each variable in a terminal; without one, or with
# --defaults, it keeps what .env holds and takes the example's value for the rest.

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
TEMPLATE=$ROOT/.env.example
TARGET=$ROOT/.env

usage() {
    cat <<'EOF'
Usage:
  setup.sh [--defaults]

Writes .env with every variable of .env.example. A value .env already holds is kept and
offered as the default answer; lines of .env the example does not know are kept at the end.
--defaults asks nothing. So does a run without a terminal.
EOF
}

ask=1
case "${1:-}" in
    "") ;;
    --defaults) ask=0 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
if [ ! -t 0 ] || [ ! -t 1 ]; then
    ask=0
fi
if [ ! -f "$TEMPLATE" ]; then
    echo "$TEMPLATE is missing." >&2
    exit 1
fi

# macOS ships bash 3.2: no associative arrays, and a regex only from a variable.
# The value of NAME is in the variable cur_NAME, and names lists the ones that are set.
names=" "
has() {
    case "$names" in
        *" $1 "*) return 0 ;;
    esac
    return 1
}
put() {
    printf -v "cur_$1" '%s' "$2"
    if ! has "$1"; then
        names="$names$1 "
    fi
}
get() {
    local var=cur_$1
    printf '%s' "${!var-}"
}
trim() {
    local text=$1
    text=${text%"${text##*[![:space:]]}"}
    printf '%s' "$text"
}

re_line='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$'
re_space='[[:space:]]'
re_size='^[1-9][0-9]*[kmgKMG]?$'
re_address='^[0-9a-fA-F:.]+$'
re_port='^[1-9][0-9]{0,4}$'
re_container='^[A-Za-z0-9][A-Za-z0-9_.-]*$'
re_email='^[^[:space:]@]+@[^[:space:]@]+$'
re_number='^[1-9][0-9]*$'
re_plain='^[A-Za-z0-9_./:@%+,=~-]*$'

# Sets key and value from one KEY=value line; false for any other line.
parse_line() {
    if ! [[ "$1" =~ $re_line ]]; then
        return 1
    fi
    key=${BASH_REMATCH[2]}
    value=$(trim "${BASH_REMATCH[3]}")
    case "$value" in
        \'*\')
            value=${value#\'}
            value=${value%\'} ;;
        \"*\")
            value=${value#\"}
            value=${value%\"} ;;
        *)
            value=$(trim "${value%%[[:space:]]#*}") ;;
    esac
}

# Prints the reason a value is not accepted; nothing when it is.
check() {
    local key=$1 value=$2
    if [[ "$value" == *"'"* ]]; then
        echo "a value cannot hold a single quote"
        return
    fi
    case "$key" in
        GITHUB_TOKEN)
            if [[ "$value" =~ $re_space ]]; then echo "a token has no spaces"; fi ;;
        DOLT_DATA_DIR|BACKUP_REPO_DIR|SSH_DIR|ENTRYPOINT_SCRIPT|SYNC_SCRIPT)
            if [ -z "$value" ]; then echo "a path is required"; fi ;;
        TMP_SIZE)
            if ! [[ "$value" =~ $re_size ]]; then echo "a size such as 512m or 2g"; fi ;;
        DOLT_BIND_ADDRESS)
            if ! [[ "$value" =~ $re_address ]]; then echo "an IP address such as 127.0.0.1 or 0.0.0.0"; fi ;;
        DOLT_PORT)
            if ! [[ "$value" =~ $re_port ]] || [ "$value" -gt 65535 ]; then echo "a port from 1 to 65535"; fi ;;
        CONTAINER_NAME)
            if ! [[ "$value" =~ $re_container ]]; then echo "letters, digits, _ . and -, starting with a letter or digit"; fi ;;
        COMMIT_NAME)
            if [ -z "$value" ]; then echo "a name is required"; fi ;;
        COMMIT_EMAIL)
            if ! [[ "$value" =~ $re_email ]]; then echo "an email address"; fi ;;
        DOLT_LOGLEVEL)
            case "$value" in
                trace|debug|info|warning|error|fatal) ;;
                *) echo "one of trace, debug, info, warning, error, fatal" ;;
            esac ;;
        SYNC_INTERVAL)
            if ! [[ "$value" =~ $re_number ]]; then echo "a positive number of seconds"; fi ;;
    esac
}

is_path() {
    case "$1" in
        DOLT_DATA_DIR|BACKUP_REPO_DIR|SSH_DIR|ENTRYPOINT_SCRIPT|SYNC_SCRIPT) return 0 ;;
    esac
    return 1
}

# Compose reads a path without a leading / or . as a volume name, and no ~.
normal_path() {
    local path=$1
    case "$path" in
        "~") path=$HOME ;;
        "~/"*) path=$HOME/${path#"~/"} ;;
        /*|.|..|./*|../*) ;;
        *) path=./$path ;;
    esac
    printf '%s' "$path"
}

# Compose expands $ and ends an unquoted value at " #", so anything but plain characters is quoted.
env_line() {
    local key=$1 value=$2
    if [[ "$value" =~ $re_plain ]]; then
        printf '%s=%s\n' "$key" "$value"
    else
        printf "%s='%s'\n" "$key" "$value"
    fi
}

known=" "
extra=""
if [ -f "$TARGET" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        if parse_line "$line"; then
            put "$key" "$value"
        fi
    done < "$TARGET"
fi

out=$(mktemp "$ROOT/.env.XXXXXX") || exit 1
trap 'rm -f "$out"' EXIT
chmod 600 "$out"

if [ "$ask" -eq 1 ]; then
    echo "Writing $TARGET. Enter keeps the value in brackets."
fi

block=""
while IFS= read -r line <&3 || [ -n "$line" ]; do
    if ! parse_line "$line"; then
        printf '%s\n' "$line" >> "$out"
        if [ -z "$line" ]; then
            block=""
        else
            block="${block}${line#"# "}"$'\n'
        fi
        continue
    fi
    name=$key
    default=$value
    known="$known$name "
    if has "$name"; then
        default=$(get "$name")
    fi
    answer=$default
    if [ "$ask" -eq 1 ]; then
        if [ -n "$block" ]; then
            printf '\n%s' "$block"
            block=""
        fi
        while :; do
            if [ "$name" = GITHUB_TOKEN ]; then
                state=empty
                if [ -n "$default" ]; then
                    state="set, - clears it"
                fi
                printf '%s [%s]: ' "$name" "$state"
                IFS= read -rs reply || reply=""
                printf '\n'
                if [ "$reply" = "-" ]; then
                    answer=""
                elif [ -n "$reply" ]; then
                    answer=$reply
                else
                    answer=$default
                fi
            else
                printf '%s [%s]: ' "$name" "$default"
                IFS= read -r reply || reply=""
                reply=${reply%$'\r'}
                answer=${reply:-$default}
            fi
            problem=$(check "$name" "$answer")
            if [ -z "$problem" ]; then
                break
            fi
            echo "  Not accepted: $problem."
        done
    else
        problem=$(check "$name" "$answer")
        if [ -n "$problem" ]; then
            echo "$name in .env is not accepted: $problem." >&2
            exit 1
        fi
    fi
    if is_path "$name"; then
        answer=$(normal_path "$answer")
    fi
    put "$name" "$answer"
    env_line "$name" "$answer" >> "$out"
done 3< "$TEMPLATE"

if [ -f "$TARGET" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        if parse_line "$line"; then
            case "$known" in
                *" $key "*) ;;
                *) extra="$extra$line"$'\n' ;;
            esac
        fi
    done < "$TARGET"
fi
if [ -n "$extra" ]; then
    printf '\n# Not in .env.example, kept as found.\n%s' "$extra" >> "$out"
fi

if ! mv "$out" "$TARGET"; then
    echo "Cannot write $TARGET." >&2
    exit 1
fi
trap - EXIT
echo
echo "Wrote $TARGET."

note() {
    echo "  ! $1"
}

data=$(get DOLT_DATA_DIR)
if [ ! -d "$data" ]; then
    reply=n
    if [ "$ask" -eq 1 ]; then
        printf '%s does not exist. Create it? [y/N]: ' "$data"
        IFS= read -r reply || reply=n
    fi
    case "$reply" in
        y|Y|yes)
            if ! mkdir -p "$data"; then
                note "DOLT_DATA_DIR: cannot create $data. Create it and give it to uid 1000."
            fi ;;
        *) note "DOLT_DATA_DIR: $data does not exist. The server does not start without it." ;;
    esac
fi
# Linux only: Docker Desktop maps the owner, and its stat has no -c.
owner=$(stat -c %u "$data" 2>/dev/null) || owner=""
if [ -n "$owner" ] && [ "$owner" -ne 1000 ]; then
    note "DOLT_DATA_DIR: $data belongs to uid $owner. It must be writable by uid 1000, the container's user."
fi

repo=$(get BACKUP_REPO_DIR)
if ! git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    note "BACKUP_REPO_DIR: $repo is not a git repository. The sync has nothing to commit to."
fi

ssh=$(get SSH_DIR)
if [ ! -d "$ssh" ]; then
    if mkdir -p "$ssh" 2>/dev/null && chmod 700 "$ssh"; then
        echo "  Created $ssh for the SSH key."
    else
        note "SSH_DIR: cannot create $ssh."
    fi
fi
# The sync adds every file in its repository that git does not ignore.
top=$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null) || top=""
for name in DOLT_DATA_DIR SSH_DIR; do
    dir=$(cd "$(get "$name")" 2>/dev/null && pwd -P) || dir=""
    if [ -z "$top" ] || [ -z "$dir" ]; then
        continue
    fi
    case "$dir/" in
        "$top"/*)
            if ! git -C "$top" check-ignore -q "$dir/file"; then
                note "$name: $(get "$name") is in the git repository and git does not ignore it. The sync would commit and push its files. Add it to .gitignore."
            fi ;;
    esac
done

key_found=0
for name in id_ed25519 id_rsa id_ecdsa; do
    if [ -f "$ssh/$name" ]; then
        key_found=1
    fi
done
if [ -z "$(get GITHUB_TOKEN)" ] && [ "$key_found" -eq 0 ]; then
    note "No GITHUB_TOKEN and no id_ed25519, id_rsa or id_ecdsa in $ssh: the sync commits but does not push."
fi

for name in ENTRYPOINT_SCRIPT SYNC_SCRIPT; do
    if [ ! -f "$(get "$name")" ]; then
        note "$name: $(get "$name") is not a file. The server does not start without it."
    fi
done

address=$(get DOLT_BIND_ADDRESS)
if [ "$address" != 127.0.0.1 ] && [ "$address" != ::1 ]; then
    note "DOLT_BIND_ADDRESS: $address opens the server, whose root user has no password, to other machines."
fi

echo "Apply with: make restart"
