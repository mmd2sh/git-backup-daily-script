#!/usr/bin/env bash

# ============================================================
# Git Daily Backup
#
# Interactively exports the files changed by selected commits
# from the current Git repository into plain backup folders
# under Backups/:
#
#   Backups/Backup-YYYY-MM-DD/  Files changed by commits on that date
#   Backups/Backup_All/         Combined final state of all selected commits
#
# How it works:
#   1. Scans the full commit history and shows each commit with its
#      changed-file counts, total size, and commit message.
#   2. Prompts for commit indexes to back up (for example: 1,3-5 or all).
#   3. Writes the changed files into per-date folders and builds
#      Backup_All by applying the selected commits in history order.
#   4. Logs every change in _backup_changes.log inside each backup folder.
#
# The script only reads Git history; it does not create commits or
# modify tracked repository files.
# ============================================================

set -u
set -o pipefail

# Install the exit handler before validation so startup errors stay visible too.
TMP_DIR=''

on_exit() {
    local exit_status=$?

    trap - EXIT

    if [[ -n "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi

    # Only wait when someone can respond; scheduled/piped runs must not hang.
    if [[ -t 0 ]]; then
        if (( exit_status != 0 )); then
            printf '\nThe backup stopped with an error (exit code %d).\n' "$exit_status" >&2
        fi
        read -r -p "Press Enter to close... " _ || true
    fi

    exit "$exit_status"
}

trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ============================================================
# Configuration
# ============================================================

BACKUP_ROOT="Backups"

# Maximum number of files extracted in one git archive operation.
# Higher = fewer git/tar processes = faster, but progress updates are less frequent.
# The actual chunk size is also capped by ARCHIVE_MAX_ARG_CHARS so long paths
# cannot exceed Windows' command-line limit.
ARCHIVE_CHUNK_SIZE=400
ARCHIVE_MAX_ARG_CHARS=20000

# Maximum number of paths removed per rm invocation during backup.
DELETE_BATCH_SIZE=200

# ============================================================
# Colors
# ============================================================

if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    RESET='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    CYAN=''
    BOLD=''
    RESET=''
fi

# ============================================================
# Helpers
# ============================================================

human_size() {
    local bytes="${1:-0}"

    # Pure-bash equivalent of: numfmt --to=iec-i --suffix=B
    # Avoids spawning a process for every displayed size.
    if ! [[ "$bytes" =~ ^[0-9]+$ ]]; then
        printf '0B'
        return
    fi

    if (( bytes < 1024 )); then
        printf '%dB' "$bytes"
        return
    fi

    local units=(KiB MiB GiB TiB PiB)
    local idx=0
    local divisor=1
    local value="$bytes"

    while (( value >= 1024 && idx < 5 )); do
        value=$((value / 1024))
        divisor=$((divisor * 1024))
        idx=$((idx + 1))
    done

    local whole=$((bytes / divisor))
    local remainder=$((bytes % divisor))
    local tenth=$(( (remainder * 10 + divisor / 2) / divisor ))

    if (( tenth == 10 )); then
        whole=$((whole + 1))
        tenth=0
    fi

    printf '%d.%d%sB' "$whole" "$tenth" "${units[$((idx - 1))]}"
}

clear_line() {
    printf '\r\033[K'
}

# ============================================================
# Validate repository
# ============================================================

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo -e "${RED}Error: current directory is not inside a Git repository.${RESET}"
    exit 1
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT" || exit 1

# ============================================================
# Temporary cache
# ============================================================

TMP_DIR="$(mktemp -d)"

# ============================================================
# Get commits
# ============================================================

mapfile -t COMMITS < <(
    git rev-list --reverse HEAD
)

TOTAL_COMMITS="${#COMMITS[@]}"

if (( TOTAL_COMMITS == 0 )); then
    echo "No commits found."
    exit 0
fi

declare -a COMMIT_DATES
declare -a COMMIT_MESSAGES
declare -a COMMIT_SHORT_HASHES

declare -a COMMIT_ADDED
declare -a COMMIT_MODIFIED
declare -a COMMIT_DELETED
declare -a COMMIT_RENAMED

declare -a COMMIT_FILE_COUNTS
declare -a COMMIT_SIZES

echo
echo -e "${BOLD}${CYAN}Repository:${RESET} $REPO_ROOT"
echo -e "${BOLD}Commits:${RESET}    $TOTAL_COMMITS"
echo

# ============================================================
# SCAN COMMITS
# ============================================================

echo -e "${BOLD}Scanning repository history...${RESET}"
echo

print_scanned_commit() {
    local idx="$1"
    local size="$2"

    printf 'Scanned %d/%d | %s | 100%% | %d files | %s\n' \
        "$((idx + 1))" \
        "$TOTAL_COMMITS" \
        "${COMMIT_SHORT_HASHES[$idx]}" \
        "${COMMIT_FILE_COUNTS[$idx]:-0}" \
        "$(human_size "$size")"
}

# ------------------------------------------------------------
# Stream metadata + raw diffs for every commit from ONE git log
# process.  This replaces 5-6 git processes per commit.
#
# Output tokens are NUL-separated (-z); paths are literal.
# Each commit header starts with \x1e and has fields separated
# by \x1f: full hash, short hash, date, subject.
# Raw diff entries look like:
#   :<oldmode> <newmode> <oldsha> <newsha> <status>\0<path>\0
# and for R/C: ...<status>\0<oldpath>\0<newpath>\0
# ------------------------------------------------------------

SIZE_INPUT="$TMP_DIR/size_input"
: > "$SIZE_INPUT"
exec 3>"$SIZE_INPUT"

declare -a COMMIT_SIZE_COUNTS=()

SCAN_INDEX=-1
file_count=0
added=0
modified=0
deleted=0
renamed=0

pending_paths=0
meta_status=''
meta_code=''
meta_oldsha=''
meta_newsha=''
meta_path1=''

while IFS= read -r -d '' token; do

    # git log puts a newline (CRLF on Windows) after the formatted
    # commit header, before the first raw diff token. Strip it only
    # in the header/raw-metadata state so real paths are untouched.
    if (( pending_paths == 0 )); then
        while [[ "$token" == $'\r'* || "$token" == $'\n'* ]]; do
            token="${token:1}"
        done
        [[ -z "$token" ]] && continue
    fi

    if (( pending_paths == 0 )) && [[ "$token" != :* ]]; then

        # Finish previous commit before starting the next one.
        if (( SCAN_INDEX >= 0 )); then
            COMMIT_ADDED[$SCAN_INDEX]="$added"
            COMMIT_MODIFIED[$SCAN_INDEX]="$modified"
            COMMIT_DELETED[$SCAN_INDEX]="$deleted"
            COMMIT_RENAMED[$SCAN_INDEX]="$renamed"
            COMMIT_FILE_COUNTS[$SCAN_INDEX]="$file_count"
            exec 4>&-
        fi

        header="${token#$'\x1e'}"
        IFS=$'\x1f' read -r commit short_hash date message <<< "$header"

        SCAN_INDEX=$((SCAN_INDEX + 1))

        COMMITS[$SCAN_INDEX]="$commit"
        COMMIT_DATES[$SCAN_INDEX]="$date"
        COMMIT_MESSAGES[$SCAN_INDEX]="$message"
        COMMIT_SHORT_HASHES[$SCAN_INDEX]="$short_hash"
        COMMIT_SIZE_COUNTS[$SCAN_INDEX]=0

        file_count=0
        added=0
        modified=0
        deleted=0
        renamed=0

        change_file="$TMP_DIR/$SCAN_INDEX.changes"
        exec 4>"$change_file"

        printf '\rIndexing history... commit %d/%d' \
            "$((SCAN_INDEX + 1))" \
            "$TOTAL_COMMITS"

        continue
    fi

    if (( pending_paths == 0 )); then

        # Raw diff metadata token.
        rest="${token#:}"
        oldmode="${rest%% *}"; rest="${rest#* }"
        newmode="${rest%% *}"; rest="${rest#* }"
        meta_oldsha="${rest%% *}"; rest="${rest#* }"
        meta_newsha="${rest%% *}"; rest="${rest#* }"
        meta_status="$rest"
        meta_code="${meta_status:0:1}"

        if [[ "$meta_code" == "R" || "$meta_code" == "C" ]]; then
            pending_paths=2
        else
            pending_paths=1
        fi

        continue
    fi

    if (( pending_paths == 2 )); then
        meta_path1="$token"
        pending_paths=1
        continue
    fi

    # pending_paths == 1 : final path token completes the entry.
    if [[ "$meta_code" == "R" || "$meta_code" == "C" ]]; then
        path1="$meta_path1"
        path2="$token"
        printf '%s\t%s\t%s\n' "$meta_status" "$path1" "$path2" >&4
    else
        path1="$token"
        path2=''
        printf '%s\t%s\n' "$meta_status" "$path1" >&4
    fi

    pending_paths=0
    file_count=$((file_count + 1))

    case "$meta_code" in
        A)
            added=$((added + 1))
            size_sha="$meta_newsha"
            ;;
        D)
            deleted=$((deleted + 1))
            size_sha="$meta_oldsha"
            ;;
        R)
            renamed=$((renamed + 1))
            size_sha="$meta_newsha"
            ;;
        C)
            added=$((added + 1))
            size_sha="$meta_newsha"
            ;;
        *)
            modified=$((modified + 1))
            size_sha="$meta_newsha"
            ;;
    esac

    if [[ -n "$size_sha" && "$size_sha" != 0000000* ]]; then
        printf '%s\n' "$size_sha" >&3
        COMMIT_SIZE_COUNTS[$SCAN_INDEX]=$(( ${COMMIT_SIZE_COUNTS[$SCAN_INDEX]:-0} + 1 ))
    fi

done < <(
    git log \
        --reverse \
        --root \
        --diff-merges=first-parent \
        -M \
        -C \
        --raw \
        -z \
        --date=format:'%Y-%m-%d' \
        --format='%x1e%H%x1f%h%x1f%cd%x1f%s' \
        HEAD
)

if (( SCAN_INDEX >= 0 )); then
    COMMIT_ADDED[$SCAN_INDEX]="$added"
    COMMIT_MODIFIED[$SCAN_INDEX]="$modified"
    COMMIT_DELETED[$SCAN_INDEX]="$deleted"
    COMMIT_RENAMED[$SCAN_INDEX]="$renamed"
    COMMIT_FILE_COUNTS[$SCAN_INDEX]="$file_count"
    exec 4>&-
fi

exec 3>&-

clear_line

# ------------------------------------------------------------
# Resolve every blob size with ONE persistent cat-file process.
# ------------------------------------------------------------

commit_i=0
total_size=0

while (( commit_i < TOTAL_COMMITS )); do
    if (( ${COMMIT_SIZE_COUNTS[$commit_i]:-0} == 0 )); then
        COMMIT_SIZES[$commit_i]=0
        print_scanned_commit "$commit_i" 0
        commit_i=$((commit_i + 1))
    else
        break
    fi
done

remaining="${COMMIT_SIZE_COUNTS[$commit_i]:-0}"

while IFS= read -r size_result; do

    if [[ "$size_result" =~ ^[0-9]+$ ]]; then
        total_size=$((total_size + size_result))
    fi

    remaining=$((remaining - 1))

    if (( remaining == 0 )); then

        COMMIT_SIZES[$commit_i]="$total_size"
        print_scanned_commit "$commit_i" "$total_size"

        commit_i=$((commit_i + 1))
        total_size=0

        while (( commit_i < TOTAL_COMMITS )) &&
              (( ${COMMIT_SIZE_COUNTS[$commit_i]:-0} == 0 )); do
            COMMIT_SIZES[$commit_i]=0
            print_scanned_commit "$commit_i" 0
            commit_i=$((commit_i + 1))
        done

        remaining="${COMMIT_SIZE_COUNTS[$commit_i]:-0}"
    fi

done < <(
    git cat-file --batch-check='%(objectsize)' \
        < "$SIZE_INPUT" 2>/dev/null
)

while (( commit_i < TOTAL_COMMITS )); do
    COMMIT_SIZES[$commit_i]=0
    print_scanned_commit "$commit_i" 0
    commit_i=$((commit_i + 1))
done

echo
echo -e "${GREEN}${BOLD}Scan completed.${RESET}"
echo

# ============================================================
# SHOW COMMITS
# ============================================================

echo -e "${BOLD}Available commits:${RESET}"
echo

for ((i = 0; i < TOTAL_COMMITS; i++)); do

    printf '%d- %s - (+%d) (-%d) (M:%d) (R:%d) - %s - %s\n' \
        "$((i + 1))" \
        "${COMMIT_SHORT_HASHES[$i]}" \
        "${COMMIT_ADDED[$i]}" \
        "${COMMIT_DELETED[$i]}" \
        "${COMMIT_MODIFIED[$i]}" \
        "${COMMIT_RENAMED[$i]}" \
        "$(human_size "${COMMIT_SIZES[$i]}")" \
        "${COMMIT_MESSAGES[$i]}"

done

echo
echo "Examples: 1 | 1,4,7 | 1-10 | 1-5,9,12-18 | all"
echo

read -r -p "Which commit indexes should be included? " selection

selection="${selection// /}"

# ============================================================
# PARSE SELECTION
# ============================================================

declare -A SELECTED

if [[ "$selection" == "all" ||
      "$selection" == "ALL" ||
      "$selection" == "*" ]]; then

    for ((i = 1; i <= TOTAL_COMMITS; i++)); do
        SELECTED["$i"]=1
    done

else

    IFS=',' read -ra PARTS <<< "$selection"

    for part in "${PARTS[@]}"; do

        if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then

            start="${BASH_REMATCH[1]}"
            end="${BASH_REMATCH[2]}"

            if (( start > end )); then
                temp="$start"
                start="$end"
                end="$temp"
            fi

            for ((n = start; n <= end; n++)); do

                if (( n >= 1 && n <= TOTAL_COMMITS )); then
                    SELECTED["$n"]=1
                else
                    echo "Ignoring invalid index: $n"
                fi

            done

        elif [[ "$part" =~ ^[0-9]+$ ]]; then

            if (( part >= 1 && part <= TOTAL_COMMITS )); then
                SELECTED["$part"]=1
            else
                echo "Ignoring invalid index: $part"
            fi

        else
            echo "Ignoring invalid value: $part"
        fi

    done

fi

# ============================================================
# SELECTED TOTALS
# ============================================================

SELECTED_COMMIT_COUNT=0
SELECTED_FILE_COUNT=0
SELECTED_SIZE=0

for ((i = 1; i <= TOTAL_COMMITS; i++)); do

    if [[ -n "${SELECTED[$i]:-}" ]]; then

        array_index=$((i - 1))

        SELECTED_COMMIT_COUNT=$((SELECTED_COMMIT_COUNT + 1))

        SELECTED_FILE_COUNT=$((SELECTED_FILE_COUNT + COMMIT_FILE_COUNTS[array_index]))

        SELECTED_SIZE=$((SELECTED_SIZE + COMMIT_SIZES[array_index]))

    fi

done

if (( SELECTED_COMMIT_COUNT == 0 )); then
    echo
    echo -e "${RED}No valid commits selected.${RESET}"
    exit 1
fi

echo
echo -e "${BOLD}Selected:${RESET} $SELECTED_COMMIT_COUNT commits | $SELECTED_FILE_COUNT files | $(human_size "$SELECTED_SIZE")"
echo

mkdir -p "$BACKUP_ROOT"

# Keep one combined backup containing the files from every selected commit.
# Selected commits are applied in history order, so later selected changes win.
ALL_BACKUP_DIR="$BACKUP_ROOT/Backup_All"
mkdir -p "$ALL_BACKUP_DIR"
ALL_BACKUP_ABS="$REPO_ROOT/$ALL_BACKUP_DIR"

# Final state of each path across the selected commits (path -> date of
# the last selected commit that writes it).  Deleted paths are removed
# from this map.  Backup_All is populated from the per-date backup
# folders at the end, so files are only extracted once per commit.
declare -A ALL_FINAL_DATE=()

# Final version of each path inside each per-date folder.
# Key format: "<date>\t<path>" -> source commit hash.
declare -A DATE_PATH_SOURCE=()

# Commit hash -> date, used when materializing the per-date folders.
declare -A COMMIT_DATE_BY_HASH=()

# ============================================================
# BACKUP
# ============================================================

processed_commits=0
processed_files=0

echo -e "${BOLD}${GREEN}Starting backup...${RESET}"
echo

for ((selected_index = 1;
      selected_index <= TOTAL_COMMITS;
      selected_index++)); do

    [[ -n "${SELECTED[$selected_index]:-}" ]] || continue

    i=$((selected_index - 1))

    commit="${COMMITS[$i]}"
    short_hash="${COMMIT_SHORT_HASHES[$i]}"
    date="${COMMIT_DATES[$i]}"
    message="${COMMIT_MESSAGES[$i]}"

    COMMIT_DATE_BY_HASH["$commit"]="$date"

    commit_file_count="${COMMIT_FILE_COUNTS[$i]}"

    backup_dir="$BACKUP_ROOT/Backup-$date"

    mkdir -p "$backup_dir"

    change_file="$TMP_DIR/$i.changes"

    processed_commits=$((processed_commits + 1))

    declare -a DELETE_PATHS=()
    archive_count=0

    # --------------------------------------------------------
    # Build archive/delete lists and write the change log.
    # Writing through already-open file descriptors avoids
    # spawning tee once per changed file.
    # --------------------------------------------------------

    exec 5>>"$backup_dir/_backup_changes.log"
    exec 6>>"$ALL_BACKUP_DIR/_backup_changes.log"

    while IFS=$'\t' read -r status path1 path2; do

        [[ -z "${status:-}" ]] && continue

        code="${status:0:1}"

        case "$code" in

            D)
                DELETE_PATHS+=("$path1")
                key="$date"$'\t'"$path1"
                unset 'DATE_PATH_SOURCE[$key]'
                unset 'ALL_FINAL_DATE[$path1]'
                ;;

            R)
                DELETE_PATHS+=("$path1")
                archive_count=$((archive_count + 1))
                key="$date"$'\t'"$path1"
                unset 'DATE_PATH_SOURCE[$key]'
                unset 'ALL_FINAL_DATE[$path1]'
                key="$date"$'\t'"$path2"
                DATE_PATH_SOURCE["$key"]="$commit"
                ALL_FINAL_DATE["$path2"]="$date"
                ;;

            C)
                archive_count=$((archive_count + 1))
                key="$date"$'\t'"$path2"
                DATE_PATH_SOURCE["$key"]="$commit"
                ALL_FINAL_DATE["$path2"]="$date"
                ;;

            *)
                archive_count=$((archive_count + 1))
                key="$date"$'\t'"$path1"
                DATE_PATH_SOURCE["$key"]="$commit"
                ALL_FINAL_DATE["$path1"]="$date"
                ;;

        esac

        case "$code" in

            R)
                printf '%s | %s | RENAMED | %s -> %s\n' \
                    "$short_hash" \
                    "$message" \
                    "$path1" \
                    "$path2" >&5
                printf '%s | %s | RENAMED | %s -> %s\n' \
                    "$short_hash" \
                    "$message" \
                    "$path1" \
                    "$path2" >&6
                ;;

            *)
                printf '%s | %s | %s | %s\n' \
                    "$short_hash" \
                    "$message" \
                    "$code" \
                    "$path1" >&5
                printf '%s | %s | %s | %s\n' \
                    "$short_hash" \
                    "$message" \
                    "$code" \
                    "$path1" >&6
                ;;

        esac

    done < "$change_file"

    exec 5>&-
    exec 6>&-

    commit_done=0

    # --------------------------------------------------------
    # Deleted / renamed old paths (removed in batches)
    # --------------------------------------------------------

    declare -a DELETE_ARGS=()

    for path in "${DELETE_PATHS[@]}"; do

        DELETE_ARGS+=("$backup_dir/$path" "$ALL_BACKUP_DIR/$path")

        if (( ${#DELETE_ARGS[@]} >= DELETE_BATCH_SIZE )); then
            rm -f -- "${DELETE_ARGS[@]}"
            DELETE_ARGS=()
        fi

        commit_done=$((commit_done + 1))
        processed_files=$((processed_files + 1))

        if (( commit_file_count > 0 )); then
            commit_percent=$((commit_done * 100 / commit_file_count))
        else
            commit_percent=100
        fi

        overall_percent=$((processed_files * 100 / SELECTED_FILE_COUNT))

        printf '\rBackup %d/%d | %s | %3d%% | overall %3d%% | delete | %s' \
            "$processed_commits" \
            "$SELECTED_COMMIT_COUNT" \
            "$short_hash" \
            "$commit_percent" \
            "$overall_percent" \
            "$path"

    done

    if (( ${#DELETE_ARGS[@]} > 0 )); then
        rm -f -- "${DELETE_ARGS[@]}"
    fi

    processed_files=$((processed_files + archive_count))

    clear_line

    printf 'Backup %d/%d | %s | 100%% | %d files | %s | %s\n' \
        "$processed_commits" \
        "$SELECTED_COMMIT_COUNT" \
        "$short_hash" \
        "$commit_file_count" \
        "$(human_size "${COMMIT_SIZES[$i]}")" \
        "$message"

done

clear_line

# ------------------------------------------------------------
# Materialize each per-date backup folder with only the final
# version of each path it contains.  Paths are grouped by the
# commit that wrote them, so every commit is archived at most
# once, and later commits on the same date do not rewrite files
# that are immediately overwritten.
# ------------------------------------------------------------

if (( ${#DATE_PATH_SOURCE[@]} > 0 )); then

    echo -e "${BOLD}Writing backup files...${RESET}"

    MATERIALIZE_DIR="$TMP_DIR/materialize"
    mkdir -p "$MATERIALIZE_DIR"

    for key in "${!DATE_PATH_SOURCE[@]}"; do
        source_commit="${DATE_PATH_SOURCE[$key]}"
        path="${key#*$'\t'}"
        printf '%s\n' "$path" >> "$MATERIALIZE_DIR/$source_commit.list"
    done

    LIST_FILES=("$MATERIALIZE_DIR"/*.list)
    if [[ ! -e "${LIST_FILES[0]:-}" ]]; then
        LIST_FILES=()
    fi

    mat_total="${#LIST_FILES[@]}"
    mat_index=0

    for list_file in "${LIST_FILES[@]}"; do

        mat_index=$((mat_index + 1))

        source_commit="${list_file##*/}"
        source_commit="${source_commit%.list}"
        source_date="${COMMIT_DATE_BY_HASH[$source_commit]}"
        source_dir="$BACKUP_ROOT/Backup-$source_date"

        mkdir -p "$source_dir"

        printf '\rWriting backup files... commit %d/%d' \
            "$mat_index" "$mat_total"

        mapfile -t MATERIALIZE_PATHS < "$list_file"

        path_count="${#MATERIALIZE_PATHS[@]}"
        batch_start=0

        while (( batch_start < path_count )); do

            batch_end=$batch_start
            batch_args_len=0
            max_batch_end=$((batch_start + ARCHIVE_CHUNK_SIZE))

            while (( batch_end < path_count && batch_end < max_batch_end )); do
                candidate_path="${MATERIALIZE_PATHS[$batch_end]}"
                candidate_len=$(( ${#candidate_path} + 10 )) # ":(literal)" prefix

                if (( batch_end > batch_start &&
                      batch_args_len + candidate_len > ARCHIVE_MAX_ARG_CHARS )); then
                    break
                fi

                batch_args_len=$((batch_args_len + candidate_len))
                batch_end=$((batch_end + 1))
            done

            literal_batch=()

            for ((k = batch_start; k < batch_end; k++)); do
                literal_batch+=(":(literal)${MATERIALIZE_PATHS[$k]}")
            done

            if ! git archive \
                --format=tar \
                "$source_commit" \
                -- \
                "${literal_batch[@]}" |
                tar -xf - -C "$source_dir"; then

                clear_line

                echo -e "${RED}Backup failed.${RESET}"
                echo "Commit: $source_commit"
                echo "File range: ${MATERIALIZE_PATHS[$batch_start]} -> ${MATERIALIZE_PATHS[$((batch_end - 1))]}"

                exit 1
            fi

            batch_start=$batch_end
        done
    done

    clear_line
fi

# ------------------------------------------------------------
# Populate Backup_All with the final version of every surviving
# path, copying each file from the per-date folder that wrote it.
# ------------------------------------------------------------

if (( ${#ALL_FINAL_DATE[@]} > 0 )); then

    echo -e "${BOLD}Building combined backup...${RESET}"

    ALL_COPY_DIR="$TMP_DIR/all_copy"
    mkdir -p "$ALL_COPY_DIR"

    for path in "${!ALL_FINAL_DATE[@]}"; do
        date="${ALL_FINAL_DATE[$path]}"
        printf '%s\n' "$path" >> "$ALL_COPY_DIR/$date.list"
    done

    for list_file in "$ALL_COPY_DIR"/*.list; do

        [[ -e "$list_file" ]] || continue

        date="${list_file##*/}"
        date="${date%.list}"
        source_dir="$REPO_ROOT/$BACKUP_ROOT/Backup-$date"

        mapfile -t COPY_PATHS < "$list_file"

        COPY_BATCH=()
        COPY_BATCH_LEN=0

        for path in "${COPY_PATHS[@]}"; do

            path_len=$(( ${#path} + 1 ))

            if (( ${#COPY_BATCH[@]} >= DELETE_BATCH_SIZE ||
                  ( ${#COPY_BATCH[@]} > 0 &&
                    COPY_BATCH_LEN + path_len > ARCHIVE_MAX_ARG_CHARS ) )); then

                if ! ( cd "$source_dir" &&
                       cp -f --parents -- "${COPY_BATCH[@]}" "$ALL_BACKUP_ABS" ); then
                    echo -e "${RED}Backup failed while populating $ALL_BACKUP_DIR.${RESET}" >&2
                    exit 1
                fi

                COPY_BATCH=()
                COPY_BATCH_LEN=0
            fi

            COPY_BATCH+=("$path")
            COPY_BATCH_LEN=$((COPY_BATCH_LEN + path_len))

        done

        if (( ${#COPY_BATCH[@]} > 0 )); then
            if ! ( cd "$source_dir" &&
                   cp -f --parents -- "${COPY_BATCH[@]}" "$ALL_BACKUP_ABS" ); then
                echo -e "${RED}Backup failed while populating $ALL_BACKUP_DIR.${RESET}" >&2
                exit 1
            fi
        fi

    done

    clear_line
fi

echo
echo -e "${GREEN}${BOLD}Backup completed.${RESET}"
echo
echo "Commits : $processed_commits"
echo "Files   : $processed_files"
echo "Backup  : $REPO_ROOT/$BACKUP_ROOT"
echo "All     : $REPO_ROOT/$ALL_BACKUP_DIR"
echo
