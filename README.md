# Git Daily Backup

`git-daily-backup.sh` is an interactive Bash script that exports the files changed by commits in the current Git repository.

It was built for daily project backups. Git history is not always easy for non-technical clients to read, so this script turns selected commits into ordinary folders and files that anyone can open directly.

The script scans the full commit history, shows each commit with its changed-file counts and total size, and then lets you choose exactly which commits to export.

## Requirements

- Git
- Bash (Git Bash on Windows works)
- `tar` (included with Git Bash)

## Usage

Open Git Bash in the repository you want to back up and run:

```bash
bash /path/to/git-daily-backup.sh
```

For example, if the script is on your Desktop:

```bash
bash /c/Users/M.Shabani/Desktop/git/git-daily-backup.sh
```

## Selecting commits

When prompted, enter the commit numbers in any of these forms:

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

`Backup_All` is a single combined folder, not one folder per commit. The script applies the selected commits from oldest to newest, so if multiple selected commits change the same file, `Backup_All` keeps the version from the newest selected commit. If a deletion commit is selected, the deleted file is removed from `Backup_All` as well.

Each backup folder includes a `_backup_changes.log` file that records the commit hash, commit message, change type, and affected path.

## Notes

- The script only reads Git history; it does not create commits or modify tracked files.
- Existing backup folders are kept. Running the script again can add to or update them.
- Backup folders contain only files changed by the selected commits, not a complete checkout of the repository at a specific commit.
