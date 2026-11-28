#!/bin/bash
set -eo pipefail
shopt -s nullglob dotglob
umask 077

usage() {
    cat <<'HELP'
Usage:
  bash setup-codex.sh --destination PATH --setup [--source PATH]
  bash setup-codex.sh --destination PATH --status
  bash setup-codex.sh --destination PATH --delete-backups
  bash setup-codex.sh --destination PATH --backup-documents
  bash setup-codex.sh --destination PATH --list-documents-backups
  bash setup-codex.sh --destination PATH --restore-documents SNAPSHOT_ID
  bash setup-codex.sh -h

Choose exactly one mode.

--destination PATH  Required for all modes. Use an absolute directory below a
                    mounted volume in /Volumes. Its parent must already exist.
                    Setup and workspace backup can create the final directory.

--setup             Offload ~/.codex and ~/Library/Application Support/Codex.
                    Keep rollback copies of the local directories. Reuse
                    existing destination data when present.

--source PATH       Optional with --setup. Defaults to your current home.
                    An alternate source can be another Mac's home directory
                    or a Codex Offload directory containing codex-home or
                    codex-application-support. The source stays intact.
                    Chat imports require Python 3 with sqlite3. Import stops
                    if destination data differs.

--status            Verify the migration layout and report local backup sizes.
                    Read-only.

--delete-backups    List eligible migration backups and prompt before
                    permanently deleting them. Verify chats, settings, and
                    command execution in Codex first.

--backup-documents  Copy the local ~/Documents/Codex directory to a verified
                    snapshot under PATH/workspace-backups.

--list-documents-backups
                    List workspace snapshot IDs. Read-only.

--restore-documents SNAPSHOT_ID
                    Restore a snapshot as the local ~/Documents/Codex
                    directory. Keep any previous workspace beside it for
                    rollback. Restore replaces the entire directory.

-h, --help          Show this help.

Quit ChatGPT and any Codex CLI sessions before setup, backup, restore, or
cleanup. Run as your regular macOS user without sudo. Keep the destination
volume mounted while using Codex after setup.
HELP
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

usage_error() {
    usage >&2
    exit 2
}

mode=
destination=
source_option=
restore_id=
snapshot_pattern='^[0-9]{8}-[0-9]{6}-[[:alnum:]]{6}$'

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --destination|--source)
            [[ $# -ge 2 ]] || usage_error
            [[ -n "$2" && "$2" != -* ]] || usage_error
            if [[ "$1" == --destination ]]; then
                [[ -z "$destination" ]] || usage_error
                destination="$2"
            else
                [[ -z "$source_option" ]] || usage_error
                source_option="$2"
            fi
            shift 2
            ;;
        --restore-documents)
            [[ -z "$mode" && $# -ge 2 ]] || usage_error
            [[ "$2" =~ $snapshot_pattern ]] || usage_error
            mode="$1"
            restore_id="$2"
            shift 2
            ;;
        --setup|--status|--delete-backups|--backup-documents|--list-documents-backups)
            [[ -z "$mode" ]] || usage_error
            mode="$1"
            shift
            ;;
        *)
            usage_error
            ;;
    esac
done

[[ -n "$destination" && -n "$mode" ]] || usage_error
[[ -z "$source_option" || "$mode" == --setup ]] || usage_error
[[ "$(uname -s)" == Darwin && "$EUID" -ne 0 ]] ||
    fail "Run from macOS Terminal as your regular user."

home_path="$(cd "$HOME" && pwd -P)"
local_home="$home_path/.codex"
local_support="$home_path/Library/Application Support/Codex"
workspace="$home_path/Documents/Codex"
backup_suffix='.before-codex-offload-'
stamp="$(date +%Y%m%d-%H%M%S)-$$"
opt_in='allow_symlinked_codex_home = true'

destination="${destination%/}"
case "$destination/" in
    *//*|*/./*|*/../*|*$'\n'*)
        fail "Use a destination path without repeated slashes, . or .. components, or newlines."
        ;;
esac
[[ "$destination" == /Volumes/*/* ]] ||
    fail "Choose a directory below a mounted volume in /Volumes."

relative="${destination#/Volumes/}"
volume="/Volumes/${relative%%/*}"
parent="${destination%/*}"
external_home="$destination/codex-home"
external_support="$destination/codex-application-support"
snapshot_root="$destination/workspace-backups"
config="$external_home/config.toml"

[[ -d "$volume" && ! -L "$volume" ]] ||
    fail "Expected a mounted volume at $volume."
mount | grep -F " on $volume (" >/dev/null ||
    fail "Mount $volume before continuing."
volume_device="$(stat -f %d "$volume")"

[[ -d "$parent" && "$(cd "$parent" && pwd -P)" == "$parent" ]] ||
    fail "The destination parent must exist and resolve without symlinks: $parent"
[[ "$(stat -f %d "$parent")" == "$volume_device" ]] ||
    fail "The destination parent is on a different filesystem: $parent"

paths_overlap() {
    [[ "$1/" == "$2/"* || "$2/" == "$1/"* ]]
}

for live in "$local_home" "$local_support" "$workspace"; do
    if paths_overlap "$destination" "$live"; then
        fail "The destination overlaps a live Codex directory: $live"
    fi
done

require_closed() {
    local result=0
    pgrep -x 'ChatGPT|Codex|codex|codex-app-server' >/dev/null || result=$?
    case "$result" in
        0) fail "Quit ChatGPT and any Codex CLI sessions, then rerun." ;;
        1) ;;
        *) fail "Could not check whether Codex is running." ;;
    esac
}

check_volume() {
    [[ ! -L "$volume" && "$(stat -f %d "$volume")" == "$volume_device" ]] ||
        fail "The destination volume changed."
}

check_external_dir() {
    local dir="$1"
    [[ ! -L "$dir" ]] || fail "Unexpected symlink at $dir."
    if [[ -e "$dir" ]]; then
        [[ -d "$dir" && -r "$dir" && -x "$dir" &&
           "$(stat -f %d "$dir")" == "$volume_device" ]] ||
            fail "Expected a readable directory on the destination volume: $dir"
    fi
}

check_local_path() {
    local path="$1" allowed_target="$2" dir="${1%/*}"
    if [[ -e "$dir" || -L "$dir" ]]; then
        [[ -d "$dir" && "$(cd "$dir" && pwd -P)" == "$dir" ]] ||
            fail "Expected a real local parent directory at $dir."
    fi

    if [[ -L "$path" ]]; then
        [[ -n "$allowed_target" && "$(readlink "$path")" == "$allowed_target" &&
           -d "$allowed_target" ]] ||
            fail "Unexpected or broken symlink at $path."
    elif [[ -e "$path" ]]; then
        [[ -d "$path" && -r "$path" && -x "$path" ]] ||
            fail "Expected a readable directory at $path."
    fi
}

check_config() {
    local file="$1"
    [[ ! -L "$file" && ( ! -e "$file" || ( -f "$file" && -r "$file" ) ) ]] ||
        fail "Expected a readable regular file at $file."
}

has_files() {
    local entries=("$1"/*)
    [[ ${#entries[@]} -gt 0 ]]
}

compare_copy() {
    /usr/bin/rsync -rclni --delete "$1/" "$2/"
}

stage_copy() {
    local source="$1" staging="$2" differences
    ditto "$source" "$staging" ||
        fail "Copy failed. The source is intact. Partial copy: $staging"
    differences="$(compare_copy "$source" "$staging")" ||
        fail "Could not verify the copy at $staging. The source is intact."
    [[ -z "$differences" ]] ||
        fail "Copy differs from its source. Inspect $staging. The source is intact."
    chmod 700 "$staging"
}

publish_copy() {
    local staging="$1" target="$2"
    [[ ! -L "$target" ]] || fail "Destination became a symlink: $target"
    if [[ -e "$target" ]]; then
        rmdir "$target" || fail "Destination is no longer an empty directory: $target"
    fi
    mv "$staging" "$target"
    printf 'Copied and verified: %s\n' "$target"
}

copy_directory() {
    local source="$1" target="$2" staging
    staging="$(mktemp -d "${target%/*}/.codex-copy.XXXXXX")"
    stage_copy "$source" "$staging"
    publish_copy "$staging" "$target"
}

check_snapshot_paths() {
    check_volume
    check_external_dir "$destination"
    check_external_dir "$snapshot_root"
}

backup_documents() {
    local staging id snapshot
    require_closed
    check_local_path "$workspace" ""
    [[ -d "$workspace" ]] || fail "No local workspace exists at $workspace."

    mkdir -p "$snapshot_root"
    check_snapshot_paths
    staging="$(mktemp -d "$snapshot_root/.pending.XXXXXX")"
    stage_copy "$workspace" "$staging"

    require_closed
    check_snapshot_paths
    id="$(date +%Y%m%d-%H%M%S)-${staging##*.}"
    snapshot="$snapshot_root/$id"
    [[ "$id" =~ $snapshot_pattern && ! -e "$snapshot" && ! -L "$snapshot" ]] ||
        fail "Could not allocate a snapshot ID. Verified copy: $staging"
    mv "$staging" "$snapshot"

    printf 'Workspace snapshot verified and saved: %s\n' "$snapshot"
    printf 'Restore ID: %s\n' "$id"
    printf 'The live workspace remains at %s.\n' "$workspace"
}

list_documents_backups() {
    local snapshot id found=0
    for snapshot in "$snapshot_root"/*; do
        id="${snapshot##*/}"
        [[ "$id" =~ $snapshot_pattern ]] || continue
        [[ -d "$snapshot" && ! -L "$snapshot" &&
           "$(stat -f %d "$snapshot")" == "$volume_device" ]] || continue
        printf '%s\n' "$id"
        found=1
    done

    if [[ "$found" == 0 ]]; then
        printf 'No workspace snapshots found at %s.\n' "$snapshot_root"
    fi
}

restore_documents() {
    local snapshot="$snapshot_root/$restore_id" staging previous=
    require_closed
    check_local_path "$workspace" ""
    check_external_dir "$snapshot"
    [[ -d "$snapshot" ]] || fail "Workspace snapshot not found: $restore_id"

    mkdir -p "${workspace%/*}"
    staging="$(mktemp -d "${workspace%/*}/.codex-restore.XXXXXX")"
    stage_copy "$snapshot" "$staging"

    require_closed
    check_local_path "$workspace" ""
    if [[ -d "$workspace" ]]; then
        previous="$workspace.before-documents-restore-$stamp"
        [[ ! -e "$previous" && ! -L "$previous" ]] ||
            fail "Rollback path already exists: $previous"
        mv "$workspace" "$previous"
    fi

    if ! mv "$staging" "$workspace"; then
        if [[ -n "$previous" ]]; then
            mv "$previous" "$workspace" ||
                fail "Could not roll back automatically. The previous workspace is at $previous."
        fi
        fail "Could not install the restored workspace."
    fi

    printf 'Restored and verified snapshot %s at %s.\n' "$restore_id" "$workspace"
    if [[ -n "$previous" ]]; then
        printf 'Previous workspace kept at %s.\n' "$previous"
    fi
}

# Workspace operations work independently of the main migration.
case "$mode" in
    --backup-documents|--list-documents-backups|--restore-documents)
        check_snapshot_paths
        case "$mode" in
            --backup-documents) backup_documents ;;
            --list-documents-backups) list_documents_backups ;;
            --restore-documents) restore_documents ;;
        esac
        exit 0
        ;;
esac

[[ -z "${CODEX_HOME:-}" || "$CODEX_HOME" == "$HOME/.codex" ||
   "$CODEX_HOME" == "$local_home" ]] ||
    fail "Unset your custom CODEX_HOME before using the migration commands."

destination_id="$(printf '%s' "$destination" | /usr/bin/shasum -a 256)"
destination_id="${destination_id%% *}"
backup_tag="$stamp-$destination_id"

check_migration_paths() {
    local dir
    check_volume
    for dir in "$destination" "$external_home" "$external_support"; do
        check_external_dir "$dir"
        if [[ "$mode" == --setup && -d "$dir" ]]; then
            [[ -w "$dir" ]] || fail "Cannot write to $dir."
        fi
    done

    check_config "$config"
    check_local_path "$local_home" "$external_home"
    check_local_path "$local_support" "$external_support"
    check_local_path "$workspace" ""
}

check_import_dir() {
    local path="$1" live
    [[ -d "$path" && ! -L "$path" && -r "$path" && -x "$path" &&
       "$(cd "$path" && pwd -P)" == "$path" ]] ||
        fail "Expected a readable source directory without symlinks: $path"

    if paths_overlap "$path" "$destination"; then
        fail "Source and destination overlap: $path"
    fi
    for live in "$local_home" "$local_support" "$workspace"; do
        if paths_overlap "$path" "$live"; then
            fail "Alternate source overlaps a live Codex directory: $path"
        fi
    done
}

import_source() {
    local root source target index differences source_workspace=
    local imported_home= previous_home= helper
    local home_layout=0 offload_layout=0
    local -a sources targets pending

    [[ "$source_option" == /* && -d "$source_option" &&
       -r "$source_option" && -x "$source_option" ]] ||
        fail "Use an absolute path to a readable source directory."
    root="$(cd "$source_option" && pwd -P)"
    [[ "$root" != "$home_path" ]] || return 0

    sources=("$root/.codex" "$root/Library/Application Support/Codex")
    for source in "${sources[@]}" "$root/Documents/Codex"; do
        if [[ -e "$source" || -L "$source" ]]; then home_layout=1; fi
    done
    for source in "$root/codex-home" "$root/codex-application-support"; do
        if [[ -e "$source" || -L "$source" ]]; then offload_layout=1; fi
    done

    case "$home_layout:$offload_layout" in
        1:0)
            if [[ ! -d "$workspace" &&
                  ( -e "$root/Documents/Codex" || -L "$root/Documents/Codex" ) ]]; then
                source_workspace="$root/Documents/Codex"
                check_import_dir "$source_workspace"
            fi
            ;;
        0:1)
            sources=("$root/codex-home" "$root/codex-application-support")
            ;;
        1:1)
            fail "The source contains both supported layouts. Choose one layout."
            ;;
        0:0)
            fail "No supported Codex source folders found under $root."
            ;;
    esac

    targets=("$external_home" "$external_support")
    pending=()

    # Check all source paths and destination conflicts before copying.
    for index in "${!sources[@]}"; do
        source="${sources[$index]}"
        target="${targets[$index]}"
        [[ -e "$source" || -L "$source" ]] || continue
        check_import_dir "$source"
        if [[ "$target" == "$external_home" ]]; then
            check_config "$source/config.toml"
        fi
        has_files "$source" || continue

        if [[ -d "$target" ]] && has_files "$target"; then
            differences="$(compare_copy "$source" "$target")" ||
                fail "Could not compare $source and $target."
            [[ -z "$differences" ]] ||
                fail "Destination already has different data at $target."
        elif [[ "$target" != "$external_home" ]]; then
            pending+=("$index")
        fi
    done

    if has_files "${sources[0]}"; then
        helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/rebase-import.py"
        [[ -f "$helper" ]] || fail "Keep rebase-import.py beside setup-codex.sh."
        python3 -c 'import sqlite3' >/dev/null 2>&1 ||
            fail "Importing Codex home requires Python 3 with sqlite3."
    fi

    mkdir -p "$destination"
    if has_files "${sources[0]}"; then
        imported_home="$(mktemp -d "$destination/.codex-import.XXXXXX")"
        stage_copy "${sources[0]}" "$imported_home"
        python3 "$helper" "$imported_home" "$local_home" "$workspace" \
            "$source_workspace" "$root" ||
            fail "Could not rebase imported paths. The staged copy is at $imported_home."
    fi

    for index in "${pending[@]}"; do
        copy_directory "${sources[$index]}" "${targets[$index]}"
    done

    if [[ -n "$source_workspace" ]]; then
        mkdir -p "${workspace%/*}"
        copy_directory "$source_workspace" "$workspace"
    fi

    if [[ -n "$imported_home" ]]; then
        check_external_dir "$external_home"
        if [[ -d "$external_home" ]] && has_files "$external_home"; then
            differences="$(compare_copy "$imported_home" "$external_home")" ||
                fail "Could not compare the staged and destination Codex homes."
            if [[ -z "$differences" ]]; then
                rm -rf -- "$imported_home"
                return 0
            fi
            differences="$(compare_copy "${sources[0]}" "$external_home")" ||
                fail "Could not recheck the destination Codex home."
            [[ -z "$differences" ]] || fail "Destination Codex home changed during import."
            previous_home="$external_home.before-import-$stamp"
            [[ ! -e "$previous_home" && ! -L "$previous_home" ]] ||
                fail "Import backup already exists: $previous_home"
            mv "$external_home" "$previous_home"
            if ! mv "$imported_home" "$external_home"; then
                mv "$previous_home" "$external_home" ||
                    fail "Could not restore the previous Codex home. It is at $previous_home."
                fail "Could not install the rebased Codex home."
            fi
            printf 'Previous destination copy kept at %s\n' "$previous_home"
        else
            publish_copy "$imported_home" "$external_home"
        fi
    fi
}

install_link() {
    local source="$1" target="$2" backup= differences
    [[ ! -L "$source" ]] || return 0
    mkdir -p "${source%/*}"

    if [[ -d "$source" ]]; then
        backup="$source$backup_suffix$backup_tag"
        if has_files "$source"; then
            if [[ ! -d "$target" ]] || ! has_files "$target"; then
                copy_directory "$source" "$target"
            else
                differences="$(compare_copy "$source" "$target")" ||
                    fail "Could not compare $source and $target."
                if [[ -n "$differences" ]]; then
                    backup="$source${backup_suffix}conflict-$stamp"
                    printf 'Using destination data. Differing local data will be kept at:\n  %s\n' "$backup"
                fi
            fi
        fi
    fi

    mkdir -p "$target"
    if [[ -n "$backup" ]]; then
        [[ ! -e "$backup" && ! -L "$backup" ]] ||
            fail "Backup path already exists: $backup"
        mv "$source" "$backup"
    fi

    if ! ln -s "$target" "$source"; then
        if [[ -n "$backup" ]]; then
            mv "$backup" "$source" ||
                fail "Could not restore the original path. Its backup is at $backup."
        fi
        fail "Could not create the link at $source."
    fi
}

configure_codex_home() {
    local staging
    check_config "$config"
    if [[ -f "$config" && "$(head -n 1 "$config")" == "$opt_in" ]]; then
        return 0
    fi

    staging="$(mktemp "$external_home/.config-setup.XXXXXX")"
    if [[ -f "$config" ]]; then
        cp -p "$config" "$config.before-codex-offload-$stamp"
        awk -v setting="$opt_in" '
            BEGIN { print setting; top = 1 }
            /^[[:space:]]*\[/ { top = 0 }
            top && /^[[:space:]]*(allow_symlinked_codex_home|"allow_symlinked_codex_home"|\047allow_symlinked_codex_home\047)[[:space:]]*=/ { next }
            { print }
        ' "$config" > "$staging"
    else
        printf '%s\n' "$opt_in" > "$staging"
    fi
    mv "$staging" "$config"
}

verify_layout() {
    check_migration_paths
    [[ -L "$local_home" && -L "$local_support" ]] ||
        fail "Codex home or application support is still local. Run --setup first."
    [[ -d "$workspace" && ! -L "$workspace" ]] ||
        fail "A real local workspace is missing. Run --setup first."
    [[ "$(stat -f %d "$workspace")" != "$volume_device" ]] ||
        fail "The workspace is on the destination volume."
    [[ -f "$config" && "$(head -n 1 "$config")" == "$opt_in" ]] ||
        fail "The Codex home symlink opt-in is missing. Run --setup first."

    printf '\nFilesystem verification passed.\n'
    printf '  Codex home:          %s\n' "$external_home"
    printf '  Application support: %s\n' "$external_support"
    printf '  Local workspace:     %s\n' "$workspace"
}

report_backups() {
    local source backup suffix size parent_device total=0
    candidates=()
    candidate_ids=()

    printf '\nLocal migration backups\n'
    for source in "$local_home" "$local_support"; do
        parent_device="$(stat -f %d "${source%/*}")"
        for backup in "$source$backup_suffix"*; do
            [[ -d "$backup" && ! -L "$backup" &&
               "$(stat -f %d "$backup")" == "$parent_device" ]] || continue
            suffix="${backup#"$source$backup_suffix"}"
            size="$(du -sk "$backup")"
            size="${size%%[[:space:]]*}"

            if [[ "$suffix" =~ ^[0-9]{8}-[0-9]{6}-[0-9]+-${destination_id}$ ]]; then
                candidates+=("$backup")
                candidate_ids+=("$(stat -f '%d:%i' "$backup")")
                total=$((total + size))
                printf '  %9s KiB  %s (eligible after app verification)\n' "$size" "$backup"
            elif [[ "$suffix" == conflict-* ]]; then
                printf '  %9s KiB  %s (differing local data, kept)\n' "$size" "$backup"
            else
                printf '  %9s KiB  %s (different or unknown destination, kept)\n' "$size" "$backup"
            fi
        done
    done

    printf 'Estimated size of deletion candidates: %s KiB across %s folders.\n' \
        "$total" "${#candidates[@]}"
}

delete_migration_backups() {
    local answer index backup
    [[ ${#candidates[@]} -gt 0 ]] || return 0
    require_closed
    [[ -t 0 ]] || fail "Run cleanup interactively from Terminal."

    printf '\nAfter testing pwd in a new Codex chat and checking your chats and settings,\n'
    printf 'type DELETE to permanently remove the listed candidates: '
    read -r answer || exit 1
    if [[ "$answer" != DELETE ]]; then
        printf 'Cleanup cancelled.\n'
        return 0
    fi

    require_closed
    verify_layout
    for index in "${!candidates[@]}"; do
        backup="${candidates[$index]}"
        [[ -d "$backup" && ! -L "$backup" &&
           "$(stat -f '%d:%i' "$backup")" == "${candidate_ids[$index]}" ]] ||
            fail "Backup changed before cleanup: $backup"
    done

    for backup in "${candidates[@]}"; do
        rm -rf -- "$backup"
        printf 'Deleted: %s\n' "$backup"
    done
    report_backups
}

if [[ "$mode" == --setup ]]; then
    require_closed
    check_migration_paths
    if [[ -d "$local_home" && ! -L "$local_home" ]]; then
        check_config "$local_home/config.toml"
    fi
    if [[ -n "$source_option" ]]; then
        import_source
        check_migration_paths
    fi

    mkdir -p "$destination" "$workspace"
    install_link "$local_home" "$external_home"
    install_link "$local_support" "$external_support"
    configure_codex_home
fi

verify_layout
report_backups

if [[ "$mode" == --delete-backups ]]; then
    delete_migration_backups
else
    printf '\nOpen a new Codex chat and ask it to run pwd to test the command executor.\n'
    printf 'Check your chats and settings before running --delete-backups.\n'
fi
