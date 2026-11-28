"""Rebase chat paths inside a staged Codex home before publishing the import."""

import json
import os
from collections import defaultdict
from contextlib import closing
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile


SESSION_DIRS = ("sessions", "archived_sessions")


def absolute_path(value):
    if not isinstance(value, str) or "\0" in value:
        return None
    path = Path(value)
    return path if path.is_absolute() and ".." not in path.parts else None


def relative_to(path, root):
    try:
        return path.relative_to(root)
    except ValueError:
        return None


def volume_root(path):
    if path.parts[:2] == ("/", "Volumes") and len(path.parts) >= 3:
        return Path(*path.parts[:3])
    return None


def is_directory(path):
    try:
        return path.is_dir()
    except OSError:
        return False


class PathMappings:
    def __init__(self, staged, local_home, workspace, source_workspace, source):
        self.staged = staged
        self.local_home = local_home
        self.workspace = workspace
        self.source_workspace = source_workspace
        self.source = source
        self.old_volumes = {volume_root(source)} - {None, volume_root(staged)}
        self.unmatched_transcripts = set()
        self.unmatched_workspaces = set()
        self.files = {}
        self.by_name = defaultdict(list)
        for name in SESSION_DIRS:
            root = staged / name
            if root.is_symlink():
                raise ValueError(f"Expected an imported transcript directory at {root}")
            for file in root.rglob("*.jsonl"):
                if file.is_file() and not file.is_symlink() and file.resolve() == file:
                    suffix = file.relative_to(staged)
                    self.files[suffix] = file
                    self.by_name[file.name].append(suffix)

    def rollout(self, original):
        old = absolute_path(original)
        if old is not None:
            volume = volume_root(old)
            if volume is not None and volume != volume_root(self.staged):
                self.old_volumes.add(volume)
            suffixes = {
                Path(*old.parts[index:])
                for index, part in enumerate(old.parts[:-1])
                if part in SESSION_DIRS
            }
            matches = suffixes.intersection(self.files)
            if not matches and suffixes and old.name.endswith(".jsonl"):
                matches = self.by_name.get(old.name, ())
            if len(matches) == 1:
                return str(self.local_home / next(iter(matches)))
        if isinstance(original, str) and original:
            self.unmatched_transcripts.add(original)
        return original

    def projectless_suffix(self, old):
        for root in (self.workspace, self.source / "Documents/Codex"):
            suffix = relative_to(old, root)
            if suffix is not None:
                return suffix
        parts = old.parts
        for index, part in enumerate(parts):
            if (
                part == "Users"
                and (index == 1 or parts[:2] == ("/", "Volumes"))
                and parts[index + 2 : index + 4] == ("Documents", "Codex")
            ):
                return Path(*parts[index + 4 :])
        return None

    def cwd(self, original):
        old = absolute_path(original)
        if old is None:
            return original
        suffix = self.projectless_suffix(old)
        if suffix is not None:
            candidate = self.workspace / suffix
            # Setup creates the root and publishes any imported workspace before the home.
            if not suffix.parts or is_directory(candidate):
                return str(candidate)
            if self.source_workspace and is_directory(self.source_workspace / suffix):
                return str(candidate)

        if (
            not is_directory(old)
            or suffix is not None
            or relative_to(old, self.source) is not None
            or volume_root(old) in self.old_volumes
        ):
            self.unmatched_workspaces.add(original)
        return original


def rebase_database(database, mappings):
    if not database.is_file() or database.is_symlink() or database.resolve() != database:
        raise ValueError(f"Expected an imported SQLite database at {database}")
    for suffix in ("-wal", "-shm", "-journal"):
        sidecar = database.with_name(database.name + suffix)
        if sidecar.is_symlink() or (sidecar.exists() and not sidecar.is_file()):
            raise ValueError(f"Expected a regular SQLite sidecar at {sidecar}")
    with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True)) as db:
        columns = {column[1] for column in db.execute("PRAGMA table_info(threads)")}
        if not {"id", "rollout_path", "cwd"} <= columns:
            return 0, 0
        rows = db.execute("SELECT id, rollout_path, cwd FROM threads").fetchall()
        # Collect origin volumes for every row before deciding which workspaces to report.
        rollouts = [mappings.rollout(rollout) for _, rollout, _ in rows]
        changed_rollouts = changed_cwds = 0
        with db:
            for (thread_id, rollout, cwd), new_rollout in zip(rows, rollouts):
                new_cwd = mappings.cwd(cwd)
                if (new_rollout, new_cwd) != (rollout, cwd):
                    db.execute(
                        "UPDATE threads SET rollout_path = ?, cwd = ? WHERE id = ?",
                        (new_rollout, new_cwd, thread_id),
                    )
                    changed_rollouts += new_rollout != rollout
                    changed_cwds += new_cwd != cwd
    return changed_rollouts, changed_cwds


def rebase_transcript(file, mappings):
    changed = 0
    temporary = None
    try:
        with file.open("rb") as source, tempfile.NamedTemporaryFile(
            mode="wb", dir=file.parent, prefix=".rebase-", delete=False
        ) as output:
            temporary = Path(output.name)
            for line in source:
                try:
                    record = json.loads(line)
                except (ValueError, UnicodeError):
                    output.write(line)
                    continue
                if isinstance(record, dict) and record.get("type") in ("session_meta", "turn_context"):
                    payload = record.get("payload")
                    if isinstance(payload, dict) and "cwd" in payload:
                        cwd = payload["cwd"]
                        new_cwd = mappings.cwd(cwd)
                        if new_cwd != cwd:
                            payload["cwd"] = new_cwd
                            line = json.dumps(record, separators=(",", ":")).encode() + b"\n"
                            changed += 1
                output.write(line)
        if changed:
            shutil.copymode(file, temporary)
            os.replace(temporary, file)
            temporary = None
    finally:
        if temporary is not None:
            temporary.unlink()
    return changed


def main(args):
    staged, local_home, workspace, source_workspace, source = args
    staged = Path(staged).resolve()
    mappings = PathMappings(
        staged, Path(local_home), Path(workspace),
        Path(source_workspace) if source_workspace else None, Path(source),
    )
    rollouts = cwds = 0
    for database in sorted(staged.glob("state_*.sqlite")):
        if database.stem[len("state_"):].isdigit():
            updated_rollouts, updated_cwds = rebase_database(database, mappings)
            rollouts += updated_rollouts
            cwds += updated_cwds
    transcript_cwds = sum(rebase_transcript(file, mappings) for file in mappings.files.values())
    print(f"Rebased {rollouts} database transcript paths and {cwds} database working directories.")
    print(f"Rebased {transcript_cwds} working-directory records inside transcripts.")
    for path in sorted(mappings.unmatched_transcripts):
        print(f"Warning: no matching imported transcript for {path!r}. Kept its original path.",
              file=sys.stderr)
    for path in sorted(mappings.unmatched_workspaces):
        print(f"Warning: kept working directory {path!r} from the source.",
              file=sys.stderr)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, sqlite3.Error) as error:
        sys.exit(f"Error rebasing imported chat paths: {error}")
