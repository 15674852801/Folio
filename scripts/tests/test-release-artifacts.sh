#!/usr/bin/env bash
# Shell test suite for scripts/lib/release-artifacts.sh and the release-script seams
# that can run without building/signing/notarizing a real app:
#   - multi-architecture artifact preservation + deterministic aggregate SHA256SUMS.txt
#   - same-architecture rebuild replaces only its own files
#   - atomic commit helper: staging failure preserves old artifacts/checksum and leaves no temps
#   - explicit clean removes the whole version directory (legacy helper)
#   - package-release.sh argument parsing (`--help`, `--clean`, unknown option)
#   - explicit FOLIO_SIGN_IDENTITY fail-fast in package-release.sh / build-app.sh (mock security)
#   - end-to-end mock package-release runs: ZIP/notary/DMG/spctl failures leave existing
#     two-architecture artifacts + SHA256SUMS byte-identical; success paths (default and --clean)
#     preserve/replace/aggregate correctly; --clean is deferred until a successful commit
#   - `bash -n` syntax checks and executable bits
#
# Runs entirely in temp directories with mock tools; no network, no real signing/builds.
# Usage: ./scripts/tests/test-release-artifacts.sh

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Keep the suite hermetic: transactional mv/rm/ln/cp overrides are injected per-test below.
unset FOLIO_MV_BIN FOLIO_RM_BIN FOLIO_CP_BIN FOLIO_LN_BIN
unset FOLIO_ROLLBACK_CP_BIN FOLIO_ROLLBACK_MV_BIN FOLIO_APP_BUNDLE_PATH
unset FOLIO_PLISTBUDDY_BIN FOLIO_PLUTIL_BIN FOLIO_SWIFT_BIN FOLIO_ICONUTIL_BIN \
  FOLIO_CODESIGN_BIN FOLIO_XATTR_BIN FOLIO_BUNDLE_ID
# shellcheck source=../lib/release-artifacts.sh
source "$ROOT_DIR/scripts/lib/release-artifacts.sh"

TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "PASS: $1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "FAIL: $1" >&2
}

check_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

check_contains() {
  local needle="$1"
  local haystack="$2"
  local label="$3"
  if printf '%s\n' "$haystack" | /usr/bin/grep -Fq -- "$needle"; then
    pass "$label"
  else
    fail "$label (missing '$needle' in output)"
  fi
}

check_not_contains() {
  local needle="$1"
  local haystack="$2"
  local label="$3"
  if printf '%s\n' "$haystack" | /usr/bin/grep -Fq -- "$needle"; then
    fail "$label (unexpected '$needle' in output)"
  else
    pass "$label"
  fi
}

check_file_equals() {
  local expected="$1"
  local path="$2"
  local label="$3"
  if [[ ! -f "$path" ]]; then
    fail "$label (missing file $path)"
    return
  fi
  check_eq "$expected" "$(cat "$path")" "$label"
}

# Deterministic snapshot of every entry (including hidden temp files) in a directory:
# `<basename> <sha256>` sorted bytewise. Used to prove a failure left a version directory
# byte-for-byte unchanged and left no stray hidden temp files behind.
snapshot_dir() {
  local dir="$1"
  local name=""
  if [[ ! -d "$dir" ]]; then
    printf '<missing>\n'
    return 0
  fi
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if [[ -d "$dir/$name" && ! -L "$dir/$name" ]]; then
      printf '%s <dir>\n' "$name"
    else
      printf '%s %s\n' "$name" "$(/usr/bin/shasum -a 256 "$dir/$name" | /usr/bin/awk '{print $1}')"
    fi
  done < <(cd "$dir" && /bin/ls -A | LC_ALL=C /usr/bin/sort)
}

# ---------------------------------------------------------------------------
# Mock tools
# ---------------------------------------------------------------------------
MOCK_BIN="$TEST_TMP/mock-bin"
MOCK_DEV_DIR="$TEST_TMP/mock-dev"
mkdir -p "$MOCK_BIN" "$MOCK_DEV_DIR"

cat > "$MOCK_BIN/security" <<'MOCK'
#!/bin/bash
is_verbose=0
for arg in "$@"; do
  [[ "$arg" == "-v" ]] && is_verbose=1
done
if [[ "$is_verbose" == "1" ]]; then
  printf '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Folio Test (TEAM123456)"\n'
  printf '     1 valid identities found\n'
else
  printf 'Policy: Code Signing\n'
  printf '  Matching identities\n'
  printf '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Folio Test (TEAM123456)"\n'
fi
MOCK
chmod +x "$MOCK_BIN/security"

# ---------------------------------------------------------------------------
# 1. Multi-architecture artifact preservation + checksum aggregation
# ---------------------------------------------------------------------------
DIST_DIR="$TEST_TMP/dist"
OUT_DIR="$DIST_DIR/v9.9.9"
ARM64_DMG="Folio-v9.9.9-macos-arm64.dmg"
ARM64_ZIP="Folio-v9.9.9-macos-arm64.zip"
X86_DMG="Folio-v9.9.9-macos-x86_64.dmg"
X86_ZIP="Folio-v9.9.9-macos-x86_64.zip"

folio_release_artifacts_prepare "$OUT_DIR"
printf 'arm64-dmg-content' > "$OUT_DIR/$ARM64_DMG"
printf 'arm64-zip-content' > "$OUT_DIR/$ARM64_ZIP"
folio_release_artifacts_aggregate_checksums "$OUT_DIR"

check_eq "2" "$(wc -l < "$OUT_DIR/SHA256SUMS.txt" | /usr/bin/tr -d ' ')" "arm64 build: SHA256SUMS.txt has 2 entries"
EXPECTED_ARM64="$(cd "$OUT_DIR" && /usr/bin/shasum -a 256 "$ARM64_DMG" "$ARM64_ZIP")"
check_file_equals "$EXPECTED_ARM64" "$OUT_DIR/SHA256SUMS.txt" "arm64 build: checksum lines match shasum -a 256 output"
ARM64_DMG_HASH_1="$(/usr/bin/shasum -a 256 "$OUT_DIR/$ARM64_DMG" | /usr/bin/awk '{print $1}')"
ARM64_ZIP_HASH_1="$(/usr/bin/shasum -a 256 "$OUT_DIR/$ARM64_ZIP" | /usr/bin/awk '{print $1}')"

# Simulate the x86_64 build for the same version: only its own files are replaced.
folio_release_artifacts_remove_current "$OUT_DIR" "$X86_DMG" "$X86_ZIP"
printf 'x86_64-dmg-content' > "$OUT_DIR/$X86_DMG"
printf 'x86_64-zip-content' > "$OUT_DIR/$X86_ZIP"
folio_release_artifacts_aggregate_checksums "$OUT_DIR"

if [[ -f "$OUT_DIR/$ARM64_DMG" && -f "$OUT_DIR/$ARM64_ZIP" ]]; then
  pass "x86_64 build: arm64 artifacts preserved"
else
  fail "x86_64 build: arm64 artifacts were removed"
fi
check_contains "$ARM64_DMG" "$(cat "$OUT_DIR/SHA256SUMS.txt")" "x86_64 build: arm64 DMG still listed in SHA256SUMS.txt"
check_contains "$X86_DMG" "$(cat "$OUT_DIR/SHA256SUMS.txt")" "x86_64 build: x86_64 DMG listed in SHA256SUMS.txt"
check_eq "4" "$(wc -l < "$OUT_DIR/SHA256SUMS.txt" | /usr/bin/tr -d ' ')" "x86_64 build: SHA256SUMS.txt has 4 entries"
EXPECTED_4="$(cd "$OUT_DIR" && /usr/bin/shasum -a 256 "$ARM64_DMG" "$ARM64_ZIP" "$X86_DMG" "$X86_ZIP")"
check_file_equals "$EXPECTED_4" "$OUT_DIR/SHA256SUMS.txt" "x86_64 build: checksum file has all 4 entries in deterministic sorted order"
if (cd "$OUT_DIR" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "x86_64 build: shasum -c SHA256SUMS.txt verifies all artifacts"
else
  fail "x86_64 build: shasum -c SHA256SUMS.txt failed"
fi
check_eq "$ARM64_DMG_HASH_1" "$(/usr/bin/shasum -a 256 "$OUT_DIR/$ARM64_DMG" | /usr/bin/awk '{print $1}')" "x86_64 build: arm64 DMG bytes untouched"
check_eq "$ARM64_ZIP_HASH_1" "$(/usr/bin/shasum -a 256 "$OUT_DIR/$ARM64_ZIP" | /usr/bin/awk '{print $1}')" "x86_64 build: arm64 ZIP bytes untouched"

FIRST_SUMS="$(cat "$OUT_DIR/SHA256SUMS.txt")"
folio_release_artifacts_aggregate_checksums "$OUT_DIR"
check_file_equals "$FIRST_SUMS" "$OUT_DIR/SHA256SUMS.txt" "checksum aggregation is deterministic on repeated runs"
X86_DMG_HASH_1="$(/usr/bin/shasum -a 256 "$OUT_DIR/$X86_DMG" | /usr/bin/awk '{print $1}')"
X86_ZIP_HASH_1="$(/usr/bin/shasum -a 256 "$OUT_DIR/$X86_ZIP" | /usr/bin/awk '{print $1}')"

# Rebuild arm64 with different bytes: only arm64's files are replaced; x86_64 stays intact.
folio_release_artifacts_remove_current "$OUT_DIR" "$ARM64_DMG" "$ARM64_ZIP"
printf 'arm64-dmg-content-v2' > "$OUT_DIR/$ARM64_DMG"
printf 'arm64-zip-content-v2' > "$OUT_DIR/$ARM64_ZIP"
folio_release_artifacts_aggregate_checksums "$OUT_DIR"

if [[ -f "$OUT_DIR/$X86_DMG" && -f "$OUT_DIR/$X86_ZIP" ]]; then
  pass "same-arch rebuild: x86_64 artifacts preserved"
else
  fail "same-arch rebuild: x86_64 artifacts were removed"
fi
check_file_equals "x86_64-dmg-content" "$OUT_DIR/$X86_DMG" "same-arch rebuild: x86_64 DMG content untouched"
check_file_equals "x86_64-zip-content" "$OUT_DIR/$X86_ZIP" "same-arch rebuild: x86_64 ZIP content untouched"
check_eq "$X86_DMG_HASH_1" "$(/usr/bin/shasum -a 256 "$OUT_DIR/$X86_DMG" | /usr/bin/awk '{print $1}')" "same-arch rebuild: x86_64 DMG checksum unchanged"
check_eq "$X86_ZIP_HASH_1" "$(/usr/bin/shasum -a 256 "$OUT_DIR/$X86_ZIP" | /usr/bin/awk '{print $1}')" "same-arch rebuild: x86_64 ZIP checksum unchanged"
if [[ "$(/usr/bin/shasum -a 256 "$OUT_DIR/$ARM64_DMG" | /usr/bin/awk '{print $1}')" != "$ARM64_DMG_HASH_1" ]]; then
  pass "same-arch rebuild: arm64 DMG checksum updated"
else
  fail "same-arch rebuild: arm64 DMG checksum did not change"
fi
check_eq "4" "$(wc -l < "$OUT_DIR/SHA256SUMS.txt" | /usr/bin/tr -d ' ')" "same-arch rebuild: SHA256SUMS.txt still has 4 entries"
if (cd "$OUT_DIR" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "same-arch rebuild: shasum -c SHA256SUMS.txt verifies all artifacts"
else
  fail "same-arch rebuild: shasum -c SHA256SUMS.txt failed"
fi

# ---------------------------------------------------------------------------
# 2. Explicit clean removes the whole version directory
# ---------------------------------------------------------------------------
folio_release_artifacts_clean "$OUT_DIR"
if [[ ! -e "$OUT_DIR" ]]; then
  pass "--clean helper: version directory removed"
else
  fail "--clean helper: version directory still exists"
fi
folio_release_artifacts_prepare "$OUT_DIR"
if [[ -d "$OUT_DIR" ]]; then
  pass "prepare after clean: version directory recreated"
else
  fail "prepare after clean: version directory missing"
fi
folio_release_artifacts_aggregate_checksums "$OUT_DIR"
if [[ -f "$OUT_DIR/SHA256SUMS.txt" && ! -s "$OUT_DIR/SHA256SUMS.txt" ]]; then
  pass "aggregate on empty directory: empty SHA256SUMS.txt written"
else
  fail "aggregate on empty directory: expected empty SHA256SUMS.txt"
fi

# ---------------------------------------------------------------------------
# 2b. Atomic commit staging failure: old artifacts + SHA256SUMS stay byte-identical
# ---------------------------------------------------------------------------
COMMIT_OUT="$TEST_TMP/commit-out"
COMMIT_STAGE="$TEST_TMP/commit-stage"
mkdir -p "$COMMIT_OUT" "$COMMIT_STAGE"
printf 'old-commit-arm64-dmg' > "$COMMIT_OUT/$ARM64_DMG"
printf 'old-commit-arm64-zip' > "$COMMIT_OUT/$ARM64_ZIP"
printf 'old-commit-x86_64-dmg' > "$COMMIT_OUT/$X86_DMG"
printf 'old-commit-x86_64-zip' > "$COMMIT_OUT/$X86_ZIP"
folio_release_artifacts_aggregate_checksums "$COMMIT_OUT"
COMMIT_BASELINE="$(snapshot_dir "$COMMIT_OUT")"
printf 'new-commit-arm64-dmg' > "$COMMIT_STAGE/$ARM64_DMG"
printf 'new-commit-arm64-zip' > "$COMMIT_STAGE/$ARM64_ZIP"

# A checksum-staging failure (mid-commit) must remove hidden temp files and leave the old
# artifacts + SHA256SUMS.txt byte-identical.
cat > "$TEST_TMP/fail-shasum" <<'MOCK'
#!/bin/bash
printf 'mock shasum failure\n' >&2
exit 1
MOCK
chmod +x "$TEST_TMP/fail-shasum"
OLD_SHASUM_BIN="$FOLIO_SHASUM_BIN"
FOLIO_SHASUM_BIN="$TEST_TMP/fail-shasum"
if folio_release_artifacts_commit "$COMMIT_STAGE" "$COMMIT_OUT" "$ARM64_DMG" "$ARM64_ZIP" 2>/dev/null; then
  COMMIT_FAIL_RC=0
else
  COMMIT_FAIL_RC=$?
fi
FOLIO_SHASUM_BIN="$OLD_SHASUM_BIN"
if [[ "$COMMIT_FAIL_RC" -ne 0 ]]; then
  pass "commit staging error (checksum failure) exits nonzero"
else
  fail "commit staging error (checksum failure) unexpectedly exited 0"
fi
check_eq "$COMMIT_BASELINE" "$(snapshot_dir "$COMMIT_OUT")" "commit staging error leaves old artifacts + SHA256SUMS byte-identical and removes temp files"

# A missing staged ZIP is rejected before any visible file is touched.
rm -f "$COMMIT_STAGE/$ARM64_ZIP"
if folio_release_artifacts_commit "$COMMIT_STAGE" "$COMMIT_OUT" "$ARM64_DMG" "$ARM64_ZIP" 2>/dev/null; then
  COMMIT_MISSING_RC=0
else
  COMMIT_MISSING_RC=$?
fi
if [[ "$COMMIT_MISSING_RC" -ne 0 ]]; then
  pass "commit with missing staged ZIP exits nonzero"
else
  fail "commit with missing staged ZIP unexpectedly exited 0"
fi
check_eq "$COMMIT_BASELINE" "$(snapshot_dir "$COMMIT_OUT")" "commit with missing staged ZIP leaves old artifacts + SHA256SUMS byte-identical"

# ---------------------------------------------------------------------------
# 2c. Transactional commit (R3-16): lock, same-volume backup/rollback, injected mv/rm failures
# ---------------------------------------------------------------------------
TXN_BIN="$TEST_TMP/txn-bin"
TXN_LOG_FILE="$TEST_TMP/txn-last.log"
TXN_OUT_FILE="$TEST_TMP/txn-last.out"
mkdir -p "$TXN_BIN"

# Injectable mv wrapper: logs every call, fails only when the destination basename matches
# MOCK_MV_FAIL_MATCH; otherwise delegates to the real system mv.
cat > "$TXN_BIN/mv" <<'MOCK'
#!/bin/bash
printf 'mv %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
dest="${!#}"
base="${dest##*/}"
if [[ -n "${MOCK_MV_FAIL_MATCH:-}" ]]; then
  case "$base" in
    $MOCK_MV_FAIL_MATCH)
      printf 'Error: injected mv failure for %s\n' "$base" >&2
      exit 1
      ;;
  esac
fi
exec /bin/mv "$@"
MOCK

# Injectable rm wrapper: logs every call, fails only when the target basename matches
# MOCK_RM_FAIL_MATCH; otherwise delegates to the real system rm.
cat > "$TXN_BIN/rm" <<'MOCK'
#!/bin/bash
printf 'rm %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
target="${!#}"
base="${target##*/}"
if [[ -n "${MOCK_RM_FAIL_MATCH:-}" ]]; then
  case "$base" in
    $MOCK_RM_FAIL_MATCH)
      printf 'Error: injected rm failure for %s\n' "$base" >&2
      exit 1
      ;;
  esac
fi
exec /bin/rm "$@"
MOCK

cat > "$TXN_BIN/ln-fail" <<'MOCK'
#!/bin/bash
printf 'Error: injected hardlink failure\n' >&2
exit 1
MOCK

# Injectable rollback restore command (used as both FOLIO_ROLLBACK_CP_BIN and
# FOLIO_ROLLBACK_MV_BIN): logs the call and fails when the restore target basename matches
# MOCK_ROLLBACK_FAIL_MATCH; otherwise delegates to the real cp/mv according to the flag.
cat > "$TXN_BIN/rollback-fail" <<'MOCK'
#!/bin/bash
printf 'rollback %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
target="${!#}"
base="${target##*/}"
if [[ -n "${MOCK_ROLLBACK_FAIL_MATCH:-}" ]]; then
  case "$base" in
    $MOCK_ROLLBACK_FAIL_MATCH)
      printf 'rollback-fail %s\n' "$base" >> "${MOCK_LOG:-/dev/null}"
      printf 'Error: injected rollback restore failure for %s\n' "$base" >&2
      exit 1
      ;;
  esac
fi
case "${1:-}" in
  -p) exec /bin/cp "$@" ;;
  -f) exec /bin/mv "$@" ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$TXN_BIN/"*

# Production defaults for the transaction commands must remain the system tools.
DEFAULT_TXN_TOOLS="$( (
  unset FOLIO_MV_BIN FOLIO_RM_BIN
  source "$ROOT_DIR/scripts/lib/release-artifacts.sh"
  printf '%s %s\n' "$FOLIO_MV_BIN" "$FOLIO_RM_BIN"
) )"
check_eq "/bin/mv /bin/rm" "$DEFAULT_TXN_TOOLS" "FOLIO_MV_BIN/FOLIO_RM_BIN default to production system tools"

DEFAULT_ROLLBACK_TOOLS="$( (
  unset FOLIO_ROLLBACK_CP_BIN FOLIO_ROLLBACK_MV_BIN
  source "$ROOT_DIR/scripts/lib/release-artifacts.sh"
  printf '%s %s\n' "$FOLIO_ROLLBACK_CP_BIN" "$FOLIO_ROLLBACK_MV_BIN"
) )"
check_eq "/bin/cp /bin/mv" "$DEFAULT_ROLLBACK_TOOLS" "FOLIO_ROLLBACK_CP_BIN/FOLIO_ROLLBACK_MV_BIN default to production system tools"

# Baseline two-arch version dir with valid SHA256SUMS.txt (distinct content from other fixtures).
setup_txn_baseline() {
  local out_dir="$1"
  rm -rf "$out_dir"
  mkdir -p "$out_dir"
  printf 'txn-baseline-arm64-dmg' > "$out_dir/$ARM64_DMG"
  printf 'txn-baseline-arm64-zip' > "$out_dir/$ARM64_ZIP"
  printf 'txn-baseline-x86_64-dmg' > "$out_dir/$X86_DMG"
  printf 'txn-baseline-x86_64-zip' > "$out_dir/$X86_ZIP"
  folio_release_artifacts_aggregate_checksums "$out_dir"
}

setup_txn_stage() {
  local stage_dir="$1"
  rm -rf "$stage_dir"
  mkdir -p "$stage_dir"
  printf 'txn-new-arm64-dmg' > "$stage_dir/$ARM64_DMG"
  printf 'txn-new-arm64-zip' > "$stage_dir/$ARM64_ZIP"
}

# Runs folio_release_artifacts_commit with the injectable mv/rm wrappers.
# Sets globals: TXN_RC, TXN_OUT (combined output), TXN_LOG (wrapper invocation log).
run_txn_commit() {
  local out_dir="$1"
  local stage_dir="$2"
  shift 2
  local saved_mv="$FOLIO_MV_BIN"
  local saved_rm="$FOLIO_RM_BIN"
  : > "$TXN_LOG_FILE"
  : > "$TXN_OUT_FILE"
  export MOCK_LOG="$TXN_LOG_FILE"
  FOLIO_MV_BIN="$TXN_BIN/mv"
  FOLIO_RM_BIN="$TXN_BIN/rm"
  if folio_release_artifacts_commit "$stage_dir" "$out_dir" "$ARM64_DMG" "$ARM64_ZIP" "$@" > "$TXN_OUT_FILE" 2>&1; then
    TXN_RC=0
  else
    TXN_RC=$?
  fi
  FOLIO_MV_BIN="$saved_mv"
  FOLIO_RM_BIN="$saved_rm"
  TXN_OUT="$(cat "$TXN_OUT_FILE")"
  TXN_LOG="$(cat "$TXN_LOG_FILE")"
}

reset_txn_failures() {
  unset MOCK_MV_FAIL_MATCH MOCK_RM_FAIL_MATCH MOCK_ROLLBACK_FAIL_MATCH
}

# Assert a failed transaction left the baseline version dir byte-identical (no hidden files) and
# released its own lock.
assert_txn_restored() {
  local label="$1"
  local out_dir="$2"
  local baseline="$3"
  check_eq "$baseline" "$(snapshot_dir "$out_dir")" "$label: old arm64+x86_64 artifacts + SHA256SUMS byte-identical, no hidden temp/backup/lock leftovers"
  if [[ ! -e "$out_dir/.folio-release-commit.lock" ]]; then
    pass "$label: commit lock released"
  else
    fail "$label: commit lock was left behind"
  fi
}

# Assert a failed first-release transaction left no half-products / hidden files.
assert_txn_first_release_clean() {
  local label="$1"
  local out_dir="$2"
  if [[ ! -e "$out_dir" ]]; then
    pass "$label: version directory removed (no half-products or hidden files)"
    return
  fi
  local entries=""
  entries="$(cd "$out_dir" && /bin/ls -A | LC_ALL=C /usr/bin/sort)"
  if [[ -z "$entries" ]]; then
    pass "$label: version directory left empty with no hidden files"
  else
    fail "$label: version directory contains leftovers: $entries"
  fi
}

TXN_OUT_DIR="$TEST_TMP/txn-dist/v9.9.9"
TXN_STAGE="$TEST_TMP/txn-stage"
TXN_FIRST_DIR="$TEST_TMP/txn-first-dist/v9.9.9"

# (1) Final DMG mv fails -> nothing replaced.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
TXN_BASELINE="$(snapshot_dir "$TXN_OUT_DIR")"
reset_txn_failures
MOCK_MV_FAIL_MATCH="$ARM64_DMG"; export MOCK_MV_FAIL_MATCH
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE"
reset_txn_failures
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn DMG mv failure: exits nonzero"
else
  fail "txn DMG mv failure: unexpectedly exited 0"
fi
check_contains "failed to publish staged DMG" "$TXN_OUT" "txn DMG mv failure: error names the DMG publish step"
check_contains "injected mv failure" "$TXN_OUT" "txn DMG mv failure: injected failure point was reached"
assert_txn_restored "txn DMG mv failure" "$TXN_OUT_DIR" "$TXN_BASELINE"

# (2) Final ZIP mv fails after the DMG was already replaced -> old DMG/ZIP/SHA all restored.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
TXN_BASELINE="$(snapshot_dir "$TXN_OUT_DIR")"
reset_txn_failures
MOCK_MV_FAIL_MATCH="$ARM64_ZIP"; export MOCK_MV_FAIL_MATCH
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE"
reset_txn_failures
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn ZIP mv failure: exits nonzero"
else
  fail "txn ZIP mv failure: unexpectedly exited 0"
fi
check_contains "failed to publish staged ZIP" "$TXN_OUT" "txn ZIP mv failure: error names the ZIP publish step"
check_contains "$ARM64_DMG" "$TXN_LOG" "txn ZIP mv failure: DMG was published before the injected ZIP failure (rollback path exercised)"
assert_txn_restored "txn ZIP mv failure" "$TXN_OUT_DIR" "$TXN_BASELINE"
if ls -d "$TXN_OUT_DIR"/.folio-release-backup.* >/dev/null 2>&1; then
  fail "txn ZIP mv failure: backup dir was not deleted after a successful rollback"
else
  pass "txn ZIP mv failure: backup dir deleted after a successful rollback"
fi

# (3) Final SHA256SUMS.txt mv fails after DMG+ZIP were replaced -> all three restored.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
TXN_BASELINE="$(snapshot_dir "$TXN_OUT_DIR")"
reset_txn_failures
MOCK_MV_FAIL_MATCH="SHA256SUMS.txt"; export MOCK_MV_FAIL_MATCH
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE"
reset_txn_failures
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn SHA256SUMS mv failure: exits nonzero"
else
  fail "txn SHA256SUMS mv failure: unexpectedly exited 0"
fi
check_contains "failed to publish SHA256SUMS.txt" "$TXN_OUT" "txn SHA256SUMS mv failure: error names the checksum publish step"
check_contains "$ARM64_DMG" "$TXN_LOG" "txn SHA256SUMS mv failure: DMG was published before the injected failure"
check_contains "$ARM64_ZIP" "$TXN_LOG" "txn SHA256SUMS mv failure: ZIP was published before the injected failure"
assert_txn_restored "txn SHA256SUMS mv failure" "$TXN_OUT_DIR" "$TXN_BASELINE"

# (4) --clean: deletion of the 2nd other-arch artifact fails -> new artifacts rolled back and all
#     other-arch artifacts + old DMG/ZIP/SHA256SUMS restored.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
TXN_BASELINE="$(snapshot_dir "$TXN_OUT_DIR")"
reset_txn_failures
MOCK_RM_FAIL_MATCH="$X86_ZIP"; export MOCK_RM_FAIL_MATCH
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE" --clean
reset_txn_failures
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn --clean 2nd rm failure: exits nonzero"
else
  fail "txn --clean 2nd rm failure: unexpectedly exited 0"
fi
check_contains "failed to remove other-architecture artifact" "$TXN_OUT" "txn --clean 2nd rm failure: error names the cleanup step"
check_contains "$X86_ZIP" "$TXN_OUT" "txn --clean 2nd rm failure: error names the failing artifact"
check_contains "$ARM64_DMG" "$TXN_LOG" "txn --clean 2nd rm failure: new DMG was published before rollback"
check_contains "$ARM64_ZIP" "$TXN_LOG" "txn --clean 2nd rm failure: new ZIP was published before rollback"
check_contains "SHA256SUMS.txt" "$TXN_LOG" "txn --clean 2nd rm failure: new checksum was published before rollback"
check_contains "$X86_DMG" "$TXN_LOG" "txn --clean 2nd rm failure: 1st other-arch artifact was removed before the injected failure"
check_contains "$X86_ZIP" "$TXN_LOG" "txn --clean 2nd rm failure: 2nd other-arch deletion was attempted and failed"
assert_txn_restored "txn --clean 2nd rm failure" "$TXN_OUT_DIR" "$TXN_BASELINE"

# (5) First release (no existing version dir): failure at 2nd and 3rd publish steps leaves no
#     half-products and no broken version directory.
rm -rf "$(dirname "$TXN_FIRST_DIR")"
setup_txn_stage "$TXN_STAGE"
reset_txn_failures
MOCK_MV_FAIL_MATCH="$ARM64_ZIP"; export MOCK_MV_FAIL_MATCH
run_txn_commit "$TXN_FIRST_DIR" "$TXN_STAGE"
reset_txn_failures
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn first release ZIP mv failure: exits nonzero"
else
  fail "txn first release ZIP mv failure: unexpectedly exited 0"
fi
check_contains "failed to publish staged ZIP" "$TXN_OUT" "txn first release ZIP mv failure: error names the ZIP publish step"
assert_txn_first_release_clean "txn first release ZIP mv failure" "$TXN_FIRST_DIR"

rm -rf "$(dirname "$TXN_FIRST_DIR")"
reset_txn_failures
MOCK_MV_FAIL_MATCH="SHA256SUMS.txt"; export MOCK_MV_FAIL_MATCH
run_txn_commit "$TXN_FIRST_DIR" "$TXN_STAGE"
reset_txn_failures
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn first release SHA256SUMS mv failure: exits nonzero"
else
  fail "txn first release SHA256SUMS mv failure: unexpectedly exited 0"
fi
check_contains "failed to publish SHA256SUMS.txt" "$TXN_OUT" "txn first release SHA256SUMS mv failure: error names the checksum publish step"
check_contains "$ARM64_DMG" "$TXN_LOG" "txn first release SHA256SUMS mv failure: DMG was published before the injected failure"
check_contains "$ARM64_ZIP" "$TXN_LOG" "txn first release SHA256SUMS mv failure: ZIP was published before the injected failure"
assert_txn_first_release_clean "txn first release SHA256SUMS mv failure" "$TXN_FIRST_DIR"

# First release success: version dir created on commit with current-arch artifacts + checksum.
rm -rf "$(dirname "$TXN_FIRST_DIR")"
reset_txn_failures
run_txn_commit "$TXN_FIRST_DIR" "$TXN_STAGE"
if [[ "$TXN_RC" -eq 0 ]]; then
  pass "txn first release success: exits 0"
else
  fail "txn first release success: expected exit 0, got $TXN_RC ($TXN_OUT)"
fi
check_eq "3" "$(cd "$TXN_FIRST_DIR" && /bin/ls -A | wc -l | /usr/bin/tr -d ' ')" "txn first release success: version dir has exactly arm64 DMG/ZIP + SHA256SUMS.txt"
if (cd "$TXN_FIRST_DIR" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "txn first release success: shasum -c SHA256SUMS.txt verifies artifacts"
else
  fail "txn first release success: shasum -c SHA256SUMS.txt failed"
fi

# (6) Lock contention: a foreign lock blocks the commit without touching artifacts or the lock;
#     after the lock is released the same commit succeeds.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
TXN_BASELINE="$(snapshot_dir "$TXN_OUT_DIR")"
reset_txn_failures
TXN_LOCK="$TXN_OUT_DIR/.folio-release-commit.lock"
mkdir "$TXN_LOCK"
printf 'foreign-holder' > "$TXN_LOCK/owner"
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE"
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn lock contention: exits nonzero"
else
  fail "txn lock contention: unexpectedly exited 0"
fi
check_contains "release commit lock is already held" "$TXN_OUT" "txn lock contention: error clearly reports the held lock"
check_contains "in progress" "$TXN_OUT" "txn lock contention: error explains another commit is in progress"
if [[ -d "$TXN_LOCK" && -f "$TXN_LOCK/owner" && "$(cat "$TXN_LOCK/owner")" == "foreign-holder" ]]; then
  pass "txn lock contention: foreign lock left untouched"
else
  fail "txn lock contention: foreign lock was removed or modified"
fi
if [[ -z "$TXN_LOG" ]]; then
  pass "txn lock contention: no mv/rm publish or clean command was invoked"
else
  fail "txn lock contention: unexpected publish commands: $TXN_LOG"
fi
rm -rf "$TXN_LOCK"
check_eq "$TXN_BASELINE" "$(snapshot_dir "$TXN_OUT_DIR")" "txn lock contention: existing artifacts + SHA256SUMS unchanged after releasing the foreign lock"
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE"
if [[ "$TXN_RC" -eq 0 ]]; then
  pass "txn lock released: subsequent commit succeeds"
else
  fail "txn lock released: subsequent commit failed (rc=$TXN_RC: $TXN_OUT)"
fi
check_file_equals "txn-new-arm64-dmg" "$TXN_OUT_DIR/$ARM64_DMG" "txn lock released: arm64 DMG replaced by staged artifact"
check_file_equals "txn-new-arm64-zip" "$TXN_OUT_DIR/$ARM64_ZIP" "txn lock released: arm64 ZIP replaced by staged artifact"
check_file_equals "txn-baseline-x86_64-dmg" "$TXN_OUT_DIR/$X86_DMG" "txn lock released: x86_64 DMG preserved"
check_file_equals "txn-baseline-x86_64-zip" "$TXN_OUT_DIR/$X86_ZIP" "txn lock released: x86_64 ZIP preserved"
if [[ ! -e "$TXN_LOCK" ]]; then
  pass "txn lock released: successful commit released its lock"
else
  fail "txn lock released: successful commit left its lock behind"
fi
check_eq "5" "$(cd "$TXN_OUT_DIR" && /bin/ls -A | wc -l | /usr/bin/tr -d ' ')" "txn lock released: no hidden temp/backup/lock leftovers"
if (cd "$TXN_OUT_DIR" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "txn lock released: shasum -c SHA256SUMS.txt verifies artifacts"
else
  fail "txn lock released: shasum -c SHA256SUMS.txt failed"
fi

# (7) Backup fallback: when hardlinking fails, `cp -p` backups still enable a full rollback.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
TXN_BASELINE="$(snapshot_dir "$TXN_OUT_DIR")"
reset_txn_failures
TXN_SAVED_LN_BIN="$FOLIO_LN_BIN"
FOLIO_LN_BIN="$TXN_BIN/ln-fail"
MOCK_MV_FAIL_MATCH="$ARM64_ZIP"; export MOCK_MV_FAIL_MATCH
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE"
reset_txn_failures
FOLIO_LN_BIN="$TXN_SAVED_LN_BIN"
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn cp -p backup fallback: ZIP mv failure still exits nonzero"
else
  fail "txn cp -p backup fallback: unexpectedly exited 0"
fi
assert_txn_restored "txn cp -p backup fallback" "$TXN_OUT_DIR" "$TXN_BASELINE"

# Backup fallback success: with hardlinking unavailable the commit still publishes via cp -p
# backups and removes all hidden transaction artifacts.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
reset_txn_failures
TXN_SAVED_LN_BIN="$FOLIO_LN_BIN"
FOLIO_LN_BIN="$TXN_BIN/ln-fail"
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE"
FOLIO_LN_BIN="$TXN_SAVED_LN_BIN"
if [[ "$TXN_RC" -eq 0 ]]; then
  pass "txn cp -p backup fallback success: exits 0"
else
  fail "txn cp -p backup fallback success: expected exit 0, got $TXN_RC ($TXN_OUT)"
fi
check_file_equals "txn-new-arm64-dmg" "$TXN_OUT_DIR/$ARM64_DMG" "txn cp -p backup fallback success: arm64 DMG replaced"
check_file_equals "txn-new-arm64-zip" "$TXN_OUT_DIR/$ARM64_ZIP" "txn cp -p backup fallback success: arm64 ZIP replaced"
check_file_equals "txn-baseline-x86_64-dmg" "$TXN_OUT_DIR/$X86_DMG" "txn cp -p backup fallback success: x86_64 DMG preserved"
check_file_equals "txn-baseline-x86_64-zip" "$TXN_OUT_DIR/$X86_ZIP" "txn cp -p backup fallback success: x86_64 ZIP preserved"
check_eq "5" "$(cd "$TXN_OUT_DIR" && /bin/ls -A | wc -l | /usr/bin/tr -d ' ')" "txn cp -p backup fallback success: no hidden temp/backup/lock leftovers"
if (cd "$TXN_OUT_DIR" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "txn cp -p backup fallback success: shasum -c SHA256SUMS.txt verifies artifacts"
else
  fail "txn cp -p backup fallback success: shasum -c SHA256SUMS.txt failed"
fi

# (8) Rollback itself fails: final SHA256SUMS publish fails under --clean AND the rollback restore
#     of the arm64 DMG fails. The commit must exit nonzero, keep the hidden backup directory with
#     every original artifact (including the other-arch files) byte-identical, print the full
#     preserved backup path, release its lock, and clean all staging temps.
setup_txn_baseline "$TXN_OUT_DIR"
setup_txn_stage "$TXN_STAGE"
TXN_RF_BASELINE="$(snapshot_dir "$TXN_OUT_DIR")"
TXN_RF_SHA="$(cat "$TXN_OUT_DIR/SHA256SUMS.txt")"
reset_txn_failures
TXN_SAVED_ROLLBACK_CP="$FOLIO_ROLLBACK_CP_BIN"
TXN_SAVED_ROLLBACK_MV="$FOLIO_ROLLBACK_MV_BIN"
FOLIO_ROLLBACK_CP_BIN="$TXN_BIN/rollback-fail"
FOLIO_ROLLBACK_MV_BIN="$TXN_BIN/rollback-fail"
MOCK_ROLLBACK_FAIL_MATCH="$ARM64_DMG"; export MOCK_ROLLBACK_FAIL_MATCH
MOCK_MV_FAIL_MATCH="SHA256SUMS.txt"; export MOCK_MV_FAIL_MATCH
run_txn_commit "$TXN_OUT_DIR" "$TXN_STAGE" --clean
reset_txn_failures
FOLIO_ROLLBACK_CP_BIN="$TXN_SAVED_ROLLBACK_CP"
FOLIO_ROLLBACK_MV_BIN="$TXN_SAVED_ROLLBACK_MV"
if [[ "$TXN_RC" -ne 0 ]]; then
  pass "txn rollback failure: commit exits nonzero"
else
  fail "txn rollback failure: commit unexpectedly exited 0"
fi
check_contains "failed to publish SHA256SUMS.txt" "$TXN_OUT" "txn rollback failure: publish failure was the trigger"
check_contains "rollback could not fully restore" "$TXN_OUT" "txn rollback failure: output reports a failed rollback"
check_contains "backup preserved at:" "$TXN_OUT" "txn rollback failure: output reports the preserved backup"
check_contains "rollback-fail $ARM64_DMG" "$TXN_LOG" "txn rollback failure: injected rollback failure was reached"
TXN_BACKUP_REL="$(cd "$TXN_OUT_DIR" && shopt -s nullglob && for d in .folio-release-backup.*; do printf '%s\n' "$d"; done)"
TXN_BACKUP_COUNT="$(printf '%s\n' "$TXN_BACKUP_REL" | /usr/bin/grep -c . || true)"
check_eq "1" "$TXN_BACKUP_COUNT" "txn rollback failure: exactly one preserved backup directory exists"
TXN_BACKUP_ABS="$TXN_OUT_DIR/$TXN_BACKUP_REL"
check_contains "backup preserved at: $TXN_BACKUP_ABS" "$TXN_OUT" "txn rollback failure: stderr includes the full preserved backup path"
if [[ -d "$TXN_BACKUP_ABS" ]]; then
  pass "txn rollback failure: backup directory exists at the reported path"
else
  fail "txn rollback failure: backup directory missing at $TXN_BACKUP_ABS"
fi
check_file_equals "txn-baseline-arm64-dmg" "$TXN_BACKUP_ABS/$ARM64_DMG" "txn rollback failure: backup holds original arm64 DMG bytes"
check_file_equals "txn-baseline-arm64-zip" "$TXN_BACKUP_ABS/$ARM64_ZIP" "txn rollback failure: backup holds original arm64 ZIP bytes"
check_file_equals "txn-baseline-x86_64-dmg" "$TXN_BACKUP_ABS/$X86_DMG" "txn rollback failure: backup holds original x86_64 DMG bytes (--clean backup)"
check_file_equals "txn-baseline-x86_64-zip" "$TXN_BACKUP_ABS/$X86_ZIP" "txn rollback failure: backup holds original x86_64 ZIP bytes (--clean backup)"
check_file_equals "$TXN_RF_SHA" "$TXN_BACKUP_ABS/SHA256SUMS.txt" "txn rollback failure: backup holds original SHA256SUMS.txt bytes"
if [[ ! -e "$TXN_OUT_DIR/.folio-release-commit.lock" ]]; then
  pass "txn rollback failure: commit lock released despite rollback failure"
else
  fail "txn rollback failure: commit lock was left behind"
fi
TXN_ACTUAL_HIDDEN="$(cd "$TXN_OUT_DIR" && /bin/ls -A | /usr/bin/grep '^\.' || true)"
check_eq "$TXN_BACKUP_REL" "$TXN_ACTUAL_HIDDEN" "txn rollback failure: only the preserved backup dir remains hidden (no stage temps/lock)"
TXN_EXPECTED_VISIBLE="$(printf '%s\n' "$ARM64_DMG" "$ARM64_ZIP" "$X86_DMG" "$X86_ZIP" "SHA256SUMS.txt" | LC_ALL=C /usr/bin/sort)"
TXN_ACTUAL_VISIBLE="$(cd "$TXN_OUT_DIR" && /bin/ls -A | /usr/bin/grep -v '^\.' | LC_ALL=C /usr/bin/sort)"
check_eq "$TXN_EXPECTED_VISIBLE" "$TXN_ACTUAL_VISIBLE" "txn rollback failure: visible entries are exactly the baseline artifact set (no partial/exotic files)"
check_file_equals "txn-new-arm64-dmg" "$TXN_OUT_DIR/$ARM64_DMG" "txn rollback failure: arm64 DMG could not be restored and remains the new bytes (recoverable from backup)"
check_file_equals "txn-baseline-arm64-zip" "$TXN_OUT_DIR/$ARM64_ZIP" "txn rollback failure: arm64 ZIP was restored successfully"
check_file_equals "$TXN_RF_SHA" "$TXN_OUT_DIR/SHA256SUMS.txt" "txn rollback failure: old SHA256SUMS.txt still in place"
check_file_equals "txn-baseline-x86_64-dmg" "$TXN_OUT_DIR/$X86_DMG" "txn rollback failure: x86_64 DMG untouched"
check_file_equals "txn-baseline-x86_64-zip" "$TXN_OUT_DIR/$X86_ZIP" "txn rollback failure: x86_64 ZIP untouched"
check_contains "rollback -p" "$TXN_LOG" "txn rollback failure: rollback restore command was invoked"
check_contains "$ARM64_DMG" "$TXN_LOG" "txn rollback failure: rollback targeted the arm64 DMG"
# Clean up the deliberately preserved backup so later fixtures start from a clean tree.
rm -rf "$TXN_BACKUP_ABS"

unset MOCK_LOG

# ---------------------------------------------------------------------------
# 3. Real package-release.sh / build-app.sh seams (temp repo copy, mock security)
# ---------------------------------------------------------------------------
FAKE_REPO="$TEST_TMP/fake-repo"
mkdir -p "$FAKE_REPO/scripts/lib" "$FAKE_REPO/dist/v9.9.9"
cp "$ROOT_DIR/scripts/package-release.sh" "$FAKE_REPO/scripts/package-release.sh"
cp "$ROOT_DIR/scripts/build-app.sh" "$FAKE_REPO/scripts/build-app.sh"
cp "$ROOT_DIR/scripts/check-signing.sh" "$FAKE_REPO/scripts/check-signing.sh"
cp "$ROOT_DIR/scripts/Folio.entitlements" "$FAKE_REPO/scripts/Folio.entitlements"
cp "$ROOT_DIR/scripts/lib/"*.sh "$FAKE_REPO/scripts/lib/"
printf 'sentinel-arm64-dmg' > "$FAKE_REPO/dist/v9.9.9/$ARM64_DMG"
printf 'sentinel-arm64-zip' > "$FAKE_REPO/dist/v9.9.9/$ARM64_ZIP"

# --help exits 0, documents --clean, and leaves the version directory untouched.
set +e
HELP_OUT="$(bash "$ROOT_DIR/scripts/package-release.sh" --help 2>&1)"
HELP_RC=$?
set -e
check_eq "0" "$HELP_RC" "package-release.sh --help exits 0"
check_contains "--clean" "$HELP_OUT" "package-release.sh --help documents --clean"
if [[ ! -e "$ROOT_DIR/dist/v9.9.99" ]]; then
  pass "package-release.sh --help does not create version artifacts"
else
  fail "package-release.sh --help unexpectedly created dist/v9.9.99"
fi

# `--clean` accepted by argument parsing; with a missing explicit identity the script must
# fail fast (nonzero) before building or cleaning the existing version directory.
set +e
CLEAN_FAIL_OUT="$(
  FOLIO_SIGN_IDENTITY="Developer ID Application: Missing (TEAM123456)" \
  FOLIO_SECURITY_BIN="$MOCK_BIN/security" \
  FOLIO_XCODE_DEVELOPER_DIR="$MOCK_DEV_DIR" \
  FOLIO_ARCH=arm64 \
  bash "$FAKE_REPO/scripts/package-release.sh" --clean 9.9.9 2>&1
)"
CLEAN_FAIL_RC=$?
set -e
if [[ "$CLEAN_FAIL_RC" -ne 0 ]]; then
  pass "package-release.sh --clean with missing explicit identity exits nonzero"
else
  fail "package-release.sh --clean with missing explicit identity unexpectedly exited 0"
fi
check_contains "not found in Keychain" "$CLEAN_FAIL_OUT" "package-release.sh missing identity error names the Keychain check"
check_contains "Developer ID Application: Missing (TEAM123456)" "$CLEAN_FAIL_OUT" "package-release.sh missing identity error includes the requested identity"
check_not_contains "==> Packaging Folio" "$CLEAN_FAIL_OUT" "package-release.sh fails fast before build/packaging output"
check_file_equals "sentinel-arm64-dmg" "$FAKE_REPO/dist/v9.9.9/$ARM64_DMG" "package-release.sh --clean failure leaves existing artifacts untouched"
check_file_equals "sentinel-arm64-zip" "$FAKE_REPO/dist/v9.9.9/$ARM64_ZIP" "package-release.sh --clean failure leaves existing ZIP untouched"
if [[ ! -e "$FAKE_REPO/build" ]]; then
  pass "package-release.sh fail-fast creates no build directory"
else
  fail "package-release.sh fail-fast unexpectedly created build/"
fi

# --clean --help also exits 0 without touching artifacts.
set +e
bash "$FAKE_REPO/scripts/package-release.sh" --clean --help >/dev/null 2>&1
CLEAN_HELP_RC=$?
set -e
check_eq "0" "$CLEAN_HELP_RC" "package-release.sh --clean --help exits 0"
check_file_equals "sentinel-arm64-dmg" "$FAKE_REPO/dist/v9.9.9/$ARM64_DMG" "package-release.sh --clean --help leaves artifacts untouched"

# Unknown option still fails with a clear error.
set +e
UNKNOWN_OUT="$(bash "$FAKE_REPO/scripts/package-release.sh" --definitely-not-an-option 2>&1)"
UNKNOWN_RC=$?
set -e
if [[ "$UNKNOWN_RC" -ne 0 ]]; then
  pass "package-release.sh rejects unknown options"
else
  fail "package-release.sh accepted an unknown option"
fi
check_contains "Unknown option" "$UNKNOWN_OUT" "package-release.sh unknown option error is clear"

# build-app.sh explicit missing identity fails fast before compiling.
set +e
BUILD_FAIL_OUT="$(
  FOLIO_SIGN_IDENTITY="Developer ID Application: Missing (TEAM123456)" \
  FOLIO_SECURITY_BIN="$MOCK_BIN/security" \
  FOLIO_XCODE_DEVELOPER_DIR="$MOCK_DEV_DIR" \
  FOLIO_ARCH=arm64 \
  bash "$FAKE_REPO/scripts/build-app.sh" release 2>&1
)"
BUILD_FAIL_RC=$?
set -e
if [[ "$BUILD_FAIL_RC" -ne 0 ]]; then
  pass "build-app.sh with missing explicit identity exits nonzero"
else
  fail "build-app.sh with missing explicit identity unexpectedly exited 0"
fi
check_contains "not found in Keychain" "$BUILD_FAIL_OUT" "build-app.sh missing identity error names the Keychain check"
check_contains "Developer ID Application: Missing (TEAM123456)" "$BUILD_FAIL_OUT" "build-app.sh missing identity error includes the requested identity"
check_not_contains "==> Building FolioApp" "$BUILD_FAIL_OUT" "build-app.sh fails fast before compiling"
if [[ ! -e "$FAKE_REPO/build" ]]; then
  pass "build-app.sh fail-fast creates no build directory"
else
  fail "build-app.sh fail-fast unexpectedly created build/"
fi

# ---------------------------------------------------------------------------
# 3b. End-to-end package-release.sh with a mock toolchain: staging + atomic commit
# ---------------------------------------------------------------------------
E2E_BIN="$TEST_TMP/e2e-bin"
E2E_DEV_DIR="$TEST_TMP/e2e-dev"
mkdir -p "$E2E_BIN" "$E2E_DEV_DIR"

cat > "$E2E_BIN/notarytool" <<'MOCK'
#!/bin/bash
printf 'notarytool %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
case "${1:-}" in
  --version)
    printf '1.2.3-mock (build 1)\n'
    exit 0
    ;;
  history)
    if [[ "${MOCK_FAIL_NOTARY_HISTORY:-0}" == "1" ]]; then
      printf 'Error: mock notary history failed\n' >&2
      exit 1
    fi
    exit 0
    ;;
  submit)
    if [[ "${MOCK_FAIL_NOTARY_SUBMIT:-0}" == "1" ]]; then
      printf 'Error: mock notarization submission failed\n' >&2
      exit 1
    fi
    printf '{"id":"mock-submission-1","status":"Accepted"}\n'
    exit 0
    ;;
  log)
    printf '{}\n'
    exit 0
    ;;
esac
exit 0
MOCK

cat > "$E2E_BIN/stapler" <<'MOCK'
#!/bin/bash
printf 'stapler %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
if [[ "${MOCK_FAIL_STAPLER:-0}" == "1" ]]; then
  printf 'Error: mock stapler failed\n' >&2
  exit 1
fi
printf 'The staple and validate action worked! (mock)\n'
exit 0
MOCK

cat > "$E2E_BIN/plutil" <<'MOCK'
#!/bin/bash
printf 'plutil %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
case "${1:-}" in
  -lint)
    exit 0
    ;;
  -extract)
    case "${2:-}" in
      id) printf 'mock-submission-1\n' ;;
      status) printf 'Accepted\n' ;;
      CFBundleIdentifier|CFBundleExecutable)
        # Used by R5-04 app-bundle validation; delegate real plist keys to PlistBuddy so the
        # package-release e2e harness can verify an existing valid Folio bundle.
        /usr/libexec/PlistBuddy -c "Print :${2}" "${4:-}" 2>/dev/null || exit 1
        ;;
      *) printf 'mock-value\n' ;;
    esac
    exit 0
    ;;
esac
exit 0
MOCK

cat > "$E2E_BIN/lipo" <<'MOCK'
#!/bin/bash
printf 'lipo %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
printf 'arm64\n'
exit 0
MOCK

cat > "$E2E_BIN/ditto" <<'MOCK'
#!/bin/bash
printf 'ditto %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
args=("$@")
argc=${#args[@]}
dest="${args[$((argc - 1))]}"
src=""
if [[ "$argc" -ge 2 ]]; then
  src="${args[$((argc - 2))]}"
fi
case "$dest" in
  *.zip)
    if [[ "${MOCK_FAIL_DITTO_ZIP:-0}" == "1" ]]; then
      printf 'Error: mock ditto zip creation failed\n' >&2
      exit 1
    fi
    if [[ "${MOCK_ARCH_TAGGED_PACKAGING:-0}" == "1" ]]; then
      tag=""
      if [[ -n "$src" && -f "$src/Contents/Resources/FolioArch.txt" ]]; then
        tag="$(cat "$src/Contents/Resources/FolioArch.txt" 2>/dev/null || true)"
      fi
      # For the concurrent dual-arch test: x86_64 waits until the arm64 commit has fully
      # finished (artifact + checksum present, commit lock released) before packaging, so both
      # concurrent package runs succeed while their builds were genuinely interleaved.
      if [[ -n "${MOCK_WAIT_FOR_ARM_COMMIT_DIR:-}" && "$tag" == "x86_64" ]]; then
        waited=0
        while [[ "$waited" -lt 300 ]]; do
          if [[ -f "${MOCK_WAIT_FOR_ARM_COMMIT_DIR}/${MOCK_WAIT_FOR_ARM_ARTIFACT:-}" \
             && -f "${MOCK_WAIT_FOR_ARM_COMMIT_DIR}/SHA256SUMS.txt" \
             && ! -e "${MOCK_WAIT_FOR_ARM_COMMIT_DIR}/.folio-release-commit.lock" ]]; then
            break
          fi
          sleep 0.1
          waited=$((waited + 1))
        done
        if [[ "$waited" -ge 300 ]]; then
          printf 'Error: timed out waiting for the arm64 release commit to finish\n' >&2
          exit 1
        fi
        printf 'waited-for-arm-commit\n' >> "${MOCK_LOG:-/dev/null}"
      fi
      exec_line="$(cat "$src/Contents/MacOS/Folio" 2>/dev/null || printf 'missing')"
      printf 'mock-zip:%s\narch-tag:%s\nexec:%s\n' "${dest##*/}" "$tag" "$exec_line" > "$dest"
    else
      printf 'mock-zip:%s\n' "${dest##*/}" > "$dest"
    fi
    ;;
  *)
    mkdir -p "$dest"
    if [[ -n "$src" && -d "$src" ]]; then
      /bin/cp -R "$src/." "$dest/" 2>/dev/null || true
    fi
    ;;
esac
exit 0
MOCK

cat > "$E2E_BIN/hdiutil" <<'MOCK'
#!/bin/bash
printf 'hdiutil %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
if [[ "${MOCK_FAIL_HDIUTIL:-0}" == "1" ]]; then
  printf 'Error: mock hdiutil failed\n' >&2
  exit 1
fi
srcfolder=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-srcfolder" ]]; then
    srcfolder="$arg"
  fi
  prev="$arg"
done
dest="${!#}"
if [[ "${MOCK_ARCH_TAGGED_PACKAGING:-0}" == "1" && -n "$srcfolder" ]]; then
  app="$srcfolder/Folio.app"
  tag="$(cat "$app/Contents/Resources/FolioArch.txt" 2>/dev/null || true)"
  exec_line="$(cat "$app/Contents/MacOS/Folio" 2>/dev/null || printf 'missing')"
  printf 'mock-dmg:%s\narch-tag:%s\nexec:%s\n' "${dest##*/}" "$tag" "$exec_line" > "$dest"
else
  printf 'mock-dmg:%s\n' "${dest##*/}" > "$dest"
fi
exit 0
MOCK

cat > "$E2E_BIN/codesign" <<'MOCK'
#!/bin/bash
printf 'codesign %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
if [[ "${MOCK_FAIL_CODESIGN:-0}" == "1" ]]; then
  printf 'Error: mock codesign failed\n' >&2
  exit 1
fi
exit 0
MOCK

cat > "$E2E_BIN/spctl" <<'MOCK'
#!/bin/bash
printf 'spctl %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
if [[ "${MOCK_FAIL_SPCTL:-0}" == "1" ]]; then
  printf 'Error: mock Gatekeeper assessment failed\n' >&2
  exit 1
fi
exit 0
MOCK

cat > "$E2E_BIN/build-app" <<'MOCK'
#!/bin/bash
arch="${FOLIO_ARCH:-unknown}"
app="${FOLIO_APP_BUNDLE_PATH:-$MOCK_REPO_ROOT/build/Folio.app}"
printf 'build-app %s arch=%s bundle=%s\n' "$*" "$arch" "$app" >> "${MOCK_LOG:-/dev/null}"
if [[ "${MOCK_FAIL_BUILD_APP:-0}" == "1" ]]; then
  printf 'Error: mock build-app failed\n' >&2
  exit 1
fi
if [[ -n "${MOCK_BUILD_BARRIER_DIR:-}" ]]; then
  mkdir -p "$MOCK_BUILD_BARRIER_DIR"
  printf '%s\n' "$app" > "$MOCK_BUILD_BARRIER_DIR/bundle-$arch.txt"
  printf 'started\n' > "$MOCK_BUILD_BARRIER_DIR/started-$arch.txt"
  printf 'barrier-wait arch=%s\n' "$arch" >> "${MOCK_LOG:-/dev/null}"
  waited=0
  while [[ "$waited" -lt 200 ]]; do
    if [[ -f "$MOCK_BUILD_BARRIER_DIR/started-arm64.txt" && -f "$MOCK_BUILD_BARRIER_DIR/started-x86_64.txt" ]]; then
      break
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  if [[ "$waited" -ge 200 ]]; then
    printf 'Error: mock build-app barrier timed out for %s\n' "$arch" >&2
    exit 1
  fi
  printf 'barrier-released arch=%s\n' "$arch" >> "${MOCK_LOG:-/dev/null}"
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
printf '<plist/>\n' > "$app/Contents/Info.plist"
printf 'mock-folio-executable:%s\n' "$arch" > "$app/Contents/MacOS/Folio"
printf '%s\n' "$arch" > "$app/Contents/Resources/FolioArch.txt"
chmod +x "$app/Contents/MacOS/Folio"
exit 0
MOCK

chmod +x "$E2E_BIN/"*

# Builds a fake release repo (scripts copy + baseline arm64+x86_64 artifacts + valid SHA256SUMS).
setup_e2e_repo() {
  local repo="$1"
  local out_dir="$repo/dist/v9.9.9"
  rm -rf "$repo"
  mkdir -p "$repo/scripts/lib" "$out_dir"
  cp "$ROOT_DIR/scripts/package-release.sh" "$repo/scripts/package-release.sh"
  cp "$ROOT_DIR/scripts/build-app.sh" "$repo/scripts/build-app.sh"
  cp "$ROOT_DIR/scripts/check-signing.sh" "$repo/scripts/check-signing.sh"
  cp "$ROOT_DIR/scripts/Folio.entitlements" "$repo/scripts/Folio.entitlements"
  cp "$ROOT_DIR/scripts/lib/"*.sh "$repo/scripts/lib/"
  printf 'baseline-arm64-dmg' > "$out_dir/$ARM64_DMG"
  printf 'baseline-arm64-zip' > "$out_dir/$ARM64_ZIP"
  printf 'baseline-x86_64-dmg' > "$out_dir/$X86_DMG"
  printf 'baseline-x86_64-zip' > "$out_dir/$X86_ZIP"
  folio_release_artifacts_aggregate_checksums "$out_dir"
}

# Runs the real package-release.sh from a fake repo copy with every external tool mocked.
run_e2e_release() {
  local scenario="$1"
  local repo="$2"
  shift 2
  LAST_OUT_FILE="$TEST_TMP/e2e-$scenario.out"
  LAST_LOG_FILE="$TEST_TMP/e2e-$scenario.log"
  : > "$LAST_LOG_FILE"
  if env \
    FOLIO_SIGN_IDENTITY="Developer ID Application: Folio Test (TEAM123456)" \
    FOLIO_SECURITY_BIN="$MOCK_BIN/security" \
    FOLIO_XCODE_DEVELOPER_DIR="$E2E_DEV_DIR" \
    FOLIO_NOTARYTOOL_BIN="$E2E_BIN/notarytool" \
    FOLIO_STAPLER_BIN="$E2E_BIN/stapler" \
    FOLIO_BUILD_APP_BIN="$E2E_BIN/build-app" \
    FOLIO_PLUTIL_BIN="$E2E_BIN/plutil" \
    FOLIO_LIPO_BIN="$E2E_BIN/lipo" \
    FOLIO_DITTO_BIN="$E2E_BIN/ditto" \
    FOLIO_HDIUTIL_BIN="$E2E_BIN/hdiutil" \
    FOLIO_CODESIGN_BIN="$E2E_BIN/codesign" \
    FOLIO_SPCTL_BIN="$E2E_BIN/spctl" \
    FOLIO_MV_BIN="${E2E_FOLIO_MV_BIN:-}" \
    FOLIO_RM_BIN="${E2E_FOLIO_RM_BIN:-}" \
    FOLIO_CP_BIN="${E2E_FOLIO_CP_BIN:-}" \
    FOLIO_LN_BIN="${E2E_FOLIO_LN_BIN:-}" \
    FOLIO_ROLLBACK_CP_BIN="${E2E_FOLIO_ROLLBACK_CP_BIN:-}" \
    FOLIO_ROLLBACK_MV_BIN="${E2E_FOLIO_ROLLBACK_MV_BIN:-}" \
    FOLIO_APP_BUNDLE_PATH="${E2E_FOLIO_APP_BUNDLE_PATH:-}" \
    FOLIO_ARCH=arm64 \
    MOCK_LOG="$LAST_LOG_FILE" \
    MOCK_REPO_ROOT="$repo" \
    MOCK_ARCH_TAGGED_PACKAGING="${MOCK_ARCH_TAGGED_PACKAGING:-0}" \
    MOCK_BUILD_BARRIER_DIR="${MOCK_BUILD_BARRIER_DIR:-}" \
    MOCK_WAIT_FOR_ARM_COMMIT_DIR="${MOCK_WAIT_FOR_ARM_COMMIT_DIR:-}" \
    MOCK_WAIT_FOR_ARM_ARTIFACT="${MOCK_WAIT_FOR_ARM_ARTIFACT:-}" \
    MOCK_MV_FAIL_MATCH="${MOCK_MV_FAIL_MATCH:-}" \
    MOCK_RM_FAIL_MATCH="${MOCK_RM_FAIL_MATCH:-}" \
    MOCK_FAIL_DITTO_ZIP="${MOCK_FAIL_DITTO_ZIP:-0}" \
    MOCK_FAIL_NOTARY_SUBMIT="${MOCK_FAIL_NOTARY_SUBMIT:-0}" \
    MOCK_FAIL_NOTARY_HISTORY="${MOCK_FAIL_NOTARY_HISTORY:-0}" \
    MOCK_FAIL_HDIUTIL="${MOCK_FAIL_HDIUTIL:-0}" \
    MOCK_FAIL_SPCTL="${MOCK_FAIL_SPCTL:-0}" \
    MOCK_FAIL_CODESIGN="${MOCK_FAIL_CODESIGN:-0}" \
    MOCK_FAIL_STAPLER="${MOCK_FAIL_STAPLER:-0}" \
    bash "$repo/scripts/package-release.sh" "$@" > "$LAST_OUT_FILE" 2>&1; then
    LAST_RC=0
  else
    LAST_RC=$?
  fi
}

reset_e2e_failures() {
  MOCK_FAIL_DITTO_ZIP=0
  MOCK_FAIL_NOTARY_SUBMIT=0
  MOCK_FAIL_NOTARY_HISTORY=0
  MOCK_FAIL_HDIUTIL=0
  MOCK_FAIL_SPCTL=0
  MOCK_FAIL_CODESIGN=0
  MOCK_FAIL_STAPLER=0
}

# Asserts a failed package-release run exited nonzero, identified the injected failure, never
# reached the final commit, and left the baseline version directory byte-for-byte unchanged
# (including no hidden staging temp files — even when --clean was requested).
assert_e2e_failure_preserved() {
  local scenario="$1"
  local repo="$2"
  local baseline="$3"
  local expected_output="$4"
  local expected_log="$5"
  local out_dir="$repo/dist/v9.9.9"
  local output=""
  output="$(cat "$LAST_OUT_FILE")"
  if [[ "$LAST_RC" -ne 0 ]]; then
    pass "$scenario: exits nonzero"
  else
    fail "$scenario: unexpectedly exited 0 (output: $output)"
  fi
  check_contains "$expected_output" "$output" "$scenario: output identifies the injected failure"
  check_not_contains "==> Committing staged artifacts" "$output" "$scenario: failure never reaches final commit"
  check_eq "$baseline" "$(snapshot_dir "$out_dir")" "$scenario: old arm64+x86_64 artifacts and SHA256SUMS byte-identical, no stray temp files"
  check_contains "$expected_log" "$(cat "$LAST_LOG_FILE")" "$scenario: injected failure point was reached"
}

# (a) ZIP creation failure (ditto fails on .zip) — include --clean to prove it is deferred.
E2E_ZIP_REPO="$TEST_TMP/e2e-repo-zip-fail"
setup_e2e_repo "$E2E_ZIP_REPO"
E2E_ZIP_BASELINE="$(snapshot_dir "$E2E_ZIP_REPO/dist/v9.9.9")"
reset_e2e_failures
MOCK_FAIL_DITTO_ZIP=1
run_e2e_release "zip-fail" "$E2E_ZIP_REPO" --clean --no-notarize 9.9.9
assert_e2e_failure_preserved "ZIP creation failure (--clean)" "$E2E_ZIP_REPO" "$E2E_ZIP_BASELINE" "mock ditto zip creation failed" "ditto -c -k --sequesterRsrc --keepParent"
reset_e2e_failures

# (b) Notarization failure (notarytool submit fails) with --notarize + --clean.
E2E_NOTARY_REPO="$TEST_TMP/e2e-repo-notary-fail"
setup_e2e_repo "$E2E_NOTARY_REPO"
E2E_NOTARY_BASELINE="$(snapshot_dir "$E2E_NOTARY_REPO/dist/v9.9.9")"
reset_e2e_failures
MOCK_FAIL_NOTARY_SUBMIT=1
run_e2e_release "notary-fail" "$E2E_NOTARY_REPO" --clean --notarize 9.9.9
assert_e2e_failure_preserved "Notarization failure (--notarize --clean)" "$E2E_NOTARY_REPO" "$E2E_NOTARY_BASELINE" "Apple Notarization failed for Folio.app" "notarytool submit"
reset_e2e_failures

# (c) DMG creation failure (hdiutil fails) after the ZIP was already staged.
E2E_DMG_REPO="$TEST_TMP/e2e-repo-dmg-fail"
setup_e2e_repo "$E2E_DMG_REPO"
E2E_DMG_BASELINE="$(snapshot_dir "$E2E_DMG_REPO/dist/v9.9.9")"
reset_e2e_failures
MOCK_FAIL_HDIUTIL=1
run_e2e_release "dmg-fail" "$E2E_DMG_REPO" --clean --no-notarize 9.9.9
assert_e2e_failure_preserved "DMG creation failure (--clean)" "$E2E_DMG_REPO" "$E2E_DMG_BASELINE" "mock hdiutil failed" "hdiutil create"
reset_e2e_failures

# (d) Gatekeeper assessment failure (spctl fails) after ZIP + DMG + stapling succeeded.
E2E_SPCTL_REPO="$TEST_TMP/e2e-repo-spctl-fail"
setup_e2e_repo "$E2E_SPCTL_REPO"
E2E_SPCTL_BASELINE="$(snapshot_dir "$E2E_SPCTL_REPO/dist/v9.9.9")"
reset_e2e_failures
MOCK_FAIL_SPCTL=1
run_e2e_release "spctl-fail" "$E2E_SPCTL_REPO" --clean --notarize 9.9.9
assert_e2e_failure_preserved "spctl failure (--notarize --clean)" "$E2E_SPCTL_REPO" "$E2E_SPCTL_BASELINE" "mock Gatekeeper assessment failed" "spctl --assess"
reset_e2e_failures

# (e2e commit) Real package-release flow with an injected transactional commit failure:
# notarization/stapling/spctl all succeed, then the SHA256SUMS.txt publish mv fails. The whole
# commit must roll back the already-published DMG/ZIP, restoring the old two-arch set + checksum.
E2E_TXN_REPO="$TEST_TMP/e2e-repo-commit-fail"
setup_e2e_repo "$E2E_TXN_REPO"
E2E_TXN_BASELINE="$(snapshot_dir "$E2E_TXN_REPO/dist/v9.9.9")"
reset_e2e_failures
E2E_FOLIO_MV_BIN="$TXN_BIN/mv"
MOCK_MV_FAIL_MATCH="SHA256SUMS.txt"; export MOCK_MV_FAIL_MATCH
run_e2e_release "txn-commit-fail" "$E2E_TXN_REPO" --clean --notarize 9.9.9
reset_e2e_failures
unset E2E_FOLIO_MV_BIN
if [[ "$LAST_RC" -ne 0 ]]; then
  pass "e2e transactional commit failure: exits nonzero"
else
  fail "e2e transactional commit failure: unexpectedly exited 0"
fi
E2E_TXN_OUT="$(cat "$LAST_OUT_FILE")"
E2E_TXN_LOG="$(cat "$LAST_LOG_FILE")"
check_contains "failed to publish SHA256SUMS.txt" "$E2E_TXN_OUT" "e2e transactional commit failure: error names the checksum publish step"
check_contains "$ARM64_DMG" "$E2E_TXN_LOG" "e2e transactional commit failure: DMG was published before the injected checksum failure"
check_contains "$ARM64_ZIP" "$E2E_TXN_LOG" "e2e transactional commit failure: ZIP was published before the injected checksum failure"
check_not_contains "==> Release artifacts ready" "$E2E_TXN_OUT" "e2e transactional commit failure: never reports release artifacts ready"
check_eq "$E2E_TXN_BASELINE" "$(snapshot_dir "$E2E_TXN_REPO/dist/v9.9.9")" "e2e transactional commit failure: old arm64+x86_64 artifacts + SHA256SUMS byte-identical, no hidden leftovers"
if [[ ! -e "$E2E_TXN_REPO/dist/v9.9.9/.folio-release-commit.lock" ]]; then
  pass "e2e transactional commit failure: commit lock released"
else
  fail "e2e transactional commit failure: commit lock was left behind"
fi

# Success path A (default): old x86_64 preserved, arm64 replaced by staged artifacts,
# SHA256SUMS aggregates all 4 artifacts and verifies.
E2E_OK_REPO="$TEST_TMP/e2e-repo-success"
setup_e2e_repo "$E2E_OK_REPO"
OUT_OK="$E2E_OK_REPO/dist/v9.9.9"
reset_e2e_failures
run_e2e_release "success-default" "$E2E_OK_REPO" --notarize 9.9.9
if [[ "$LAST_RC" -eq 0 ]]; then
  pass "success default (--notarize): exits 0"
else
  fail "success default (--notarize): expected exit 0, got $LAST_RC"
fi
check_file_equals "mock-dmg:$ARM64_DMG" "$OUT_OK/$ARM64_DMG" "success default: arm64 DMG replaced by staged artifact"
check_file_equals "mock-zip:$ARM64_ZIP" "$OUT_OK/$ARM64_ZIP" "success default: arm64 ZIP replaced by staged artifact"
check_file_equals "baseline-x86_64-dmg" "$OUT_OK/$X86_DMG" "success default: x86_64 DMG preserved byte-for-byte"
check_file_equals "baseline-x86_64-zip" "$OUT_OK/$X86_ZIP" "success default: x86_64 ZIP preserved byte-for-byte"
check_eq "5" "$(cd "$OUT_OK" && /bin/ls -A | wc -l | /usr/bin/tr -d ' ')" "success default: version dir has exactly 4 artifacts + SHA256SUMS.txt (no stray temp files)"
E2E_EXPECTED_4="$(cd "$OUT_OK" && /usr/bin/shasum -a 256 "$ARM64_DMG" "$ARM64_ZIP" "$X86_DMG" "$X86_ZIP")"
check_file_equals "$E2E_EXPECTED_4" "$OUT_OK/SHA256SUMS.txt" "success default: SHA256SUMS aggregates all 4 artifacts in sorted order"
if (cd "$OUT_OK" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "success default: shasum -c SHA256SUMS.txt verifies all artifacts"
else
  fail "success default: shasum -c SHA256SUMS.txt failed"
fi
check_contains "notarytool submit" "$(cat "$LAST_LOG_FILE")" "success default: notarization actually ran"
check_contains "spctl --assess" "$(cat "$LAST_LOG_FILE")" "success default: Gatekeeper assessment actually ran"
check_contains "==> Committing staged artifacts" "$(cat "$LAST_OUT_FILE")" "success default: final commit ran"

# Success path B (--clean): other arch artifacts removed only at commit, current arch replaced,
# SHA256SUMS contains only current-arch artifacts and verifies.
E2E_CLEAN_REPO="$TEST_TMP/e2e-repo-clean-success"
setup_e2e_repo "$E2E_CLEAN_REPO"
OUT_CLEAN="$E2E_CLEAN_REPO/dist/v9.9.9"
reset_e2e_failures
run_e2e_release "success-clean" "$E2E_CLEAN_REPO" --notarize --clean 9.9.9
if [[ "$LAST_RC" -eq 0 ]]; then
  pass "success --clean (--notarize): exits 0"
else
  fail "success --clean (--notarize): expected exit 0, got $LAST_RC"
fi
if [[ ! -e "$OUT_CLEAN/$X86_DMG" && ! -e "$OUT_CLEAN/$X86_ZIP" ]]; then
  pass "success --clean: other-architecture artifacts removed"
else
  fail "success --clean: other-architecture artifacts still present"
fi
check_file_equals "mock-dmg:$ARM64_DMG" "$OUT_CLEAN/$ARM64_DMG" "success --clean: arm64 DMG replaced by staged artifact"
check_file_equals "mock-zip:$ARM64_ZIP" "$OUT_CLEAN/$ARM64_ZIP" "success --clean: arm64 ZIP replaced by staged artifact"
check_eq "3" "$(cd "$OUT_CLEAN" && /bin/ls -A | wc -l | /usr/bin/tr -d ' ')" "success --clean: version dir contains only arm64 artifacts + SHA256SUMS.txt"
check_eq "2" "$(wc -l < "$OUT_CLEAN/SHA256SUMS.txt" | /usr/bin/tr -d ' ')" "success --clean: SHA256SUMS has 2 entries (current arch only)"
E2E_EXPECTED_2="$(cd "$OUT_CLEAN" && /usr/bin/shasum -a 256 "$ARM64_DMG" "$ARM64_ZIP")"
check_file_equals "$E2E_EXPECTED_2" "$OUT_CLEAN/SHA256SUMS.txt" "success --clean: SHA256SUMS aggregates current-arch artifacts in sorted order"
if (cd "$OUT_CLEAN" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "success --clean: shasum -c SHA256SUMS.txt verifies all artifacts"
else
  fail "success --clean: shasum -c SHA256SUMS.txt failed"
fi

# ---------------------------------------------------------------------------
# 3c. R4-08: interleaved concurrent arm64 + x86_64 package-release in one workspace
# ---------------------------------------------------------------------------
E2E_CONC_REPO="$TEST_TMP/e2e-repo-concurrent"
setup_e2e_repo "$E2E_CONC_REPO"
rm -rf "$E2E_CONC_REPO/dist/v9.9.9" "$E2E_CONC_REPO/build"
CONC_BARRIER_DIR="$TEST_TMP/conc-barrier"
rm -rf "$CONC_BARRIER_DIR"
mkdir -p "$CONC_BARRIER_DIR"
CONC_OUT="$E2E_CONC_REPO/dist/v9.9.9"
CONC_ARM_OUT="$TEST_TMP/conc-arm64.out"
CONC_X86_OUT="$TEST_TMP/conc-x86_64.out"
CONC_ARM_LOG="$TEST_TMP/conc-arm64.log"
CONC_X86_LOG="$TEST_TMP/conc-x86_64.log"
: > "$CONC_ARM_OUT"
: > "$CONC_X86_OUT"
: > "$CONC_ARM_LOG"
: > "$CONC_X86_LOG"

# Pre-state: no workspace build/Folio.app (or build/) exists before the concurrent packaging.
if [[ ! -e "$E2E_CONC_REPO/build" && ! -e "$E2E_CONC_REPO/build/Folio.app" ]]; then
  pass "concurrent packages: workspace build/Folio.app absent before packaging"
else
  fail "concurrent packages: workspace build/ unexpectedly present before packaging"
fi

# Shared mock environment exported to both concurrent package-release processes.
export FOLIO_SIGN_IDENTITY="Developer ID Application: Folio Test (TEAM123456)"
export FOLIO_SECURITY_BIN="$MOCK_BIN/security"
export FOLIO_XCODE_DEVELOPER_DIR="$E2E_DEV_DIR"
export FOLIO_NOTARYTOOL_BIN="$E2E_BIN/notarytool"
export FOLIO_STAPLER_BIN="$E2E_BIN/stapler"
export FOLIO_BUILD_APP_BIN="$E2E_BIN/build-app"
export FOLIO_PLUTIL_BIN="$E2E_BIN/plutil"
export FOLIO_LIPO_BIN="$E2E_BIN/lipo"
export FOLIO_DITTO_BIN="$E2E_BIN/ditto"
export FOLIO_HDIUTIL_BIN="$E2E_BIN/hdiutil"
export FOLIO_CODESIGN_BIN="$E2E_BIN/codesign"
export FOLIO_SPCTL_BIN="$E2E_BIN/spctl"
export MOCK_REPO_ROOT="$E2E_CONC_REPO"
export MOCK_ARCH_TAGGED_PACKAGING=1
export MOCK_BUILD_BARRIER_DIR="$CONC_BARRIER_DIR"
export MOCK_FAIL_DITTO_ZIP=0
export MOCK_FAIL_NOTARY_SUBMIT=0
export MOCK_FAIL_NOTARY_HISTORY=0
export MOCK_FAIL_HDIUTIL=0
export MOCK_FAIL_SPCTL=0
export MOCK_FAIL_CODESIGN=0
export MOCK_FAIL_STAPLER=0
export MOCK_MV_FAIL_MATCH=""
export MOCK_RM_FAIL_MATCH=""
export MOCK_ROLLBACK_FAIL_MATCH=""

# Launch both architectures concurrently in the same workspace. The build-app mock's barrier
# makes both builds overlap (each waits until both have started); the x86_64 ditto mock then
# waits for the arm64 commit to finish (artifact + checksum present, lock released) so the final
# commits serialize cleanly while packaging/build work stayed interleaved.
FOLIO_ARCH=arm64 MOCK_LOG="$CONC_ARM_LOG" \
  bash "$E2E_CONC_REPO/scripts/package-release.sh" --no-notarize 9.9.9 > "$CONC_ARM_OUT" 2>&1 &
CONC_ARM_PID=$!
FOLIO_ARCH=x86_64 MOCK_LOG="$CONC_X86_LOG" \
  MOCK_WAIT_FOR_ARM_COMMIT_DIR="$CONC_OUT" \
  MOCK_WAIT_FOR_ARM_ARTIFACT="$ARM64_ZIP" \
  bash "$E2E_CONC_REPO/scripts/package-release.sh" --no-notarize 9.9.9 > "$CONC_X86_OUT" 2>&1 &
CONC_X86_PID=$!
if wait "$CONC_ARM_PID"; then CONC_ARM_RC=0; else CONC_ARM_RC=$?; fi
if wait "$CONC_X86_PID"; then CONC_X86_RC=0; else CONC_X86_RC=$?; fi

# Drop the exported concurrent-run environment before later sections.
unset FOLIO_SIGN_IDENTITY FOLIO_SECURITY_BIN FOLIO_XCODE_DEVELOPER_DIR FOLIO_NOTARYTOOL_BIN \
  FOLIO_STAPLER_BIN FOLIO_BUILD_APP_BIN FOLIO_PLUTIL_BIN FOLIO_LIPO_BIN FOLIO_DITTO_BIN \
  FOLIO_HDIUTIL_BIN FOLIO_CODESIGN_BIN FOLIO_SPCTL_BIN MOCK_REPO_ROOT \
  MOCK_ARCH_TAGGED_PACKAGING MOCK_BUILD_BARRIER_DIR MOCK_FAIL_DITTO_ZIP \
  MOCK_FAIL_NOTARY_SUBMIT MOCK_FAIL_NOTARY_HISTORY MOCK_FAIL_HDIUTIL MOCK_FAIL_SPCTL \
  MOCK_FAIL_CODESIGN MOCK_FAIL_STAPLER MOCK_MV_FAIL_MATCH MOCK_RM_FAIL_MATCH \
  MOCK_ROLLBACK_FAIL_MATCH

if [[ "$CONC_ARM_RC" -eq 0 ]]; then
  pass "concurrent packages: arm64 run exits 0"
else
  echo "--- arm64 concurrent run output ---" >&2
  cat "$CONC_ARM_OUT" >&2
  fail "concurrent packages: arm64 run exited $CONC_ARM_RC"
fi
if [[ "$CONC_X86_RC" -eq 0 ]]; then
  pass "concurrent packages: x86_64 run exits 0"
else
  echo "--- x86_64 concurrent run output ---" >&2
  cat "$CONC_X86_OUT" >&2
  fail "concurrent packages: x86_64 run exited $CONC_X86_RC"
fi

# Build interleaving: both mocks entered the barrier and were released only after both started.
if [[ -f "$CONC_BARRIER_DIR/started-arm64.txt" && -f "$CONC_BARRIER_DIR/started-x86_64.txt" ]]; then
  pass "concurrent packages: build barrier observed both arm64 and x86_64 builds started"
else
  fail "concurrent packages: build barrier markers missing"
fi
check_contains "barrier-wait arch=arm64" "$(cat "$CONC_ARM_LOG")" "concurrent packages: arm64 build entered the barrier"
check_contains "barrier-wait arch=x86_64" "$(cat "$CONC_X86_LOG")" "concurrent packages: x86_64 build entered the barrier"
check_contains "barrier-released arch=arm64" "$(cat "$CONC_ARM_LOG")" "concurrent packages: arm64 build was released by the barrier"
check_contains "barrier-released arch=x86_64" "$(cat "$CONC_X86_LOG")" "concurrent packages: x86_64 build was released by the barrier"
check_contains "waited-for-arm-commit" "$(cat "$CONC_X86_LOG")" "concurrent packages: x86_64 packaging waited for arm64 commit completion"
check_not_contains "waited-for-arm-commit" "$(cat "$CONC_ARM_LOG")" "concurrent packages: arm64 did not wait on x86_64"

# Bundle isolation: distinct per-invocation FOLIO_APP_BUNDLE_PATH values, never build/Folio.app.
CONC_ARM_BUNDLE="$(cat "$CONC_BARRIER_DIR/bundle-arm64.txt" 2>/dev/null || true)"
CONC_X86_BUNDLE="$(cat "$CONC_BARRIER_DIR/bundle-x86_64.txt" 2>/dev/null || true)"
if [[ -n "$CONC_ARM_BUNDLE" && -n "$CONC_X86_BUNDLE" && "$CONC_ARM_BUNDLE" != "$CONC_X86_BUNDLE" ]]; then
  pass "concurrent packages: each arch used a distinct isolated FOLIO_APP_BUNDLE_PATH"
else
  fail "concurrent packages: bundle paths missing or shared (arm='$CONC_ARM_BUNDLE' x86='$CONC_X86_BUNDLE')"
fi
if [[ "$CONC_ARM_BUNDLE" != "$E2E_CONC_REPO/build/Folio.app" && "$CONC_X86_BUNDLE" != "$E2E_CONC_REPO/build/Folio.app" ]]; then
  pass "concurrent packages: bundles were never placed at workspace build/Folio.app"
else
  fail "concurrent packages: a run used workspace build/Folio.app"
fi
check_contains "bundle=$CONC_ARM_BUNDLE" "$(cat "$CONC_ARM_LOG")" "concurrent packages: arm64 build-app received its isolated bundle path"
check_contains "bundle=$CONC_X86_BUNDLE" "$(cat "$CONC_X86_LOG")" "concurrent packages: x86_64 build-app received its isolated bundle path"
check_not_contains "$CONC_X86_BUNDLE" "$(cat "$CONC_ARM_LOG")" "concurrent packages: arm64 run never touched the x86_64 bundle path"
check_not_contains "$CONC_ARM_BUNDLE" "$(cat "$CONC_X86_LOG")" "concurrent packages: x86_64 run never touched the arm64 bundle path"
if [[ ! -e "$E2E_CONC_REPO/build" ]]; then
  pass "concurrent packages: workspace build/ still absent after both runs (zero build/Folio.app pollution)"
else
  fail "concurrent packages: workspace build/ was created: $(cd "$E2E_CONC_REPO" && /bin/ls -A build 2>/dev/null)"
fi

# Artifact content isolation: each arch's ZIP/DMG carries only its own tagged app bundle content.
check_eq "5" "$(cd "$CONC_OUT" && /bin/ls -A | wc -l | /usr/bin/tr -d ' ')" "concurrent packages: version dir has exactly 4 arch artifacts + SHA256SUMS.txt (no hidden leftovers)"
CONC_ARM_ZIP_CONTENT="$(cat "$CONC_OUT/$ARM64_ZIP" 2>/dev/null || true)"
CONC_ARM_DMG_CONTENT="$(cat "$CONC_OUT/$ARM64_DMG" 2>/dev/null || true)"
CONC_X86_ZIP_CONTENT="$(cat "$CONC_OUT/$X86_ZIP" 2>/dev/null || true)"
CONC_X86_DMG_CONTENT="$(cat "$CONC_OUT/$X86_DMG" 2>/dev/null || true)"
check_contains "arch-tag:arm64" "$CONC_ARM_ZIP_CONTENT" "concurrent packages: arm64 ZIP carries the arm64-tagged app bundle"
check_contains "exec:mock-folio-executable:arm64" "$CONC_ARM_ZIP_CONTENT" "concurrent packages: arm64 ZIP carries the arm64 executable tag"
check_not_contains "x86_64" "$CONC_ARM_ZIP_CONTENT" "concurrent packages: arm64 ZIP contains no x86_64 content"
check_contains "arch-tag:arm64" "$CONC_ARM_DMG_CONTENT" "concurrent packages: arm64 DMG carries the arm64-tagged app bundle"
check_contains "exec:mock-folio-executable:arm64" "$CONC_ARM_DMG_CONTENT" "concurrent packages: arm64 DMG carries the arm64 executable tag"
check_not_contains "x86_64" "$CONC_ARM_DMG_CONTENT" "concurrent packages: arm64 DMG contains no x86_64 content"
check_contains "arch-tag:x86_64" "$CONC_X86_ZIP_CONTENT" "concurrent packages: x86_64 ZIP carries the x86_64-tagged app bundle"
check_contains "exec:mock-folio-executable:x86_64" "$CONC_X86_ZIP_CONTENT" "concurrent packages: x86_64 ZIP carries the x86_64 executable tag"
check_not_contains "arm64" "$CONC_X86_ZIP_CONTENT" "concurrent packages: x86_64 ZIP contains no arm64 content"
check_contains "arch-tag:x86_64" "$CONC_X86_DMG_CONTENT" "concurrent packages: x86_64 DMG carries the x86_64-tagged app bundle"
check_contains "exec:mock-folio-executable:x86_64" "$CONC_X86_DMG_CONTENT" "concurrent packages: x86_64 DMG carries the x86_64 executable tag"
check_not_contains "arm64" "$CONC_X86_DMG_CONTENT" "concurrent packages: x86_64 DMG contains no arm64 content"

# R2-16 commit semantics: second commit preserved the first arch; SHA256SUMS aggregates both.
CONC_EXPECTED_SUMS="$(cd "$CONC_OUT" && /usr/bin/shasum -a 256 "$ARM64_DMG" "$ARM64_ZIP" "$X86_DMG" "$X86_ZIP")"
check_file_equals "$CONC_EXPECTED_SUMS" "$CONC_OUT/SHA256SUMS.txt" "concurrent packages: SHA256SUMS aggregates both arch artifacts in sorted order"
check_eq "4" "$(wc -l < "$CONC_OUT/SHA256SUMS.txt" | /usr/bin/tr -d ' ')" "concurrent packages: SHA256SUMS has all 4 artifact entries"
if (cd "$CONC_OUT" && /usr/bin/shasum -a 256 -c SHA256SUMS.txt >/dev/null 2>&1); then
  pass "concurrent packages: shasum -c SHA256SUMS.txt verifies all 4 artifacts"
else
  fail "concurrent packages: shasum -c SHA256SUMS.txt failed"
fi
check_contains "$ARM64_ZIP" "$(cat "$CONC_OUT/SHA256SUMS.txt")" "concurrent packages: arm64 artifact preserved in SHA256SUMS"
check_contains "$X86_ZIP" "$(cat "$CONC_OUT/SHA256SUMS.txt")" "concurrent packages: x86_64 artifact included in SHA256SUMS"

# WORK_TMP bundles are cleaned by each package-release exit trap.
if [[ -n "$CONC_ARM_BUNDLE" && ! -e "$CONC_ARM_BUNDLE" && ! -e "$(dirname "$CONC_ARM_BUNDLE")" ]]; then
  pass "concurrent packages: arm64 WORK_TMP/bundle cleaned up"
else
  fail "concurrent packages: arm64 WORK_TMP/bundle leftover at '$CONC_ARM_BUNDLE'"
fi
if [[ -n "$CONC_X86_BUNDLE" && ! -e "$CONC_X86_BUNDLE" && ! -e "$(dirname "$CONC_X86_BUNDLE")" ]]; then
  pass "concurrent packages: x86_64 WORK_TMP/bundle cleaned up"
else
  fail "concurrent packages: x86_64 WORK_TMP/bundle leftover at '$CONC_X86_BUNDLE'"
fi

# ---------------------------------------------------------------------------
# 3d. R5-04: strict FOLIO_APP_BUNDLE_PATH validation (never rm -rf arbitrary dirs)
# ---------------------------------------------------------------------------
VAL_BIN="$TEST_TMP/val-bin"
VAL_SWIFT_BIN_DIR="$TEST_TMP/val-swift-bin"
VAL_REPO="$TEST_TMP/val-repo"
VAL_WORK="$TEST_TMP/val-work"
VAL_REJECTS="$VAL_WORK/rejects"
VAL_SAFE_BIN="$TEST_TMP/val-safe-bin"
mkdir -p "$VAL_BIN" "$VAL_SWIFT_BIN_DIR" "$VAL_SAFE_BIN" "$VAL_REJECTS"
rm -rf "$VAL_REPO"
mkdir -p "$VAL_REPO/scripts/lib"
cp "$ROOT_DIR/scripts/build-app.sh" "$ROOT_DIR/scripts/package-release.sh" "$ROOT_DIR/scripts/check-signing.sh" "$ROOT_DIR/scripts/Folio.entitlements" "$VAL_REPO/scripts/"
cp "$ROOT_DIR/scripts/lib/"*.sh "$VAL_REPO/scripts/lib/"
printf '#!/bin/sh\necho fake-folio-executable\n' > "$VAL_SWIFT_BIN_DIR/FolioApp"
chmod +x "$VAL_SWIFT_BIN_DIR/FolioApp"

# Safety guard in PATH: even if a validation bug let build-app reach `rm -rf`, never allow removal
# of `/`, `$HOME`, or the fake workspace root. Only used by the R5-04 script invocations.
cat > "$VAL_SAFE_BIN/rm" <<'MOCK'
#!/bin/bash
guard_repo="${VAL_GUARD_REPO:-/nonexistent-guard-repo}"
for arg in "$@"; do
  case "$arg" in
    "/"|"${HOME:-/nonexistent-home}"|"$guard_repo"|"$guard_repo/")
      printf 'SAFETY-GUARD: refusing to rm protected path: %s\n' "$arg" >&2
      exit 99
      ;;
  esac
done
exec /bin/rm "$@"
MOCK
chmod +x "$VAL_SAFE_BIN/rm"

# Mock Swift toolchain: handles `build` (optionally polluting the target bundle during compile),
# `--show-bin-path`, and the generated icon script invocation; records any invocation in a marker.
cat > "$VAL_BIN/swift" <<'MOCK'
#!/bin/bash
if [[ -n "${MOCK_SWIFT_MARKER:-}" ]]; then
  printf 'swift %s\n' "$*" >> "$MOCK_SWIFT_MARKER"
fi
if [[ "${1:-}" == "build" ]]; then
  if [[ "$*" == *"--show-bin-path"* ]]; then
    printf '%s\n' "${MOCK_SWIFT_BIN_DIR:-$PWD}"
    exit 0
  fi
  if [[ "${MOCK_SWIFT_POLLUTE_APP_BUNDLE:-0}" == "1" && -n "${FOLIO_APP_BUNDLE_PATH:-}" ]]; then
    rm -rf "$FOLIO_APP_BUNDLE_PATH"
    mkdir -p "$FOLIO_APP_BUNDLE_PATH"
    printf 'polluted-during-build\n' > "$FOLIO_APP_BUNDLE_PATH/sentinel.txt"
  fi
  exit 0
fi
if [[ "${1:-}" == *.swift ]]; then
  mkdir -p "${2:-/nonexistent}" 2>/dev/null || true
  printf 'png' > "${2:-/nonexistent}/icon_16x16.png" 2>/dev/null || true
  exit 0
fi
exit 0
MOCK

cat > "$VAL_BIN/iconutil" <<'MOCK'
#!/bin/bash
out=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then out="$arg"; fi
  prev="$arg"
done
if [[ -n "$out" ]]; then printf 'icns' > "$out"; fi
exit 0
MOCK

cat > "$VAL_BIN/codesign" <<'MOCK'
#!/bin/bash
printf 'codesign %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
exit 0
MOCK

cat > "$VAL_BIN/xattr" <<'MOCK'
#!/bin/bash
exit 0
MOCK

# Mock build-app used by package-release fast-fail checks: records whether package-release ever
# reached the build-app invocation.
cat > "$VAL_BIN/build-app-marker" <<'MOCK'
#!/bin/bash
printf 'build-app %s\n' "$*" >> "${MOCK_BUILD_APP_MARKER:-/dev/null}"
exit 0
MOCK

# Injectable plist readers used by the validation helper tests.
cat > "$VAL_BIN/plistbuddy-mock" <<'MOCK'
#!/bin/bash
key="${2:-}"
key="${key#Print :}"
case "$key" in
  CFBundleIdentifier) printf 'com.folio.filemanager\n' ;;
  CFBundleExecutable) printf 'Folio\n' ;;
  *) exit 1 ;;
esac
MOCK
cat > "$VAL_BIN/plutil-mock" <<'MOCK'
#!/bin/bash
key="${2:-}"
case "$key" in
  CFBundleIdentifier) printf 'com.folio.filemanager\n' ;;
  CFBundleExecutable) printf 'Folio\n' ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$VAL_BIN/"* "$VAL_SAFE_BIN/rm"

# Creates an `.app` bundle with the given Info.plist identifier/executable (+ a matching binary).
make_app_bundle() {
  local app="$1"
  local bundle_id="$2"
  local exec_name="$3"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>${bundle_id}</string>
    <key>CFBundleExecutable</key>
    <string>${exec_name}</string>
</dict>
</plist>
PLIST
  printf 'exec:%s\n' "$exec_name" > "$app/Contents/MacOS/$exec_name"
  chmod +x "$app/Contents/MacOS/$exec_name"
}

VAL_ERR_FILE="$TEST_TMP/val-validate.err"
check_validate_ok() {
  local label="$1"
  local path="$2"
  shift 2
  : > "$VAL_ERR_FILE"
  if folio_validate_app_bundle_path "$path" "com.folio.filemanager" "Folio" "$@" >/dev/null 2>"$VAL_ERR_FILE"; then
    pass "validate allows: $label"
  else
    fail "validate rejected valid case: $label ($(cat "$VAL_ERR_FILE"))"
  fi
}

check_validate_reject() {
  local label="$1"
  local path="$2"
  shift 2
  : > "$VAL_ERR_FILE"
  if folio_validate_app_bundle_path "$path" "com.folio.filemanager" "Folio" "$@" >/dev/null 2>"$VAL_ERR_FILE"; then
    fail "validate accepted unsafe case: $label -> '$path'"
    return
  fi
  pass "validate rejects: $label"
  if /usr/bin/grep -Fq "FOLIO_APP_BUNDLE_PATH" "$VAL_ERR_FILE"; then
    pass "validate rejects $label with a FOLIO_APP_BUNDLE_PATH-named error"
  else
    fail "validate rejects $label without naming FOLIO_APP_BUNDLE_PATH: $(cat "$VAL_ERR_FILE")"
  fi
}

# Build the shared fixture tree.
VAL_ORDINARY="$VAL_REJECTS/ordinary-dir"
mkdir -p "$VAL_ORDINARY"
printf 'keep-ordinary\n' > "$VAL_ORDINARY/sentinel.txt"
VAL_EMPTY_ORDINARY="$VAL_REJECTS/empty-dir"
mkdir -p "$VAL_EMPTY_ORDINARY"
VAL_FAKE_APP="$VAL_REJECTS/Fake.app"
mkdir -p "$VAL_FAKE_APP"
printf 'keep-fake\n' > "$VAL_FAKE_APP/sentinel.txt"
VAL_EMPTY_APP="$VAL_REJECTS/Empty.app"
mkdir -p "$VAL_EMPTY_APP"
VAL_OTHER_APP="$VAL_REJECTS/OtherApp.app"
make_app_bundle "$VAL_OTHER_APP" "org.example.otherapp" "OtherApp"
printf 'keep-other\n' > "$VAL_OTHER_APP/sentinel.txt"
VAL_WRONG_EXEC_APP="$VAL_REJECTS/WrongExec.app"
make_app_bundle "$VAL_WRONG_EXEC_APP" "com.folio.filemanager" "WrongExec"
printf 'keep-wrong-exec\n' > "$VAL_WRONG_EXEC_APP/sentinel.txt"
VAL_FILE_APP="$VAL_REJECTS/Regular.app"
printf 'regular-file-not-dir\n' > "$VAL_FILE_APP"
VAL_PARENT_FILE="$VAL_REJECTS/parent-file"
printf 'parent-not-dir\n' > "$VAL_PARENT_FILE"
VAL_PARENT_LINK="$VAL_REJECTS/parent-link-file"
ln -s "$VAL_PARENT_FILE" "$VAL_PARENT_LINK"
VAL_ROOT_ARG_APP="$VAL_WORK/root-arg.app"
VAL_VALID_BUNDLE="$VAL_WORK/valid/Folio.app"
make_app_bundle "$VAL_VALID_BUNDLE" "com.folio.filemanager" "Folio"
VAL_LINK_TARGET="$VAL_WORK/valid/LinkTarget.app"
make_app_bundle "$VAL_LINK_TARGET" "com.folio.filemanager" "Folio"
printf 'keep-link-target\n' > "$VAL_LINK_TARGET/sentinel.txt"
VAL_SYMLINK_APP="$VAL_REJECTS/link-to-valid.app"
ln -s "$VAL_LINK_TARGET" "$VAL_SYMLINK_APP"
VAL_DANGLING_APP="$VAL_REJECTS/dangling.app"
ln -s "$VAL_REJECTS/missing-target" "$VAL_DANGLING_APP"
VAL_LINK_PLIST_APP="$VAL_REJECTS/LinkPlist.app"
mkdir -p "$VAL_LINK_PLIST_APP/Contents"
ln -s "$VAL_VALID_BUNDLE/Contents/Info.plist" "$VAL_LINK_PLIST_APP/Contents/Info.plist"
VALID_LINK_PLIST_BASELINE="$(snapshot_dir "$VAL_LINK_PLIST_APP")"
VAL_LINK_CONTENTS_APP="$VAL_REJECTS/LinkContents.app"
mkdir -p "$VAL_LINK_CONTENTS_APP"
ln -s "$VAL_VALID_BUNDLE/Contents" "$VAL_LINK_CONTENTS_APP/Contents"

# --- Direct helper validation coverage -------------------------------------------------------
check_validate_ok "nonexistent nested Folio.app" "$VAL_WORK/direct/new/Folio.app"
check_validate_ok "nonexistent path with spaces" "$VAL_WORK/space dir/new/Folio.app"
check_validate_ok "existing verified Folio.app" "$VAL_VALID_BUNDLE"
check_validate_ok "existing verified Folio.app with trailing slash" "$VAL_VALID_BUNDLE/"
check_validate_ok "nonexistent Folio.app under HOME" "${HOME:-/tmp}/nonexistent-folio-check/Folio.app"
check_validate_ok "nonexistent Folio.app under workspace root" "$VAL_REPO/build/Folio.app"

check_validate_reject "empty path" ""
check_validate_reject "filesystem root /" "/"
check_validate_reject "filesystem root ///" "///"
check_validate_reject "relative path" "Folio.app"
check_validate_reject "dot component" "$VAL_WORK/./Folio.app"
check_validate_reject "dot-dot component" "$VAL_WORK/../Folio.app"
check_validate_reject "trailing dot component" "$VAL_WORK/Folio.app/."
check_validate_reject "basename exactly .app" "$VAL_WORK/rejects/.app"
check_validate_reject "non-.app basename" "$VAL_WORK/rejects/NotAnApp"
check_validate_reject "wrong suffix .appx" "$VAL_WORK/rejects/Foo.appx"
check_validate_reject "repo root (\$ROOT_DIR)" "$ROOT_DIR"
check_validate_reject "repo root trailing slash" "$ROOT_DIR/"
if [[ -n "${HOME:-}" ]]; then
  check_validate_reject "HOME" "$HOME"
  check_validate_reject "HOME trailing slash" "$HOME/"
fi
check_validate_reject "explicit workspace-root argument" "$VAL_ROOT_ARG_APP" "$VAL_ROOT_ARG_APP"
check_validate_reject "existing ordinary non-empty dir" "$VAL_ORDINARY"
check_validate_reject "existing ordinary empty dir" "$VAL_EMPTY_ORDINARY"
check_validate_reject "existing empty .app dir" "$VAL_EMPTY_APP"
check_validate_reject "Fake.app with sentinel (no Info.plist)" "$VAL_FAKE_APP"
check_validate_reject "OtherApp.app mismatched identifier/executable" "$VAL_OTHER_APP"
check_validate_reject "WrongExec.app mismatched executable" "$VAL_WRONG_EXEC_APP"
check_validate_reject "existing regular file named .app" "$VAL_FILE_APP"
check_validate_reject "target under regular-file parent" "$VAL_PARENT_FILE/Folio.app"
check_validate_reject "target under symlink-to-file parent" "$VAL_PARENT_LINK/Folio.app"
check_validate_reject "symlink to valid Folio.app" "$VAL_SYMLINK_APP"
check_validate_reject "dangling symlink" "$VAL_DANGLING_APP"
check_validate_reject "symlinked Contents/Info.plist" "$VAL_LINK_PLIST_APP"
check_validate_reject "symlinked Contents directory" "$VAL_LINK_CONTENTS_APP"

# Unreadable Info.plist with real readers -> reject; injectable readers can verify it.
VAL_GARBAGE_APP="$VAL_WORK/garbage/Folio.app"
mkdir -p "$VAL_GARBAGE_APP/Contents"
printf 'this is not a plist\n' > "$VAL_GARBAGE_APP/Contents/Info.plist"
check_validate_reject "garbage Info.plist with real readers" "$VAL_GARBAGE_APP"
VAL_SAVED_PLISTBUDDY_BIN="${FOLIO_PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
VAL_SAVED_PLUTIL_BIN="${FOLIO_PLUTIL_BIN:-/usr/bin/plutil}"
FOLIO_PLISTBUDDY_BIN="$VAL_BIN/plistbuddy-mock"
check_validate_ok "FOLIO_PLISTBUDDY_BIN override verifies bundle fields" "$VAL_GARBAGE_APP"
FOLIO_PLISTBUDDY_BIN="$VAL_SAVED_PLISTBUDDY_BIN"
FOLIO_PLUTIL_BIN="$VAL_BIN/plutil-mock"
check_validate_ok "FOLIO_PLUTIL_BIN override verifies bundle fields" "$VAL_GARBAGE_APP"
FOLIO_PLUTIL_BIN="$VAL_SAVED_PLUTIL_BIN"
# An explicitly failing reader override must cause rejection (no silent fallback to real tools).
FOLIO_PLISTBUDDY_BIN="/usr/bin/false"
check_validate_reject "explicitly failing FOLIO_PLISTBUDDY_BIN" "$VAL_VALID_BUNDLE"
FOLIO_PLISTBUDDY_BIN="$VAL_SAVED_PLISTBUDDY_BIN"
FOLIO_PLUTIL_BIN="/usr/bin/false"
check_validate_reject "explicitly failing FOLIO_PLUTIL_BIN" "$VAL_VALID_BUNDLE"
FOLIO_PLUTIL_BIN="$VAL_SAVED_PLUTIL_BIN"

VAL_REPO_BASELINE="$(snapshot_dir "$VAL_REPO")"
VAL_BUILD_SWIFT_MARKER="$TEST_TMP/val-build-swift.marker"
VAL_PKG_BUILDAPP_MARKER="$TEST_TMP/val-pkg-buildapp.marker"

val_build_rejects() {
  local label="$1"
  local target="$2"
  local snap_dir="${3:-}"
  local baseline="${4:-}"
  local out="$TEST_TMP/val-build-$1.out"
  : > "$VAL_BUILD_SWIFT_MARKER"
  if env PATH="$VAL_SAFE_BIN:$PATH" VAL_GUARD_REPO="$VAL_REPO" \
      FOLIO_APP_BUNDLE_PATH="$target" FOLIO_SIGN_IDENTITY="-" \
      FOLIO_SWIFT_BIN="$VAL_BIN/swift" MOCK_SWIFT_MARKER="$VAL_BUILD_SWIFT_MARKER" \
      MOCK_SWIFT_BIN_DIR="$VAL_SWIFT_BIN_DIR" FOLIO_SKIP_LSREGISTER=1 \
      bash "$VAL_REPO/scripts/build-app.sh" debug > "$out" 2>&1; then
    fail "build-app rejects $label: unexpectedly exited 0"
    return
  fi
  pass "build-app rejects $label: exits nonzero"
  if [[ ! -s "$VAL_BUILD_SWIFT_MARKER" ]]; then
    pass "build-app rejects $label: failed before compile/swift invocation"
  else
    fail "build-app rejects $label: swift was invoked before validation"
  fi
  if /usr/bin/grep -Fq "FOLIO_APP_BUNDLE_PATH" "$out" \
     && /usr/bin/grep -Fq "refusing" "$out" \
     && ! /usr/bin/grep -Fq "SAFETY-GUARD" "$out"; then
    pass "build-app rejects $label: validation error prevented any destructive rm"
  else
    fail "build-app rejects $label: unexpected output: $(cat "$out")"
  fi
  if [[ ! -e "$VAL_REPO/build" ]]; then
    pass "build-app rejects $label: no build/ created"
  else
    fail "build-app rejects $label: build/ was created"
  fi
  if [[ -n "$snap_dir" && -n "$baseline" ]]; then
    check_eq "$baseline" "$(snapshot_dir "$snap_dir")" "build-app rejects $label: target preserved byte-identical (no rm -rf)"
  fi
}

val_package_rejects() {
  local label="$1"
  local target="$2"
  local snap_dir="${3:-}"
  local baseline="${4:-}"
  local out="$TEST_TMP/val-pkg-$1.out"
  : > "$VAL_PKG_BUILDAPP_MARKER"
  if env PATH="$VAL_SAFE_BIN:$PATH" VAL_GUARD_REPO="$VAL_REPO" \
      FOLIO_APP_BUNDLE_PATH="$target" \
      FOLIO_BUILD_APP_BIN="$VAL_BIN/build-app-marker" \
      MOCK_BUILD_APP_MARKER="$VAL_PKG_BUILDAPP_MARKER" \
      FOLIO_ARCH=arm64 \
      bash "$VAL_REPO/scripts/package-release.sh" --ad-hoc 9.9.9 > "$out" 2>&1; then
    fail "package-release rejects $label: unexpectedly exited 0"
    return
  fi
  pass "package-release rejects $label: exits nonzero"
  if [[ ! -s "$VAL_PKG_BUILDAPP_MARKER" ]]; then
    pass "package-release rejects $label: failed before build-app invocation"
  else
    fail "package-release rejects $label: build-app was invoked before validation"
  fi
  if /usr/bin/grep -Fq "FOLIO_APP_BUNDLE_PATH" "$out" \
     && /usr/bin/grep -Fq "refusing" "$out" \
     && ! /usr/bin/grep -Fq "SAFETY-GUARD" "$out"; then
    pass "package-release rejects $label: validation error prevents any destructive rm"
  else
    fail "package-release rejects $label: unexpected output: $(cat "$out")"
  fi
  if [[ ! -e "$VAL_REPO/dist" && ! -e "$VAL_REPO/build" ]]; then
    pass "package-release rejects $label: no dist/ or build/ created"
  else
    fail "package-release rejects $label: dist/ or build/ was created"
  fi
  if [[ -n "$snap_dir" && -n "$baseline" ]]; then
    check_eq "$baseline" "$(snapshot_dir "$snap_dir")" "package-release rejects $label: target preserved byte-identical (no rm -rf)"
  fi
}

# Scenario 1: existing ordinary non-empty directory with sentinel.
VAL_ORD_BASE="$(snapshot_dir "$VAL_ORDINARY")"
val_build_rejects "ordinary-dir" "$VAL_ORDINARY" "$VAL_ORDINARY" "$VAL_ORD_BASE"
val_package_rejects "ordinary-dir" "$VAL_ORDINARY" "$VAL_ORDINARY" "$VAL_ORD_BASE"
check_file_equals "keep-ordinary" "$VAL_ORDINARY/sentinel.txt" "ordinary-dir: sentinel intact"

# Scenario 2: empty ordinary dir, empty .app dir, Fake.app, OtherApp.app, WrongExec.app.
VAL_EMPTY_ORD_BASE="$(snapshot_dir "$VAL_EMPTY_ORDINARY")"
val_build_rejects "empty-dir" "$VAL_EMPTY_ORDINARY" "$VAL_EMPTY_ORDINARY" "$VAL_EMPTY_ORD_BASE"
val_package_rejects "empty-dir" "$VAL_EMPTY_ORDINARY" "$VAL_EMPTY_ORDINARY" "$VAL_EMPTY_ORD_BASE"
VAL_EMPTY_APP_BASE="$(snapshot_dir "$VAL_EMPTY_APP")"
val_build_rejects "empty-app" "$VAL_EMPTY_APP" "$VAL_EMPTY_APP" "$VAL_EMPTY_APP_BASE"
val_package_rejects "empty-app" "$VAL_EMPTY_APP" "$VAL_EMPTY_APP" "$VAL_EMPTY_APP_BASE"
VAL_FAKE_BASE="$(snapshot_dir "$VAL_FAKE_APP")"
val_build_rejects "fake-app" "$VAL_FAKE_APP" "$VAL_FAKE_APP" "$VAL_FAKE_BASE"
val_package_rejects "fake-app" "$VAL_FAKE_APP" "$VAL_FAKE_APP" "$VAL_FAKE_BASE"
VAL_OTHER_PLIST="$(cat "$VAL_OTHER_APP/Contents/Info.plist")"
VAL_OTHER_BASE="$(snapshot_dir "$VAL_OTHER_APP")"
val_build_rejects "other-app" "$VAL_OTHER_APP" "$VAL_OTHER_APP" "$VAL_OTHER_BASE"
val_package_rejects "other-app" "$VAL_OTHER_APP" "$VAL_OTHER_APP" "$VAL_OTHER_BASE"
check_file_equals "$VAL_OTHER_PLIST" "$VAL_OTHER_APP/Contents/Info.plist" "other-app: Info.plist intact"
check_file_equals "keep-other" "$VAL_OTHER_APP/sentinel.txt" "other-app: sentinel intact"
VAL_WRONG_LIST="$(cat "$VAL_WRONG_EXEC_APP/Contents/Info.plist")"
VAL_WRONG_BASE="$(snapshot_dir "$VAL_WRONG_EXEC_APP")"
val_build_rejects "wrong-exec" "$VAL_WRONG_EXEC_APP" "$VAL_WRONG_EXEC_APP" "$VAL_WRONG_BASE"
val_package_rejects "wrong-exec" "$VAL_WRONG_EXEC_APP" "$VAL_WRONG_EXEC_APP" "$VAL_WRONG_BASE"
check_file_equals "$VAL_WRONG_LIST" "$VAL_WRONG_EXEC_APP/Contents/Info.plist" "wrong-exec: Info.plist intact"
check_file_equals "keep-wrong-exec" "$VAL_WRONG_EXEC_APP/sentinel.txt" "wrong-exec: sentinel intact"

# Scenario 3: regular file named .app, symlinks (to valid bundle / dangling), symlinked plist /
# Contents, `/`, `$HOME`, workspace root and workspace root with trailing slash.
val_build_rejects "regular-file-app" "$VAL_FILE_APP"
val_package_rejects "regular-file-app" "$VAL_FILE_APP"
check_file_equals "regular-file-not-dir" "$VAL_FILE_APP" "regular-file-app: file intact"
VAL_LINK_TARGET_BASE="$(snapshot_dir "$VAL_LINK_TARGET")"
VAL_LINK_TARGET_PLIST="$(cat "$VAL_LINK_TARGET/Contents/Info.plist")"
val_build_rejects "symlink-to-valid" "$VAL_SYMLINK_APP" "$VAL_LINK_TARGET" "$VAL_LINK_TARGET_BASE"
val_package_rejects "symlink-to-valid" "$VAL_SYMLINK_APP" "$VAL_LINK_TARGET" "$VAL_LINK_TARGET_BASE"
if [[ -L "$VAL_SYMLINK_APP" ]]; then
  pass "symlink-to-valid: symlink itself not deleted"
else
  fail "symlink-to-valid: symlink was deleted"
fi
check_file_equals "$VAL_LINK_TARGET_PLIST" "$VAL_LINK_TARGET/Contents/Info.plist" "symlink-to-valid: target Info.plist intact"
val_build_rejects "dangling-symlink" "$VAL_DANGLING_APP"
val_package_rejects "dangling-symlink" "$VAL_DANGLING_APP"
if [[ -L "$VAL_DANGLING_APP" ]]; then
  pass "dangling-symlink: symlink itself not deleted"
else
  fail "dangling-symlink: symlink was deleted"
fi
val_build_rejects "symlink-plist" "$VAL_LINK_PLIST_APP" "$VAL_LINK_PLIST_APP" "$VALID_LINK_PLIST_BASELINE"
val_package_rejects "symlink-plist" "$VAL_LINK_PLIST_APP" "$VAL_LINK_PLIST_APP" "$VALID_LINK_PLIST_BASELINE"
val_build_rejects "symlink-contents" "$VAL_LINK_CONTENTS_APP"
val_package_rejects "symlink-contents" "$VAL_LINK_CONTENTS_APP"
if [[ -L "$VAL_LINK_CONTENTS_APP/Contents" ]]; then
  pass "symlink-contents: Contents symlink not deleted"
else
  fail "symlink-contents: Contents symlink was deleted"
fi
val_build_rejects "filesystem-root" "/" "$VAL_REPO" "$VAL_REPO_BASELINE"
val_package_rejects "filesystem-root" "/" "$VAL_REPO" "$VAL_REPO_BASELINE"
if [[ -d "/" ]]; then
  pass "filesystem-root: / still exists"
else
  fail "filesystem-root: / missing"
fi
if [[ -n "${HOME:-}" ]]; then
  val_build_rejects "home" "$HOME" "$VAL_REPO" "$VAL_REPO_BASELINE"
  val_package_rejects "home" "$HOME" "$VAL_REPO" "$VAL_REPO_BASELINE"
  val_build_rejects "home-trailing" "$HOME/" "$VAL_REPO" "$VAL_REPO_BASELINE"
  val_package_rejects "home-trailing" "$HOME/" "$VAL_REPO" "$VAL_REPO_BASELINE"
  if [[ -d "$HOME" ]]; then
    pass "home: HOME directory still exists"
  else
    fail "home: HOME directory missing"
  fi
fi
val_build_rejects "workspace-root" "$VAL_REPO" "$VAL_REPO" "$VAL_REPO_BASELINE"
val_package_rejects "workspace-root" "$VAL_REPO" "$VAL_REPO" "$VAL_REPO_BASELINE"
val_build_rejects "workspace-root-trailing" "$VAL_REPO/" "$VAL_REPO" "$VAL_REPO_BASELINE"
val_package_rejects "workspace-root-trailing" "$VAL_REPO/" "$VAL_REPO" "$VAL_REPO_BASELINE"
check_eq "$VAL_REPO_BASELINE" "$(snapshot_dir "$VAL_REPO")" "all rejected script runs: fake workspace/repo untouched"

# --- Allowed build-app cases (mock Swift/iconutil/codesign/xattr toolchain) -------------------
VAL_BUILD_OK_OUT="$TEST_TMP/val-build-ok.out"

# (a) Existing verified Folio.app bundle (path with spaces) is allowed and recreated.
VAL_OK_EXISTING="$VAL_WORK/space dir/existing/Folio.app"
make_app_bundle "$VAL_OK_EXISTING" "com.folio.filemanager" "Folio"
printf 'old-sentinel\n' > "$VAL_OK_EXISTING/Contents/Resources/old-sentinel.txt"
: > "$VAL_BUILD_SWIFT_MARKER"
if env PATH="$VAL_SAFE_BIN:$PATH" VAL_GUARD_REPO="$VAL_REPO" \
    FOLIO_APP_BUNDLE_PATH="$VAL_OK_EXISTING" FOLIO_SIGN_IDENTITY="-" \
    FOLIO_SWIFT_BIN="$VAL_BIN/swift" MOCK_SWIFT_MARKER="$VAL_BUILD_SWIFT_MARKER" \
    MOCK_SWIFT_BIN_DIR="$VAL_SWIFT_BIN_DIR" \
    FOLIO_ICONUTIL_BIN="$VAL_BIN/iconutil" FOLIO_CODESIGN_BIN="$VAL_BIN/codesign" \
    FOLIO_XATTR_BIN="$VAL_BIN/xattr" FOLIO_SKIP_LSREGISTER=1 \
    bash "$VAL_REPO/scripts/build-app.sh" debug > "$VAL_BUILD_OK_OUT" 2>&1; then
  VAL_OK_RC=0
else
  VAL_OK_RC=$?
fi
if [[ "$VAL_OK_RC" -eq 0 ]]; then
  pass "build-app allows existing verified Folio.app bundle (recreated)"
else
  fail "build-app rejected existing verified Folio.app bundle (rc=$VAL_OK_RC): $(cat "$VAL_BUILD_OK_OUT")"
fi
if [[ -s "$VAL_BUILD_SWIFT_MARKER" ]]; then pass "build-app valid-existing: compile step ran"; else fail "build-app valid-existing: compile step did not run"; fi
if [[ -f "$VAL_OK_EXISTING/Contents/Info.plist" ]] && /usr/bin/grep -Fq "<string>com.folio.filemanager</string>" "$VAL_OK_EXISTING/Contents/Info.plist"; then
  pass "build-app valid-existing: fresh Info.plist generated with Folio bundle id"
else
  fail "build-app valid-existing: Info.plist missing or unexpected"
fi
if [[ -f "$VAL_OK_EXISTING/Contents/Resources/AppIcon.icns" ]]; then
  pass "build-app valid-existing: bundle recreated (AppIcon.icns present)"
else
  fail "build-app valid-existing: AppIcon.icns missing"
fi
if [[ ! -e "$VAL_OK_EXISTING/Contents/Resources/old-sentinel.txt" ]]; then
  pass "build-app valid-existing: genuine Folio bundle was replaced by the new build"
else
  fail "build-app valid-existing: old bundle contents unexpectedly preserved"
fi

# (b) Nonexistent nested Folio.app path (with spaces) is allowed and created.
VAL_OK_NEW="$VAL_WORK/space dir/new/Nested/Folio.app"
rm -rf "$VAL_WORK/space dir/new"
: > "$VAL_BUILD_SWIFT_MARKER"
if env PATH="$VAL_SAFE_BIN:$PATH" VAL_GUARD_REPO="$VAL_REPO" \
    FOLIO_APP_BUNDLE_PATH="$VAL_OK_NEW" FOLIO_SIGN_IDENTITY="-" \
    FOLIO_SWIFT_BIN="$VAL_BIN/swift" MOCK_SWIFT_MARKER="$VAL_BUILD_SWIFT_MARKER" \
    MOCK_SWIFT_BIN_DIR="$VAL_SWIFT_BIN_DIR" \
    FOLIO_ICONUTIL_BIN="$VAL_BIN/iconutil" FOLIO_CODESIGN_BIN="$VAL_BIN/codesign" \
    FOLIO_XATTR_BIN="$VAL_BIN/xattr" FOLIO_SKIP_LSREGISTER=1 \
    bash "$VAL_REPO/scripts/build-app.sh" debug > "$VAL_BUILD_OK_OUT" 2>&1; then
  VAL_NEW_RC=0
else
  VAL_NEW_RC=$?
fi
if [[ "$VAL_NEW_RC" -eq 0 ]]; then
  pass "build-app allows nonexistent nested Folio.app path"
else
  fail "build-app rejected nonexistent nested Folio.app path (rc=$VAL_NEW_RC): $(cat "$VAL_BUILD_OK_OUT")"
fi
if [[ -f "$VAL_OK_NEW/Contents/Info.plist" && -f "$VAL_OK_NEW/Contents/Resources/AppIcon.icns" ]]; then
  pass "build-app nonexistent: nested bundle created with Info.plist + AppIcon.icns"
else
  fail "build-app nonexistent: bundle not created correctly at $VAL_OK_NEW"
fi

# (c) Default omitted FOLIO_APP_BUNDLE_PATH still builds to build/Folio.app (manual behavior).
rm -rf "$VAL_REPO/build"
unset FOLIO_APP_BUNDLE_PATH
: > "$VAL_BUILD_SWIFT_MARKER"
if env PATH="$VAL_SAFE_BIN:$PATH" VAL_GUARD_REPO="$VAL_REPO" \
    FOLIO_SIGN_IDENTITY="-" \
    FOLIO_SWIFT_BIN="$VAL_BIN/swift" MOCK_SWIFT_MARKER="$VAL_BUILD_SWIFT_MARKER" \
    MOCK_SWIFT_BIN_DIR="$VAL_SWIFT_BIN_DIR" \
    FOLIO_ICONUTIL_BIN="$VAL_BIN/iconutil" FOLIO_CODESIGN_BIN="$VAL_BIN/codesign" \
    FOLIO_XATTR_BIN="$VAL_BIN/xattr" FOLIO_SKIP_LSREGISTER=1 \
    bash "$VAL_REPO/scripts/build-app.sh" debug > "$VAL_BUILD_OK_OUT" 2>&1; then
  VAL_DEF_RC=0
else
  VAL_DEF_RC=$?
fi
if [[ "$VAL_DEF_RC" -eq 0 ]]; then
  pass "build-app default omitted FOLIO_APP_BUNDLE_PATH: exits 0"
else
  fail "build-app default omitted FOLIO_APP_BUNDLE_PATH: rc=$VAL_DEF_RC ($(cat "$VAL_BUILD_OK_OUT"))"
fi
if [[ -f "$VAL_REPO/build/Folio.app/Contents/Info.plist" ]]; then
  pass "build-app default omitted: bundle built at default build/Folio.app"
else
  fail "build-app default omitted: default build/Folio.app missing"
fi
rm -rf "$VAL_REPO/build"

# (d) Defensive second validation immediately before `rm -rf`: a non-Folio directory that appears
#     at the target during compilation must be rejected without deletion.
VAL_POLLUTE_APP="$VAL_WORK/pollute/Folio.app"
rm -rf "$VAL_WORK/pollute"
: > "$VAL_BUILD_SWIFT_MARKER"
VAL_POLLUTE_OUT="$TEST_TMP/val-pollute.out"
if env PATH="$VAL_SAFE_BIN:$PATH" VAL_GUARD_REPO="$VAL_REPO" \
    FOLIO_APP_BUNDLE_PATH="$VAL_POLLUTE_APP" FOLIO_SIGN_IDENTITY="-" \
    FOLIO_SWIFT_BIN="$VAL_BIN/swift" MOCK_SWIFT_MARKER="$VAL_BUILD_SWIFT_MARKER" \
    MOCK_SWIFT_BIN_DIR="$VAL_SWIFT_BIN_DIR" MOCK_SWIFT_POLLUTE_APP_BUNDLE=1 \
    FOLIO_ICONUTIL_BIN="$VAL_BIN/iconutil" FOLIO_CODESIGN_BIN="$VAL_BIN/codesign" \
    FOLIO_XATTR_BIN="$VAL_BIN/xattr" FOLIO_SKIP_LSREGISTER=1 \
    bash "$VAL_REPO/scripts/build-app.sh" debug > "$VAL_POLLUTE_OUT" 2>&1; then
  VAL_POLLUTE_RC=0
else
  VAL_POLLUTE_RC=$?
fi
if [[ "$VAL_POLLUTE_RC" -ne 0 ]]; then
  pass "build-app defensive re-check: rejects non-Folio dir created during compile"
else
  fail "build-app defensive re-check: unexpectedly exited 0"
fi
if [[ -s "$VAL_BUILD_SWIFT_MARKER" ]]; then
  pass "build-app defensive re-check: first validation passed and compile ran"
else
  fail "build-app defensive re-check: compile did not run (first validation should have allowed nonexistent target)"
fi
check_file_equals "polluted-during-build" "$VAL_POLLUTE_APP/sentinel.txt" "build-app defensive re-check: post-compile sentinel preserved (no rm -rf)"
if /usr/bin/grep -Fq "not a verified Folio app bundle" "$VAL_POLLUTE_OUT" \
   && /usr/bin/grep -Fq "FOLIO_APP_BUNDLE_PATH" "$VAL_POLLUTE_OUT" \
   && ! /usr/bin/grep -Fq "SAFETY-GUARD" "$VAL_POLLUTE_OUT"; then
  pass "build-app defensive re-check: second validation error is clear and no rm ran"
else
  fail "build-app defensive re-check: unexpected output: $(cat "$VAL_POLLUTE_OUT")"
fi
if [[ ! -e "$VAL_POLLUTE_APP/Contents" ]]; then
  pass "build-app defensive re-check: half-built Contents/ was not created"
else
  fail "build-app defensive re-check: Contents/ unexpectedly created"
fi

# --- Allowed package-release cases with mock build-app (reads FOLIO_APP_BUNDLE_PATH) ----------
E2E_VALID_REPO="$TEST_TMP/val-e2e-repo"
setup_e2e_repo "$E2E_VALID_REPO"
E2E_VALID_BUNDLE="$E2E_VALID_REPO/custom/Existing/Folio.app"
make_app_bundle "$E2E_VALID_BUNDLE" "com.folio.filemanager" "Folio"
E2E_FOLIO_APP_BUNDLE_PATH="$E2E_VALID_BUNDLE"
run_e2e_release "val-existing-bundle" "$E2E_VALID_REPO" --no-notarize 9.9.9
unset E2E_FOLIO_APP_BUNDLE_PATH
if [[ "$LAST_RC" -eq 0 ]]; then
  pass "package-release allows existing verified Folio.app bundle"
else
  fail "package-release rejected existing verified Folio.app bundle (rc=$LAST_RC): $(cat "$LAST_OUT_FILE")"
fi
check_contains "Release artifacts ready" "$(cat "$LAST_OUT_FILE")" "package-release valid-existing: release flow completed"
if [[ -f "$E2E_VALID_BUNDLE/Contents/Info.plist" && -f "$E2E_VALID_REPO/dist/v9.9.9/$ARM64_DMG" ]]; then
  pass "package-release valid-existing: bundle rebuilt and artifacts produced"
else
  fail "package-release valid-existing: expected bundle/artifacts missing"
fi

E2E_NEW_BUNDLE="$E2E_VALID_REPO/custom/new/Nested/Folio.app"
rm -rf "$E2E_VALID_REPO/custom/new"
E2E_FOLIO_APP_BUNDLE_PATH="$E2E_NEW_BUNDLE"
run_e2e_release "val-new-bundle" "$E2E_VALID_REPO" --no-notarize 9.9.9
unset E2E_FOLIO_APP_BUNDLE_PATH
if [[ "$LAST_RC" -eq 0 ]]; then
  pass "package-release allows nonexistent nested Folio.app path"
else
  fail "package-release rejected nonexistent nested Folio.app path (rc=$LAST_RC): $(cat "$LAST_OUT_FILE")"
fi
check_contains "Release artifacts ready" "$(cat "$LAST_OUT_FILE")" "package-release new-path: release flow completed"
if [[ -f "$E2E_NEW_BUNDLE/Contents/Info.plist" && -f "$E2E_VALID_REPO/dist/v9.9.9/$ARM64_DMG" ]]; then
  pass "package-release new-path: nested bundle created and artifacts produced"
else
  fail "package-release new-path: expected bundle/artifacts missing"
fi
rm -rf "$E2E_VALID_REPO/custom"

# ---------------------------------------------------------------------------
# 4. Syntax checks and executable bits
# ---------------------------------------------------------------------------
for script in \
  "$ROOT_DIR/scripts/package-release.sh" \
  "$ROOT_DIR/scripts/check-signing.sh" \
  "$ROOT_DIR/scripts/build-app.sh" \
  "$ROOT_DIR/scripts/lib/signing.sh" \
  "$ROOT_DIR/scripts/lib/release-artifacts.sh" \
  "$ROOT_DIR/scripts/tests/test-release-artifacts.sh"; do
  if bash -n "$script" 2>/dev/null; then
    pass "bash -n passes: ${script#"$ROOT_DIR"/}"
  else
    fail "bash -n failed: ${script#"$ROOT_DIR"/}"
  fi
done
for script in \
  "$ROOT_DIR/scripts/package-release.sh" \
  "$ROOT_DIR/scripts/check-signing.sh" \
  "$ROOT_DIR/scripts/build-app.sh" \
  "$ROOT_DIR/scripts/tests/test-release-artifacts.sh"; do
  if [[ -x "$script" ]]; then
    pass "executable bit kept: ${script#"$ROOT_DIR"/}"
  else
    fail "executable bit missing: ${script#"$ROOT_DIR"/}"
  fi
done

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
exit 0
