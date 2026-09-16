# Git Daily Backup

`git-daily-backup.sh` interactively backs up the files changed by selected commits in the current Git repository.

It scans the full history, shows each commit with its changed-file counts and size, then lets you choose exactly which commits to export.

## Requirements

- Git
- Bash (Git Bash on Windows works)
- `tar` (included with Git Bash)

`numfmt` is optional; it only makes displayed file sizes easier to read.

## Run

Open Git Bash in the repository you want to back up and run:

```bash
bash /path/to/git-daily-backup.sh
```

For example, if this project is on your Desktop:

```bash
bash /c/Users/M.Shabani/Desktop/git/git-daily-backup.sh
```

## Select commits

When prompted, enter commit indexes in any of these forms:

```text
1
1,4,7
1-10
1-5,9,12-18
all
```

The commit list is ordered from oldest to newest.

## Output

Backups are written inside the repository under `Backups/`:

```text
Backups/
|-- Backup-YYYY-MM-DD/
|   |-- changed-file.ext
|   `-- _backup_changes.log
`-- Backup_All/
    |-- files-from-all-selected-commits
    `-- _backup_changes.log
```

`Backup_All` is one combined folder, not a folder per commit. The script applies selected commits from oldest to newest, so if more than one selected commit changes the same file, `Backup_All` keeps the version from the newest selected commit. Deleted files are removed from `Backup_All` when their deletion commit is selected.

Each backup folder includes `_backup_changes.log`, which records the commit hash, message, change type, and affected path.

## Notes

- The script reads Git history only; it does not create commits or change tracked repository files.
- Existing backup folders are retained. Running the script again can add or update files in them.
- Backup contents represent changed files from the selected commits, rather than a complete checkout of the repository at a specific commit.
