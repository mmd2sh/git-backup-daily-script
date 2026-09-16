#!/usr/bin/env bash

set -u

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

# Number of files extracted in one git archive operation.
# Higher = faster, but progress updates are less frequent.
ARCHIVE_CHUNK_SIZE=100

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

    if command -v numfmt >/dev/null 2>&1; then
        numfmt --to=iec-i --suffix=B "$bytes" 2>/dev/null || echo "${bytes}B"
    else
        echo "${bytes}B"
    fi
}

get_parent() {
    # A root commit has no parent. Verification avoids echoing an unresolved
    # revision (such as "<hash>^") that would be mistaken for a parent hash.
    git rev-parse --verify --quiet "$1^" || true
}

# ------------------------------------------------------------
# Produce changes for a commit relative to its first parent.
#
# Output:
# A<TAB>file
# M<TAB>file
# D<TAB>file
# R100<TAB>old<TAB>new
# ------------------------------------------------------------

emit_changes() {
    local commit="$1"
    local parent

    parent="$(get_parent "$commit")"

    if [[ -n "$parent" ]]; then
        git diff-tree \
            --no-commit-id \
            --name-status \
            -r \
            -M \
            -C \
            "$parent" \
            "$commit"
    else
        git diff-tree \
            --root \
            --no-commit-id \
            --name-status \
            -r \
            -M \
            -C \
            "$commit"
    fi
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

for ((i = 0; i < TOTAL_COMMITS; i++)); do

    commit="${COMMITS[$i]}"
    index=$((i + 1))

    short_hash="$(git rev-parse --short "$commit")"

    date="$(
        git show \
            -s \
            --format='%cd' \
            --date=format:'%Y-%m-%d' \
            "$commit"
    )"

    message="$(
        git show \
            -s \
            --format='%s' \
            "$commit"
    )"

    change_file="$TMP_DIR/$i.changes"

    # --------------------------------------------------------
    # First collect changed-file list.
    # We show an animated indicator because percentage cannot
    # be calculated until Git has told us how many files exist.
    # --------------------------------------------------------

    emit_changes "$commit" > "$change_file" &

    diff_pid=$!

    spinner='|/-\'
    spinner_index=0

    while kill -0 "$diff_pid" 2>/dev/null; do

        spinner_char="${spinner:$spinner_index:1}"

        printf '\rCommit %d/%d | %s | indexing files... %s' \
            "$index" \
            "$TOTAL_COMMITS" \
            "$short_hash" \
            "$spinner_char"

        spinner_index=$(( (spinner_index + 1) % 4 ))

        sleep 0.1
    done

    wait "$diff_pid"

    file_count="$(wc -l < "$change_file")"
    file_count="${file_count// /}"

    added=0
    modified=0
    deleted=0
    renamed=0

    declare -a SIZE_SPECS=()

    parent="$(get_parent "$commit")"

    # --------------------------------------------------------
    # Build one batch of Git object requests.
    # --------------------------------------------------------

    while IFS=$'\t' read -r status path1 path2; do

        [[ -z "${status:-}" ]] && continue

        code="${status:0:1}"

        case "$code" in

            A)
                added=$((added + 1))
                SIZE_SPECS+=("$commit:$path1")
                ;;

            M)
                modified=$((modified + 1))
                SIZE_SPECS+=("$commit:$path1")
                ;;

            D)
                deleted=$((deleted + 1))

                if [[ -n "$parent" ]]; then
                    SIZE_SPECS+=("$parent:$path1")
                else
                    SIZE_SPECS+=("")
                fi
                ;;

            R)
                renamed=$((renamed + 1))
                SIZE_SPECS+=("$commit:$path2")
                ;;

            C)
                added=$((added + 1))
                SIZE_SPECS+=("$commit:$path2")
                ;;

            *)
                modified=$((modified + 1))
                SIZE_SPECS+=("$commit:$path1")
                ;;

        esac

    done < "$change_file"

    # --------------------------------------------------------
    # Ask Git for ALL sizes using ONE persistent process.
    #
    # This is much faster than:
    #
    # git cat-file -s ...
    #
    # once per file.
    # --------------------------------------------------------

    total_size=0
    scanned_files=0

    if (( file_count > 0 )); then

        while IFS= read -r size_result; do

            scanned_files=$((scanned_files + 1))

            if [[ "$size_result" =~ ^[0-9]+$ ]]; then
                total_size=$((total_size + size_result))
            fi

            percent=$((scanned_files * 100 / file_count))

            printf '\rCommit %d/%d | %s | %3d%% | %d/%d files | %s' \
                "$index" \
                "$TOTAL_COMMITS" \
                "$short_hash" \
                "$percent" \
                "$scanned_files" \
                "$file_count" \
                "$(human_size "$total_size")"

        done < <(
            printf '%s\n' "${SIZE_SPECS[@]}" |
                git cat-file --batch-check='%(objectsize)' 2>/dev/null
        )

    else

        percent=100

    fi

    clear_line

    COMMIT_DATES[$i]="$date"
    COMMIT_MESSAGES[$i]="$message"
    COMMIT_SHORT_HASHES[$i]="$short_hash"

    COMMIT_ADDED[$i]="$added"
    COMMIT_MODIFIED[$i]="$modified"
    COMMIT_DELETED[$i]="$deleted"
    COMMIT_RENAMED[$i]="$renamed"

    COMMIT_FILE_COUNTS[$i]="$file_count"
    COMMIT_SIZES[$i]="$total_size"

    printf 'Scanned %d/%d | %s | 100%% | %d files | %s\n' \
        "$index" \
        "$TOTAL_COMMITS" \
        "$short_hash" \
        "$file_count" \
        "$(human_size "$total_size")"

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

    commit_file_count="${COMMIT_FILE_COUNTS[$i]}"

    backup_dir="$BACKUP_ROOT/Backup-$date"

    mkdir -p "$backup_dir"

    change_file="$TMP_DIR/$i.changes"

    processed_commits=$((processed_commits + 1))

    declare -a ARCHIVE_PATHS=()
    declare -a DELETE_PATHS=()

    # --------------------------------------------------------
    # Build archive/delete lists
    # --------------------------------------------------------

    while IFS=$'\t' read -r status path1 path2; do

        [[ -z "${status:-}" ]] && continue

        code="${status:0:1}"

        case "$code" in

            D)
                DELETE_PATHS+=("$path1")
                ;;

            R)
                DELETE_PATHS+=("$path1")
                ARCHIVE_PATHS+=("$path2")
                ;;

            C)
                ARCHIVE_PATHS+=("$path2")
                ;;

            *)
                ARCHIVE_PATHS+=("$path1")
                ;;

        esac

        case "$code" in

            R)
                printf '%s | %s | RENAMED | %s -> %s\n' \
                    "$short_hash" \
                    "$message" \
                    "$path1" \
                    "$path2" \
                    | tee -a "$backup_dir/_backup_changes.log" \
                        "$ALL_BACKUP_DIR/_backup_changes.log" >/dev/null
                ;;

            *)
                printf '%s | %s | %s | %s\n' \
                    "$short_hash" \
                    "$message" \
                    "$code" \
                    "$path1" \
                    | tee -a "$backup_dir/_backup_changes.log" \
                        "$ALL_BACKUP_DIR/_backup_changes.log" >/dev/null
                ;;

        esac

    done < "$change_file"

    commit_done=0

    # --------------------------------------------------------
    # Deleted / renamed old paths
    # --------------------------------------------------------

    for path in "${DELETE_PATHS[@]}"; do

        destination="$backup_dir/$path"

        rm -f -- "$destination"
        rm -f -- "$ALL_BACKUP_DIR/$path"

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

    # --------------------------------------------------------
    # Extract changed files in chunks using git archive.
    #
    # IMPORTANT:
    #
    # This replaces hundreds/thousands of:
    #
    #   git show commit:file > file
    #
    # calls with only a few git archive processes.
    # --------------------------------------------------------

    archive_count="${#ARCHIVE_PATHS[@]}"

    chunk_start=0

    while (( chunk_start < archive_count )); do

        chunk_size="$ARCHIVE_CHUNK_SIZE"

        remaining=$((archive_count - chunk_start))

        if (( remaining < chunk_size )); then
            chunk_size="$remaining"
        fi

        chunk=(
            "${ARCHIVE_PATHS[@]:chunk_start:chunk_size}"
        )

        literal_chunk=()

        for path in "${chunk[@]}"; do
            literal_chunk+=(":(literal)$path")
        done

        first_path="${chunk[0]}"
        last_path="${chunk[$((chunk_size - 1))]}"

        predicted_done=$((commit_done + chunk_size))

        if (( commit_file_count > 0 )); then
            predicted_percent=$((predicted_done * 100 / commit_file_count))
        else
            predicted_percent=100
        fi

        predicted_overall=$(((processed_files + chunk_size) * 100 / SELECTED_FILE_COUNT))

        printf '\rBackup %d/%d | %s | %3d%% | overall %3d%% | files %d-%d | %s' \
            "$processed_commits" \
            "$SELECTED_COMMIT_COUNT" \
            "$short_hash" \
            "$predicted_percent" \
            "$predicted_overall" \
            "$((chunk_start + 1))" \
            "$((chunk_start + chunk_size))" \
            "$first_path"

        archive_file="$TMP_DIR/$i.$chunk_start.tar"

        if ! git archive \
            --format=tar \
            "$commit" \
            -- \
            "${literal_chunk[@]}" > "$archive_file" ||
            ! tar -xf "$archive_file" -C "$backup_dir" ||
            ! tar -xf "$archive_file" -C "$ALL_BACKUP_DIR"; then

            clear_line

            echo -e "${RED}Backup failed.${RESET}"
            echo "Commit: $commit"
            echo "File range: $first_path -> $last_path"

            exit 1
        fi

        rm -f -- "$archive_file"

        commit_done=$((commit_done + chunk_size))
        processed_files=$((processed_files + chunk_size))

        chunk_start=$((chunk_start + chunk_size))

    done

    clear_line

    printf 'Backup %d/%d | %s | 100%% | %d files | %s | %s\n' \
        "$processed_commits" \
        "$SELECTED_COMMIT_COUNT" \
        "$short_hash" \
        "$commit_file_count" \
        "$(human_size "${COMMIT_SIZES[$i]}")" \
        "$message"

done

echo
echo -e "${GREEN}${BOLD}Backup completed.${RESET}"
echo
echo "Commits : $processed_commits"
echo "Files   : $processed_files"
echo "Backup  : $REPO_ROOT/$BACKUP_ROOT"
echo "All     : $REPO_ROOT/$ALL_BACKUP_DIR"
echo
