# Codex Offload

Move Codex’s local state and desktop app data to an external drive on macOS. Back up your projectless workspace separately and restore it when you need it.

## Why I built it

I run Codex on a Mac mini with a small system disk. My projects fit on an external drive, but Codex still wrote its own data to the internal disk. I figured anyone who uses Codex long enough on any disk could run into the same problem.

I couldn’t find a straightforward migration for both data folders, so I tried symlinking them and the projectless workspace to the external drive. Codex reopened fine. Then I asked it to run `pwd`, and the command executor refused to start. The workspace symlink was the culprit.

Codex Offload automates the setup I wanted. It verifies the copies, keeps the workspace usable, and leaves me a way back while I check my chats, settings, and commands.

## Where the files go

| macOS path | Location after setup |
| --- | --- |
| `~/.codex` | Links to `DESTINATION/codex-home` on the external drive. |
| `~/Library/Application Support/Codex` | Links to `DESTINATION/codex-application-support` on the external drive. |
| `~/Documents/Codex` | Stays a real local directory. Optional snapshots go in `DESTINATION/workspace-backups`. |

### Why the projectless workspace stays local

The script enables `allow_symlinked_codex_home` for `~/.codex`. That opt-in applies only to Codex home. `~/Documents/Codex` is a separate writable workspace, and Codex’s command executor can reject a symlink there.

**If projectless chats generate most of your working files, those files will still take up space on the internal disk.** Backing up the workspace creates an extra copy. To keep new working files on the external drive, open a real folder there, such as `/Volumes/MyDrive/Projects/MyProject`, as a local project in Codex and start your chat from that project.

## Set up the external drive

Mount the drive and quit ChatGPT and any Codex CLI sessions. From the directory containing `setup-codex.sh`, run:

```sh
bash setup-codex.sh --destination "/Volumes/MyDrive/CodexData" --setup
```

Replace `MyDrive` with your volume name. The destination must be below a mounted volume in `/Volumes`. Its parent must already exist. The script can create the final directory.

Setup works with a fresh Codex install, existing local data, or a drive that already contains the Codex Offload directories. If destination data differs from your current local data, setup uses the destination data and keeps the differing local directories for review.

Every operation requires `--destination` and exactly one mode. Run `bash setup-codex.sh -h` to see all modes.

### Import from another Mac or drive

Setup reads from your current home directory by default. With `--setup`, use `--source` to copy from another Mac’s home directory or from a Codex Offload directory containing `codex-home` or `codex-application-support`.

```sh
bash setup-codex.sh \
  --setup \
  --source "/Volumes/OldDrive/CodexData" \
  --destination "/Volumes/MyDrive/CodexData"
```

The source stays intact. Import stops if it finds differing data at the destination. Importing Codex home requires Python 3 with the standard `sqlite3` module. Keep `rebase-import.py` beside `setup-codex.sh`.

When importing from another Mac’s home directory, setup copies its projectless files into `~/Documents/Codex` if your local workspace is missing. It preserves an existing local workspace. To restore a workspace snapshot from another drive, point `--destination` at the folder containing its `workspace-backups` directory and use the restore command below.

Import points chats at their copied transcripts through `~/.codex` and maps the old default projectless workspace to the local `~/Documents/Codex`. It also updates working-directory records in the copied transcripts. Subdirectories are mapped when they exist locally or are being copied into the local workspace.

Project chats keep their recorded working directories. Import reports transcript paths it couldn’t match and working directories that may still depend on the source. After setup, open Codex and check a few imported chats before disconnecting the source drive or deleting backups.

## Back up and restore projectless files

These commands work independently of offloading Codex’s state and desktop data. Quit ChatGPT and any Codex CLI sessions before backing up or restoring.

Create a dated, verified snapshot of `~/Documents/Codex`:

```sh
bash setup-codex.sh --destination "/Volumes/MyDrive/CodexData" --backup-documents
```

Snapshots live in `DESTINATION/workspace-backups`. Find the ID you want to restore:

```sh
bash setup-codex.sh --destination "/Volumes/MyDrive/CodexData" --list-documents-backups
```

Replace `SNAPSHOT_ID` with that ID:

```sh
bash setup-codex.sh --destination "/Volumes/MyDrive/CodexData" \
  --restore-documents SNAPSHOT_ID
```

Restore replaces the whole local workspace. If one already exists, the script keeps it beside the restored directory and prints its rollback path. The snapshot remains on the external drive.

## Verify and reclaim space

Setup checks the filesystem layout. To test Codex itself, reopen it, start a **new chat**, and ask it to run `pwd`. Check that your expected chats and settings are available.

Recheck the layout and measure local migration backups:

```sh
bash setup-codex.sh --destination "/Volumes/MyDrive/CodexData" --status
```

Once those checks pass, quit ChatGPT and any Codex CLI sessions again. To reclaim space, run:

```sh
bash setup-codex.sh --destination "/Volumes/MyDrive/CodexData" --delete-backups
```

Cleanup lists eligible migration backups and asks you to type `DELETE` before permanently removing them. It preserves conflicting local data, workspace snapshots, and workspace restore rollback copies.

## Before you rely on it

Codex Offload is a community macOS workaround. Keep the external drive mounted while using Codex after setup. Use a drive you trust. The offloaded folders can contain chat history and sign-in data, and workspace snapshots contain your projectless files.
