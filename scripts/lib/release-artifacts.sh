#!/usr/bin/env bash
# Sourceable helper library for Folio release artifact directory management & checksums.
#
# Used by scripts/package-release.sh and scripts/tests/test-release-artifacts.sh.
#
# Rules:
# - One version's artifacts live in dist/v<version>/.
# - package-release.sh performs every build/sign/notarize/staple/DMG/spctl step in an isolated
#   staging directory and only writes to the version directory through
#   `folio_release_artifacts_commit`.
# - `folio_release_artifacts_commit` is a locked, transactional publish:
#     * It acquires `$out_dir/.folio-release-commit.lock` with an atomic `mkdir` before any
#       visible mutation. If the lock already exists, the commit fails immediately, touches
#       nothing, and leaves that foreign lock in place. Its own lock is released on every
#       success/failure/early-return path.
#     * Every file that will be replaced (current-arch `.dmg`/`.zip`, `SHA256SUMS.txt`) or
#       removed (other-arch `.dmg`/`.zip` under `--clean`) is first backed up into a hidden
#       same-volume backup directory inside `$out_dir` (hardlink preferred, `cp -p` fallback),
#       recording which files originally existed vs. were absent.
#     * Incoming staged files and the new checksum are hidden temp files inside `$out_dir`.
#       Publish/clean steps go through the injectable `FOLIO_MV_BIN` / `FOLIO_RM_BIN` commands
#       (defaults `/bin/mv`, `/bin/rm`). Rollback restore steps go through the injectable
#       `FOLIO_ROLLBACK_CP_BIN` / `FOLIO_ROLLBACK_MV_BIN` commands (defaults `/bin/cp`,
#       `/bin/mv`); stage-temp cleanup and lock release remain trusted `/bin/rm` / `/bin/rmdir`.
#     * If any publish or `--clean` removal step fails, the commit rolls back: replaced/removed
#       files are restored byte-identically from backup (using the rollback commands,
#       independent of the failing `FOLIO_MV_BIN`/`FOLIO_RM_BIN`), newly created files are
#       removed, a version directory created by this call is removed if it is now empty, and
#       hidden temp/backup/lock artifacts are cleaned. If rollback itself cannot fully restore,
#       the hidden backup directory is preserved and its full path is printed on stderr (the
#       commit lock and staging temps are still cleaned) so the previous artifacts can be
#       recovered manually; the commit returns nonzero. A successful commit removes
#       backups/temp/lock and returns 0.
#     * Stage preparation errors before publish remove staging temp files (and pre-publish
#       backups), release the lock, and never touch visible artifacts.
# - Building one architecture never deletes another architecture's artifacts for the same
#   version by default. `--clean` is deferred to the successful commit: other-architecture
#   `.dmg`/`.zip` files are excluded from the new checksum and removed only after the new
#   artifacts and checksum are in place; if a removal fails, everything is rolled back.
# - SHA256SUMS.txt aggregates every published `.dmg`/`.zip` for the version, sorted
#   deterministically (LC_ALL=C) by filename, in `shasum -a 256` format (`<64-hex>  <basename>`).
# - `prepare`, `remove_current`, `clean`, and `aggregate_checksums` remain available for scripts
#   and tests that manage an artifact directory directly (package-release.sh uses `commit`).
#
# This file is meant to be sourced, not executed directly.

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  echo "ERROR: scripts/lib/release-artifacts.sh is a helper library and must be sourced, not executed." >&2
  exit 1
fi

FOLIO_SHASUM_BIN="${FOLIO_SHASUM_BIN:-/usr/bin/shasum}"
FOLIO_SORT_BIN="${FOLIO_SORT_BIN:-/usr/bin/sort}"
FOLIO_AWK_BIN="${FOLIO_AWK_BIN:-/usr/bin/awk}"
# Injectable transactional publish/clean commands (defaults: system tools). Rollback restore
# commands are separately injectable so tests can force a restore failure; stage-temp cleanup
# and lock release deliberately stay on trusted absolute `/bin/rm` / `/bin/rmdir`.
FOLIO_MV_BIN="${FOLIO_MV_BIN:-/bin/mv}"
FOLIO_RM_BIN="${FOLIO_RM_BIN:-/bin/rm}"
FOLIO_CP_BIN="${FOLIO_CP_BIN:-/bin/cp}"
FOLIO_LN_BIN="${FOLIO_LN_BIN:-/bin/ln}"
FOLIO_ROLLBACK_CP_BIN="${FOLIO_ROLLBACK_CP_BIN:-/bin/cp}"
FOLIO_ROLLBACK_MV_BIN="${FOLIO_ROLLBACK_MV_BIN:-/bin/mv}"

# ---------------------------------------------------------------------------
# App bundle path safety validation (R5-04)
# ---------------------------------------------------------------------------
# Injectable plist readers used to verify that an existing bundle directory really is the
# Folio `.app` bundle before any caller may `rm -rf` it. Defaults are the real macOS tools.
FOLIO_PLISTBUDDY_BIN="${FOLIO_PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
FOLIO_PLUTIL_BIN="${FOLIO_PLUTIL_BIN:-/usr/bin/plutil}"

# Repo root derived from this library's location, used as the default workspace-root guard for
# direct callers that do not export ROOT_DIR.
FOLIO_APP_BUNDLE_LIB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Lexically normalize an absolute path: collapse duplicate slashes and strip trailing slashes
# (except for `/`). Returns 2 for a non-absolute path and 3 when a `.`/`..` component is present.
_folio_app_bundle_normalize_path() {
  local p="${1:-}"
  local out="" rest="" comp=""

  if [[ "$p" != /* ]]; then
    return 2
  fi
  while [[ "$p" == */ && "$p" != "/" ]]; do
    p="${p%/}"
  done
  rest="$p"
  while [[ "$rest" == */* ]]; do
    comp="${rest%%/*}"
    rest="${rest#*/}"
    if [[ -n "$comp" ]]; then
      case "$comp" in
        "."|"..") return 3 ;;
      esac
      out="${out}/${comp}"
    fi
  done
  if [[ -n "$rest" ]]; then
    case "$rest" in
      "."|"..") return 3 ;;
    esac
    out="${out}/${rest}"
  fi
  if [[ -z "$out" ]]; then
    out="/"
  fi
  printf '%s' "$out"
  return 0
}

# Case-insensitive path equality (macOS APFS is case-insensitive by default; comparing folded
# paths keeps root/HOME guards effective for differently-cased spellings).
_folio_app_bundle_paths_equal() {
  local a="${1:-}"
  local b="${2:-}"
  local la="" lb=""

  if [[ -z "$a" || -z "$b" ]]; then
    return 1
  fi
  if [[ "$a" == "$b" ]]; then
    return 0
  fi
  la="$(printf '%s' "$a" | /usr/bin/tr '[:upper:]' '[:lower:]')"
  lb="$(printf '%s' "$b" | /usr/bin/tr '[:upper:]' '[:lower:]')"
  [[ "$la" == "$lb" ]]
}

# Print the physical path of an existing directory (symlinks resolved), or nothing when it is
# not a directory / cannot be resolved.
_folio_app_bundle_real_path() {
  local path="${1:-}"
  if [[ -n "$path" && -d "$path" ]]; then
    (cd "$path" 2>/dev/null && pwd -P) || true
  fi
}

_folio_app_bundle_read_plistbuddy() {
  local plist="${1:-}"
  local key="${2:-}"
  local out=""
  local bin="${FOLIO_PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
  if [[ -n "$bin" && -x "$bin" ]]; then
    # PlistBuddy prints "Error Reading File: ..." on stdout for malformed plists; only accept
    # output from a successful invocation.
    if out="$("$bin" -c "Print :${key}" "$plist" 2>/dev/null)"; then
      printf '%s' "$out"
    fi
  fi
}

_folio_app_bundle_read_plutil() {
  local plist="${1:-}"
  local key="${2:-}"
  local out=""
  local bin="${FOLIO_PLUTIL_BIN:-/usr/bin/plutil}"
  if [[ -n "$bin" && -x "$bin" ]]; then
    if out="$("$bin" -extract "$key" raw "$plist" 2>/dev/null)"; then
      printf '%s' "$out"
    fi
  fi
}

# Read one string key from an Info.plist, trimming surrounding whitespace.
#
# - With both readers at their defaults, PlistBuddy is tried first and plutil is the fallback.
# - If the caller explicitly overrides one reader (non-default path), only that reader is trusted,
#   so a deliberately failing override rejects instead of silently falling back to the real tool.
# - If both are overridden, PlistBuddy is tried first and the overridden plutil is the fallback.
# Returns empty on failure.
_folio_app_bundle_plist_value() {
  local plist="${1:-}"
  local key="${2:-}"
  local value=""
  local pb_override=0
  local pl_override=0
  local pb_bin="${FOLIO_PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
  local pl_bin="${FOLIO_PLUTIL_BIN:-/usr/bin/plutil}"

  if [[ "$pb_bin" != "/usr/libexec/PlistBuddy" ]]; then
    pb_override=1
  fi
  if [[ "$pl_bin" != "/usr/bin/plutil" ]]; then
    pl_override=1
  fi

  if [[ "$pb_override" == "0" && "$pl_override" == "1" ]]; then
    value="$(_folio_app_bundle_read_plutil "$plist" "$key")"
  elif [[ "$pb_override" == "1" && "$pl_override" == "0" ]]; then
    value="$(_folio_app_bundle_read_plistbuddy "$plist" "$key")"
  else
    value="$(_folio_app_bundle_read_plistbuddy "$plist" "$key")"
    if [[ -z "$value" ]]; then
      value="$(_folio_app_bundle_read_plutil "$plist" "$key")"
    fi
  fi
  value="$(printf '%s' "$value" | /usr/bin/sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  printf '%s' "$value"
}

# Strictly validate an app-bundle output path before any compile or destructive operation.
#
# Usage: folio_validate_app_bundle_path <app_bundle_path> <bundle_id> <app_name> [workspace_root]
#
# Returns 0 only when it is safe for the caller to create/replace that `.app` bundle; prints a
# clear `ERROR: ... FOLIO_APP_BUNDLE_PATH ...` message on stderr and returns nonzero otherwise.
#
# Safety rules:
# - Non-empty absolute path; rejects `/`, `$HOME`, the workspace root (`$ROOT_DIR`, or the
#   optional 4th argument) and any path containing `.` or `..` components. Trailing slashes are
#   stripped for validation. Comparisons use normalized + physical paths, case-insensitively.
# - Basename must end in `.app` and must not be exactly `.app`.
# - Symlinks are always rejected (existing, dangling, or pointing at a valid bundle).
# - A nonexistent target is allowed only when its parent is not an existing non-directory.
# - An existing target must be a real directory (never a plain file) that is a verified Folio
#   bundle: non-symlink `Contents/Info.plist` with `CFBundleIdentifier == <bundle_id>` and
#   `CFBundleExecutable == <app_name>`. Any other existing directory — ordinary non-empty or
#   empty dirs, non-Folio `.app` dirs, mismatched/unreadable plists — is rejected.
# - This function never deletes or writes anything. Callers must only `rm -rf` after it returns 0,
#   and should re-run it immediately before that removal.
folio_validate_app_bundle_path() {
  local raw="${1:-}"
  local bundle_id="${2:-}"
  local app_name="${3:-}"
  local workspace_root="${4:-${ROOT_DIR:-${FOLIO_APP_BUNDLE_LIB_ROOT:-}}}"
  local normalized="" norm_rc=0
  local home_raw="" home_norm="" root_raw="" root_norm=""
  local real_target="" real_home="" real_root=""
  local base="" parent="" contents="" plist="" got_id="" got_exec=""

  if [[ -z "$raw" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH: value is empty" >&2
    return 1
  fi
  if [[ "$raw" != /* ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (must be an absolute path): '$raw'" >&2
    return 1
  fi
  normalized="$(_folio_app_bundle_normalize_path "$raw")" || norm_rc=$?
  if [[ "$norm_rc" -ne 0 ]]; then
    if [[ "$norm_rc" -eq 3 ]]; then
      echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (contains '.' or '..' path components): '$raw'" >&2
    else
      echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (must be an absolute path): '$raw'" >&2
    fi
    return 1
  fi
  if [[ "$normalized" == "/" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (filesystem root): '$raw'" >&2
    return 1
  fi

  home_raw="${HOME:-}"
  if [[ -n "$home_raw" ]]; then
    home_norm="$(_folio_app_bundle_normalize_path "$home_raw" 2>/dev/null || printf '%s' "$home_raw")"
    if [[ -n "$home_norm" ]]; then
      real_home="$(_folio_app_bundle_real_path "$home_norm")"
      if _folio_app_bundle_paths_equal "$normalized" "$home_norm" \
         || { [[ -n "$real_home" ]] && _folio_app_bundle_paths_equal "$normalized" "$real_home"; }; then
        echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (HOME): '$raw'" >&2
        return 1
      fi
    fi
  fi

  root_raw="${workspace_root:-}"
  if [[ -n "$root_raw" ]]; then
    root_norm="$(_folio_app_bundle_normalize_path "$root_raw" 2>/dev/null || printf '%s' "$root_raw")"
    if [[ -n "$root_norm" ]]; then
      real_root="$(_folio_app_bundle_real_path "$root_norm")"
      if _folio_app_bundle_paths_equal "$normalized" "$root_norm" \
         || { [[ -n "$real_root" ]] && _folio_app_bundle_paths_equal "$normalized" "$real_root"; }; then
        echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (workspace root): '$raw'" >&2
        return 1
      fi
    fi
  fi

  base="${normalized##*/}"
  if [[ "$base" != *.app || "$base" == ".app" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (basename must be a non-empty '<name>.app'): '$raw'" >&2
    return 1
  fi

  if [[ -L "$normalized" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (symlink, existing or dangling): '$raw'" >&2
    return 1
  fi

  if [[ ! -e "$normalized" ]]; then
    parent="${normalized%/*}"
    if [[ -z "$parent" ]]; then
      parent="/"
    fi
    if [[ -L "$parent" && ! -d "$parent" ]]; then
      echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (parent is a symlink that is not a directory): '$parent'" >&2
      return 1
    fi
    if [[ -e "$parent" && ! -d "$parent" ]]; then
      echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (parent exists but is not a directory): '$parent'" >&2
      return 1
    fi
    return 0
  fi

  if [[ ! -d "$normalized" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (exists but is not a directory): '$raw'" >&2
    return 1
  fi

  # Existing directory that resolves through symlinked parents to HOME/workspace root is unsafe.
  real_target="$(_folio_app_bundle_real_path "$normalized")"
  if [[ -n "$real_target" ]]; then
    if [[ -n "$home_raw" ]] && { _folio_app_bundle_paths_equal "$real_target" "$home_norm" \
       || { [[ -n "$real_home" ]] && _folio_app_bundle_paths_equal "$real_target" "$real_home"; }; }; then
      echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (resolves to HOME): '$raw'" >&2
      return 1
    fi
    if [[ -n "$root_raw" ]] && { _folio_app_bundle_paths_equal "$real_target" "$root_norm" \
       || { [[ -n "$real_root" ]] && _folio_app_bundle_paths_equal "$real_target" "$real_root"; }; }; then
      echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (resolves to workspace root): '$raw'" >&2
      return 1
    fi
  fi

  # Only an existing verified Folio .app bundle may be replaced.
  contents="$normalized/Contents"
  plist="$contents/Info.plist"
  if [[ -L "$contents" || ! -d "$contents" || -L "$plist" || ! -f "$plist" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (existing directory is not a verified Folio app bundle: missing or non-regular Contents/Info.plist): '$raw'" >&2
    return 1
  fi
  got_id="$(_folio_app_bundle_plist_value "$plist" CFBundleIdentifier)"
  got_exec="$(_folio_app_bundle_plist_value "$plist" CFBundleExecutable)"
  if [[ -z "$got_id" || -z "$got_exec" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (existing directory is not a verified Folio app bundle: cannot read CFBundleIdentifier/CFBundleExecutable from Contents/Info.plist): '$raw'" >&2
    return 1
  fi
  if [[ "$got_id" != "$bundle_id" || "$got_exec" != "$app_name" ]]; then
    echo "ERROR: refusing unsafe FOLIO_APP_BUNDLE_PATH (existing directory is not a verified Folio app bundle: expected CFBundleIdentifier='$bundle_id' CFBundleExecutable='$app_name', got CFBundleIdentifier='$got_id' CFBundleExecutable='$got_exec'): '$raw'" >&2
    return 1
  fi
  return 0
}

# Print the SHA-256 hex digest of one file, or return nonzero when it cannot be computed.
_folio_release_sha256() {
  local path="${1:-}"
  local hash=""

  if [[ -z "$path" || ! -f "$path" ]]; then
    return 1
  fi
  if ! hash="$("$FOLIO_SHASUM_BIN" -a 256 "$path" | "$FOLIO_AWK_BIN" '{print $1}')"; then
    return 1
  fi
  if [[ -z "$hash" ]]; then
    return 1
  fi
  printf '%s\n' "$hash"
}

# ---------------------------------------------------------------------------
# Transaction helpers for folio_release_artifacts_commit
# ---------------------------------------------------------------------------
# The cleanup/rollback helpers below read the dynamically scoped locals of
# folio_release_artifacts_commit (bash dynamic scoping): out_dir, dmg_name, zip_name,
# checksum_name, clean_mode, backup_dir, existing_others, dmg_existed, zip_existed,
# sums_existed, dmg_tmp, zip_tmp, sums_tmp, names_tmp, lock_path, lock_held, created_out_dir.

# Restore one file that existed before the commit from its backup. Uses the injectable rollback
# commands (`FOLIO_ROLLBACK_CP_BIN`, then `FOLIO_ROLLBACK_MV_BIN` fallback) so an injected
# FOLIO_MV_BIN/FOLIO_RM_BIN publish failure cannot block rollback, and so tests can inject a
# rollback failure. Returns nonzero only when restoration failed.
_folio_release_restore_backup() {
  local target="${1:-}"
  local backup="${2:-}"
  local existed="${3:-0}"

  if [[ "$existed" == "1" ]]; then
    if [[ -z "$backup" || ! -f "$backup" ]]; then
      return 1
    fi
    # A hardlink backup shares its inode with an untouched original: nothing to restore.
    if [[ -f "$target" && "$target" -ef "$backup" ]]; then
      return 0
    fi
    if "$FOLIO_ROLLBACK_CP_BIN" -p "$backup" "$target" 2>/dev/null; then
      return 0
    fi
    if "$FOLIO_ROLLBACK_MV_BIN" -f "$backup" "$target" 2>/dev/null; then
      return 0
    fi
    return 1
  fi
  # The file did not exist before this commit: remove any half-published copy.
  /bin/rm -f "$target" 2>/dev/null || return 1
  return 0
}

# Back up one existing visible file into the hidden backup directory (same volume). Prefers a
# hardlink; falls back to `cp -p`.
_folio_release_backup_file() {
  local source="${1:-}"
  local destination="${2:-}"

  if [[ -z "$source" || -z "$destination" || ! -f "$source" ]]; then
    return 1
  fi
  if "$FOLIO_LN_BIN" "$source" "$destination" 2>/dev/null; then
    return 0
  fi
  if "$FOLIO_CP_BIN" -p "$source" "$destination" 2>/dev/null; then
    return 0
  fi
  return 1
}

# Remove hidden staging files created by the transaction (trusted rm).
_folio_release_commit_remove_stage_files() {
  local file=""
  for file in "${dmg_tmp:-}" "${zip_tmp:-}" "${sums_tmp:-}" "${names_tmp:-}"; do
    if [[ -n "$file" ]]; then
      /bin/rm -f "$file" 2>/dev/null || true
    fi
  done
}

# Release the commit lock only if this call acquired it (never remove a foreign lock).
_folio_release_commit_release_lock() {
  if [[ "${lock_held:-0}" == "1" && -n "${lock_path:-}" ]]; then
    /bin/rmdir "$lock_path" 2>/dev/null || true
    lock_held=0
  fi
}

# Abort before any visible mutation: drop staging/backup temps, release our lock, and remove a
# version directory created by this call if it is empty.
_folio_release_commit_staging_cleanup() {
  _folio_release_commit_remove_stage_files
  if [[ -n "${backup_dir:-}" ]]; then
    /bin/rm -rf "$backup_dir" 2>/dev/null || true
  fi
  _folio_release_commit_release_lock
  if [[ "${created_out_dir:-0}" == "1" && -n "${out_dir:-}" ]]; then
    /bin/rmdir "$out_dir" 2>/dev/null || true
  fi
}

# Roll back a failed or partially applied publish: restore every originally-existing
# current-arch artifact, checksum, and (for --clean) other-arch artifact; remove newly created
# files that did not exist before; clean hidden temp/lock artifacts; and remove a version
# directory created by this call if it is now empty. The hidden backup directory is removed only
# when every restore succeeded; if any restore failed, it is preserved and its full path is
# printed on stderr so the previous artifacts can be recovered manually.
_folio_release_commit_rollback() {
  local restore_ok=1
  local name=""

  if [[ "${dmg_existed:-0}" == "1" ]]; then
    _folio_release_restore_backup "$out_dir/$dmg_name" "$backup_dir/$dmg_name" 1 || restore_ok=0
  else
    /bin/rm -f "$out_dir/$dmg_name" 2>/dev/null || restore_ok=0
  fi
  if [[ "${zip_existed:-0}" == "1" ]]; then
    _folio_release_restore_backup "$out_dir/$zip_name" "$backup_dir/$zip_name" 1 || restore_ok=0
  else
    /bin/rm -f "$out_dir/$zip_name" 2>/dev/null || restore_ok=0
  fi
  if [[ "${sums_existed:-0}" == "1" ]]; then
    _folio_release_restore_backup "$out_dir/$checksum_name" "$backup_dir/$checksum_name" 1 || restore_ok=0
  else
    /bin/rm -f "$out_dir/$checksum_name" 2>/dev/null || restore_ok=0
  fi

  if [[ "${clean_mode:-}" == "--clean" && -n "${existing_others:-}" ]]; then
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      _folio_release_restore_backup "$out_dir/$name" "$backup_dir/$name" 1 || restore_ok=0
    done <<< "$existing_others"
  fi

  _folio_release_commit_remove_stage_files
  if [[ "$restore_ok" == "1" ]]; then
    if [[ -n "${backup_dir:-}" ]]; then
      /bin/rm -rf "$backup_dir" 2>/dev/null || true
    fi
  else
    echo "ERROR: rollback could not fully restore the previous artifacts in '$out_dir'; backup preserved at: ${backup_dir:-<unknown>}" >&2
  fi
  _folio_release_commit_release_lock
  if [[ "${created_out_dir:-0}" == "1" && -n "${out_dir:-}" ]]; then
    /bin/rmdir "$out_dir" 2>/dev/null || true
  fi
}

# Clean up after a successful publish: remove hidden temp files, the backup dir, and our lock.
# Returns nonzero when a hidden transaction artifact could not be removed.
_folio_release_commit_finish() {
  local cleanup_ok=1

  _folio_release_commit_remove_stage_files
  if [[ -n "${backup_dir:-}" ]]; then
    /bin/rm -rf "$backup_dir" 2>/dev/null || cleanup_ok=0
  fi
  if [[ "${lock_held:-0}" == "1" && -n "${lock_path:-}" ]]; then
    /bin/rmdir "$lock_path" 2>/dev/null || cleanup_ok=0
    lock_held=0
  fi
  if [[ "$cleanup_ok" == "1" ]]; then
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Artifact directory helpers
# ---------------------------------------------------------------------------

# Print the basenames of every regular .dmg / .zip file directly inside $1, one per line,
# sorted bytewise (LC_ALL=C). Returns 0 with no output when the directory is missing/empty.
folio_release_artifact_names() {
  local out_dir="${1:-}"
  local name=""
  local nullglob_was_set=0

  if [[ -z "$out_dir" || ! -d "$out_dir" ]]; then
    return 0
  fi
  if shopt -q nullglob; then
    nullglob_was_set=1
  fi
  shopt -s nullglob
  {
    for name in "$out_dir"/*.dmg "$out_dir"/*.zip; do
      [[ -f "$name" ]] || continue
      printf '%s\n' "${name##*/}"
    done
  } | LC_ALL=C "$FOLIO_SORT_BIN"
  if [[ "$nullglob_was_set" -eq 0 ]]; then
    shopt -u nullglob
  fi
}

# Create the version artifact directory if needed. Never deletes existing artifacts.
folio_release_artifacts_prepare() {
  local out_dir="${1:-}"
  if [[ -z "$out_dir" ]]; then
    echo "ERROR: folio_release_artifacts_prepare requires a directory path" >&2
    return 1
  fi
  mkdir -p "$out_dir"
}

# Remove the entire version artifact directory (explicit full wipe helper; package-release.sh's
# `--clean` uses the transactional commit instead).
folio_release_artifacts_clean() {
  local out_dir="${1:-}"
  if [[ -z "$out_dir" || "$out_dir" == "/" || "$out_dir" == "." || "$out_dir" == ".." ]]; then
    echo "ERROR: refusing to clean unsafe artifact directory: '$out_dir'" >&2
    return 1
  fi
  if [[ -e "$out_dir" || -L "$out_dir" ]]; then
    rm -rf "$out_dir"
  fi
}

# Remove only the current architecture's artifacts so a rebuild replaces just its own files.
# Usage: folio_release_artifacts_remove_current <out_dir> <dmg_name> <zip_name>
folio_release_artifacts_remove_current() {
  local out_dir="${1:-}"
  local dmg_name="${2:-}"
  local zip_name="${3:-}"
  if [[ -z "$out_dir" ]]; then
    echo "ERROR: folio_release_artifacts_remove_current requires a directory path" >&2
    return 1
  fi
  if [[ -n "$dmg_name" ]]; then
    rm -f "$out_dir/$dmg_name"
  fi
  if [[ -n "$zip_name" ]]; then
    rm -f "$out_dir/$zip_name"
  fi
}

# Regenerate SHA256SUMS.txt for every .dmg/.zip currently in $1.
# The file is written atomically; an empty artifact directory yields an empty checksum file.
folio_release_artifacts_aggregate_checksums() {
  local out_dir="${1:-}"
  local checksum_name="${2:-SHA256SUMS.txt}"
  local tmp_file=""
  local name=""
  local hash=""

  if [[ -z "$out_dir" || ! -d "$out_dir" ]]; then
    echo "ERROR: artifact directory not found: '$out_dir'" >&2
    return 1
  fi
  # Stage inside the version directory so the final move is an atomic same-directory rename.
  tmp_file="$(mktemp "$out_dir/.folio-sha256sums.XXXXXX")" || return 1
  : > "$tmp_file"

  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if ! hash="$("$FOLIO_SHASUM_BIN" -a 256 "$out_dir/$name" | "$FOLIO_AWK_BIN" '{print $1}')"; then
      hash=""
    fi
    if [[ -z "$hash" ]]; then
      rm -f "$tmp_file"
      echo "ERROR: failed to compute SHA-256 for '$name'" >&2
      return 1
    fi
    printf '%s  %s\n' "$hash" "$name" >> "$tmp_file"
  done < <(folio_release_artifact_names "$out_dir")

  mv -f "$tmp_file" "$out_dir/$checksum_name"
}

# Transactionally publish the current architecture's staged artifacts into a version directory.
#
# Usage: folio_release_artifacts_commit <stage_dir> <out_dir> <dmg_name> <zip_name> [--clean]
#
# - <stage_dir> must contain regular <dmg_name> and <zip_name> files.
# - Lock: `mkdir "$out_dir/.folio-release-commit.lock"` is acquired before any visible mutation.
#   If it already exists (or is created by a concurrent commit before our mkdir), the commit
#   fails immediately with a clear error, leaves existing artifacts/checksum and the foreign
#   lock untouched, and returns nonzero. Our own lock is always removed.
# - Backups: every file to be replaced (current-arch DMG/ZIP, SHA256SUMS.txt) or removed
#   (other-arch `.dmg`/`.zip` under `--clean`) is recorded and backed up into a hidden
#   same-volume directory inside <out_dir> (hardlink preferred, `cp -p` fallback) before any
#   visible mutation.
# - Publish: incoming files are copied to hidden temp files inside <out_dir>; SHA256SUMS.txt is
#   rebuilt (existing other-arch artifacts + staged current-arch files, or only staged files
#   under `--clean`) sorted bytewise by filename; then DMG, ZIP, and checksum are moved into
#   place via `$FOLIO_MV_BIN`. With `--clean`, other-arch files are removed via `$FOLIO_RM_BIN`
#   only after the new artifacts and checksum are published.
# - Rollback: if any publish or `--clean` removal fails, all replaced/removed files are restored
#   byte-identically from backup (trusted `/bin/cp`/`/bin/mv`, independent of the failing
#   injected command), newly created files are removed, a directory created by this call is
#   removed if now empty, and hidden temp/backup/lock artifacts are cleaned. Nonzero is
#   returned. Staging/pre-publish errors use the same cleanup without touching visible files.
# - Success: backups, staging temps, and the lock are removed; returns 0.
folio_release_artifacts_commit() {
  local stage_dir="${1:-}"
  local out_dir="${2:-}"
  local dmg_name="${3:-}"
  local zip_name="${4:-}"
  local clean_mode="${5:-}"
  local checksum_name="SHA256SUMS.txt"
  local checksum_path=""
  local lock_path=""
  local lock_held=0
  local created_out_dir=0
  local backup_dir=""
  local dmg_tmp="" zip_tmp="" sums_tmp="" names_tmp=""
  local dmg_existed=0 zip_existed=0 sums_existed=0
  local existing_others=""
  local all_names=""
  local name="" hash="" source_path=""

  # --- 0. Validate arguments without touching the version directory. ---
  if [[ -z "$stage_dir" || ! -d "$stage_dir" ]]; then
    echo "ERROR: release stage directory not found: '$stage_dir'" >&2
    return 1
  fi
  if [[ -z "$out_dir" || "$out_dir" == "/" || "$out_dir" == "." || "$out_dir" == ".." ]]; then
    echo "ERROR: invalid artifact directory: '$out_dir'" >&2
    return 1
  fi
  if [[ -z "$dmg_name" || -z "$zip_name" ]]; then
    echo "ERROR: folio_release_artifacts_commit requires both DMG and ZIP names" >&2
    return 1
  fi
  case "$clean_mode" in
    ""|"--clean") ;;
    *)
      echo "ERROR: unsupported option for folio_release_artifacts_commit: '$clean_mode'" >&2
      return 1
      ;;
  esac
  if [[ ! -f "$stage_dir/$dmg_name" || ! -f "$stage_dir/$zip_name" ]]; then
    echo "ERROR: staged release artifacts missing in '$stage_dir' (expected $dmg_name and $zip_name)" >&2
    return 1
  fi

  checksum_path="$out_dir/$checksum_name"

  # --- 1. Create the version directory if needed, then acquire the atomic directory lock. ---
  if [[ ! -d "$out_dir" ]]; then
    if ! mkdir -p "$out_dir"; then
      echo "ERROR: failed to create artifact directory: '$out_dir'" >&2
      return 1
    fi
    created_out_dir=1
  fi
  lock_path="$out_dir/.folio-release-commit.lock"
  if [[ -e "$lock_path" || -L "$lock_path" ]]; then
    echo "ERROR: release commit lock is already held: $lock_path" >&2
    echo "       Another release commit for this version appears to be in progress; retry after it finishes." >&2
    if [[ "$created_out_dir" == "1" ]]; then
      /bin/rmdir "$out_dir" 2>/dev/null || true
    fi
    created_out_dir=0
    return 1
  fi
  if ! mkdir "$lock_path" 2>/dev/null; then
    echo "ERROR: failed to acquire release commit lock: $lock_path" >&2
    echo "       Another release commit for this version may be in progress; retry after it finishes." >&2
    if [[ "$created_out_dir" == "1" ]]; then
      /bin/rmdir "$out_dir" 2>/dev/null || true
    fi
    created_out_dir=0
    return 1
  fi
  lock_held=1

  # --- 2. Create the hidden same-volume backup directory and record pre-existing state. ---
  if ! backup_dir="$(mktemp -d "$out_dir/.folio-release-backup.XXXXXX")"; then
    echo "ERROR: failed to create release backup directory in '$out_dir'" >&2
    _folio_release_commit_staging_cleanup
    return 1
  fi

  if [[ -e "$out_dir/$dmg_name" || -L "$out_dir/$dmg_name" ]]; then
    if [[ ! -f "$out_dir/$dmg_name" ]]; then
      echo "ERROR: existing path is not a regular file: $out_dir/$dmg_name" >&2
      _folio_release_commit_staging_cleanup
      return 1
    fi
    dmg_existed=1
  fi
  if [[ -e "$out_dir/$zip_name" || -L "$out_dir/$zip_name" ]]; then
    if [[ ! -f "$out_dir/$zip_name" ]]; then
      echo "ERROR: existing path is not a regular file: $out_dir/$zip_name" >&2
      _folio_release_commit_staging_cleanup
      return 1
    fi
    zip_existed=1
  fi
  if [[ -e "$checksum_path" || -L "$checksum_path" ]]; then
    if [[ ! -f "$checksum_path" ]]; then
      echo "ERROR: existing path is not a regular file: $checksum_path" >&2
      _folio_release_commit_staging_cleanup
      return 1
    fi
    sums_existed=1
  fi

  if ! all_names="$(folio_release_artifact_names "$out_dir")"; then
    echo "ERROR: failed to enumerate existing artifacts in '$out_dir'" >&2
    _folio_release_commit_staging_cleanup
    return 1
  fi
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if [[ "$name" == "$dmg_name" || "$name" == "$zip_name" ]]; then
      continue
    fi
    existing_others="${existing_others}${name}"$'\n'
  done <<< "$all_names"

  # Back up every visible file this transaction may replace or remove, before any mutation.
  if [[ "$dmg_existed" == "1" ]]; then
    if ! _folio_release_backup_file "$out_dir/$dmg_name" "$backup_dir/$dmg_name"; then
      echo "ERROR: failed to back up existing $dmg_name before commit" >&2
      _folio_release_commit_staging_cleanup
      return 1
    fi
  fi
  if [[ "$zip_existed" == "1" ]]; then
    if ! _folio_release_backup_file "$out_dir/$zip_name" "$backup_dir/$zip_name"; then
      echo "ERROR: failed to back up existing $zip_name before commit" >&2
      _folio_release_commit_staging_cleanup
      return 1
    fi
  fi
  if [[ "$sums_existed" == "1" ]]; then
    if ! _folio_release_backup_file "$checksum_path" "$backup_dir/$checksum_name"; then
      echo "ERROR: failed to back up existing $checksum_name before commit" >&2
      _folio_release_commit_staging_cleanup
      return 1
    fi
  fi
  if [[ "$clean_mode" == "--clean" && -n "$existing_others" ]]; then
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      if ! _folio_release_backup_file "$out_dir/$name" "$backup_dir/$name"; then
        echo "ERROR: failed to back up existing other-architecture artifact '$name' before --clean commit" >&2
        _folio_release_commit_staging_cleanup
        return 1
      fi
    done <<< "$existing_others"
  fi

  # --- 3. Stage incoming artifacts + build the new checksum while old files stay untouched. ---
  if ! dmg_tmp="$(mktemp "$out_dir/.folio-stage-dmg.XXXXXX")"; then
    echo "ERROR: failed to create staging temp file in '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  if ! zip_tmp="$(mktemp "$out_dir/.folio-stage-zip.XXXXXX")"; then
    echo "ERROR: failed to create staging temp file in '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  if ! sums_tmp="$(mktemp "$out_dir/.folio-stage-sha256sums.XXXXXX")"; then
    echo "ERROR: failed to create checksum staging temp file in '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  if ! names_tmp="$(mktemp "$out_dir/.folio-stage-names.XXXXXX")"; then
    echo "ERROR: failed to create staging temp file in '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  if ! /bin/cp "$stage_dir/$dmg_name" "$dmg_tmp" || ! /bin/cp "$stage_dir/$zip_name" "$zip_tmp"; then
    echo "ERROR: failed to stage release artifacts into '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  chmod 0644 "$dmg_tmp" "$zip_tmp" "$sums_tmp" 2>/dev/null || true
  if ! : > "$sums_tmp"; then
    echo "ERROR: failed to initialize staged checksum file in '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi

  if ! : > "$names_tmp"; then
    echo "ERROR: failed to initialize staged artifact list in '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  if [[ "$clean_mode" != "--clean" && -n "$existing_others" ]]; then
    if ! printf '%s' "$existing_others" >> "$names_tmp"; then
      echo "ERROR: failed to write staged artifact list in '$out_dir'" >&2
      _folio_release_commit_rollback
      return 1
    fi
  fi
  if ! printf '%s\n%s\n' "$dmg_name" "$zip_name" >> "$names_tmp"; then
    echo "ERROR: failed to write staged artifact list in '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  if ! LC_ALL=C "$FOLIO_SORT_BIN" -o "$names_tmp" "$names_tmp"; then
    echo "ERROR: failed to sort artifact names for checksum staging" >&2
    _folio_release_commit_rollback
    return 1
  fi

  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if [[ "$name" == "$dmg_name" ]]; then
      source_path="$dmg_tmp"
    elif [[ "$name" == "$zip_name" ]]; then
      source_path="$zip_tmp"
    else
      source_path="$out_dir/$name"
    fi
    if ! hash="$(_folio_release_sha256 "$source_path")"; then
      echo "ERROR: failed to compute SHA-256 for '$name' while staging release artifacts" >&2
      _folio_release_commit_rollback
      return 1
    fi
    if ! printf '%s  %s\n' "$hash" "$name" >> "$sums_tmp"; then
      echo "ERROR: failed to write staged SHA256SUMS.txt entry for '$name'" >&2
      _folio_release_commit_rollback
      return 1
    fi
  done < "$names_tmp"

  # --- 4. Publish: backups are complete; any failure from here rolls back completely. ---
  if ! "$FOLIO_MV_BIN" -f "$dmg_tmp" "$out_dir/$dmg_name"; then
    echo "ERROR: failed to publish staged DMG: $out_dir/$dmg_name" >&2
    _folio_release_commit_rollback
    return 1
  fi
  dmg_tmp=""
  if ! "$FOLIO_MV_BIN" -f "$zip_tmp" "$out_dir/$zip_name"; then
    echo "ERROR: failed to publish staged ZIP: $out_dir/$zip_name" >&2
    _folio_release_commit_rollback
    return 1
  fi
  zip_tmp=""
  if ! "$FOLIO_MV_BIN" -f "$sums_tmp" "$checksum_path"; then
    echo "ERROR: failed to publish SHA256SUMS.txt into '$out_dir'" >&2
    _folio_release_commit_rollback
    return 1
  fi
  sums_tmp=""

  # --- 5. --clean removes other-architecture artifacts only after the new artifacts and
  #        checksum are published; a failure rolls back the published artifacts, checksum,
  #        and any already-removed other-arch files. ---
  if [[ "$clean_mode" == "--clean" && -n "$existing_others" ]]; then
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      if ! "$FOLIO_RM_BIN" -f "$out_dir/$name"; then
        echo "ERROR: failed to remove other-architecture artifact during --clean commit: $out_dir/$name" >&2
        _folio_release_commit_rollback
        return 1
      fi
    done <<< "$existing_others"
  fi

  # --- 6. Success: drop backups/temp/lock. ---
  if ! _folio_release_commit_finish; then
    echo "ERROR: release artifacts were published, but cleanup of hidden transaction files/lock failed in '$out_dir'" >&2
    return 1
  fi
  return 0
}
