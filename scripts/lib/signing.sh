#!/usr/bin/env bash
# Sourceable helper library for Folio Developer ID signing & Apple Notarization checks.
#
# Shared by scripts/check-signing.sh, scripts/package-release.sh, and scripts/build-app.sh.
# Every external tool path is overridable so shell/Swift tests can substitute deterministic
# mock binaries; defaults are the real macOS tool paths and real Xcode discovery.
#
# Overridable environment variables:
#   FOLIO_SECURITY_BIN          default: /usr/bin/security
#   FOLIO_XCRUN_BIN             default: /usr/bin/xcrun
#   FOLIO_XCODE_SELECT_BIN      default: /usr/bin/xcode-select
#   FOLIO_NOTARYTOOL_BIN        default: <Xcode developer dir>/usr/bin/notarytool
#   FOLIO_STAPLER_BIN           default: <Xcode developer dir>/usr/bin/stapler
#   FOLIO_XCODE_DEVELOPER_DIR   default: resolved via xcode-select / `xcrun --find notarytool`
#
# Explicit tool overrides are authoritative: when FOLIO_NOTARYTOOL_BIN / FOLIO_STAPLER_BIN
# (or FOLIO_XCODE_DEVELOPER_DIR) are set, the library never falls back to a real Xcode
# installation on the host, which keeps tests hermetic.
#
# This file is meant to be sourced, not executed directly.

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  echo "ERROR: scripts/lib/signing.sh is a helper library and must be sourced, not executed." >&2
  exit 1
fi

FOLIO_SECURITY_BIN="${FOLIO_SECURITY_BIN:-/usr/bin/security}"
FOLIO_XCRUN_BIN="${FOLIO_XCRUN_BIN:-/usr/bin/xcrun}"
FOLIO_XCODE_SELECT_BIN="${FOLIO_XCODE_SELECT_BIN:-/usr/bin/xcode-select}"

# Resolve the Xcode developer directory that provides notarytool/stapler.
# Prints the directory and returns 0 when one can be resolved (or was explicitly configured).
folio_resolve_xcode_developer_dir() {
  if [[ -n "${FOLIO_XCODE_DEVELOPER_DIR:-}" ]]; then
    printf '%s\n' "$FOLIO_XCODE_DEVELOPER_DIR"
    return 0
  fi
  # Tool path overrides are authoritative: do not inspect a real host Xcode install.
  if [[ -n "${FOLIO_NOTARYTOOL_BIN:-}" || -n "${FOLIO_STAPLER_BIN:-}" ]]; then
    return 1
  fi

  local selected=""
  if [[ -n "$FOLIO_XCODE_SELECT_BIN" && -x "$FOLIO_XCODE_SELECT_BIN" ]]; then
    selected="$("$FOLIO_XCODE_SELECT_BIN" -p 2>/dev/null || true)"
    if [[ -n "$selected" && -x "$selected/usr/bin/notarytool" ]]; then
      printf '%s\n' "$selected"
      return 0
    fi
  fi

  local found=""
  if [[ -n "$FOLIO_XCRUN_BIN" && -x "$FOLIO_XCRUN_BIN" ]]; then
    found="$("$FOLIO_XCRUN_BIN" --find notarytool 2>/dev/null || true)"
    case "$found" in
      */usr/bin/notarytool)
        printf '%s\n' "${found%/usr/bin/notarytool}"
        return 0
        ;;
    esac
  fi

  if [[ -x "/Applications/Xcode.app/Contents/Developer/usr/bin/notarytool" ]]; then
    printf '%s\n' "/Applications/Xcode.app/Contents/Developer"
    return 0
  fi
  return 1
}

# Print the notarytool executable path and return 0 only if it actually exists.
folio_probe_notarytool() {
  local dev=""
  if [[ -n "${FOLIO_NOTARYTOOL_BIN:-}" ]]; then
    [[ -x "$FOLIO_NOTARYTOOL_BIN" ]] || return 1
    printf '%s\n' "$FOLIO_NOTARYTOOL_BIN"
    return 0
  fi
  dev="$(folio_resolve_xcode_developer_dir)" || return 1
  [[ -n "$dev" && -x "$dev/usr/bin/notarytool" ]] || return 1
  printf '%s\n' "$dev/usr/bin/notarytool"
  return 0
}

# Print the stapler executable path and return 0 only if it actually exists.
folio_probe_stapler() {
  local dev=""
  if [[ -n "${FOLIO_STAPLER_BIN:-}" ]]; then
    [[ -x "$FOLIO_STAPLER_BIN" ]] || return 1
    printf '%s\n' "$FOLIO_STAPLER_BIN"
    return 0
  fi
  dev="$(folio_resolve_xcode_developer_dir)" || return 1
  [[ -n "$dev" && -x "$dev/usr/bin/stapler" ]] || return 1
  printf '%s\n' "$dev/usr/bin/stapler"
  return 0
}

# Run notarytool through the resolved real/mock binary.
folio_notarytool() {
  local bin=""
  bin="$(folio_probe_notarytool)" || {
    echo "ERROR: notarytool not found (install full Xcode or set FOLIO_NOTARYTOOL_BIN)." >&2
    return 127
  }
  "$bin" "$@"
}

# Run stapler through the resolved real/mock binary.
folio_stapler() {
  local bin=""
  bin="$(folio_probe_stapler)" || {
    echo "ERROR: stapler not found (install full Xcode or set FOLIO_STAPLER_BIN)." >&2
    return 127
  }
  "$bin" "$@"
}

# Raw output of valid code-signing identities (`security find-identity -v -p codesigning`).
folio_security_valid_identities() {
  "$FOLIO_SECURITY_BIN" find-identity -v -p codesigning 2>/dev/null || true
}

# Raw output of all code-signing identities, including invalid/untrusted ones.
folio_security_all_identities() {
  "$FOLIO_SECURITY_BIN" find-identity -p codesigning 2>/dev/null || true
}

# Extract the 40-hex SHA-1 from one `security find-identity` line (empty output otherwise).
folio_identity_line_hash() {
  printf '%s\n' "$1" \
    | /usr/bin/sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*\([0-9A-Fa-f]\{40\}\)[[:space:]]*"[^"]*".*/\1/p'
}

# Extract the quoted common name from one `security find-identity` line.
folio_identity_line_cn() {
  printf '%s\n' "$1" \
    | /usr/bin/sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*[0-9A-Fa-f]\{40\}[[:space:]]*"\([^"]*\)".*/\1/p'
}

# Find the first valid "Developer ID Application" identity, optionally filtered by Team ID.
folio_find_developer_id_identity() {
  local team_id="${1:-${FOLIO_TEAM_ID:-}}"
  local valid_out=""
  valid_out="$(folio_security_valid_identities)"
  if [[ -n "$team_id" ]]; then
    printf '%s\n' "$valid_out" \
      | /usr/bin/sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*[0-9A-Fa-f]\{40\}[[:space:]]*"\(Developer ID Application:[^"]*\)".*/\1/p' \
      | /usr/bin/grep "(${team_id})" \
      | /usr/bin/head -n 1 || true
  else
    printf '%s\n' "$valid_out" \
      | /usr/bin/sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*[0-9A-Fa-f]\{40\}[[:space:]]*"\(Developer ID Application:[^"]*\)".*/\1/p' \
      | /usr/bin/head -n 1 || true
  fi
}

# Verify an explicitly configured FOLIO_SIGN_IDENTITY against the Keychain.
#
# The requested value may be a certificate common name (e.g. "Developer ID Application:
# Name (TEAMID)") or a 40-hex SHA-1 fingerprint. It must be:
#   1. present in `security find-identity -v -p codesigning` (i.e. valid/trusted), and
#   2. a "Developer ID Application" certificate.
#
# Sets globals for callers to format messages:
#   FOLIO_IDENTITY_STATUS  ok | missing | invalid | not-developer-id
#   FOLIO_IDENTITY_CN      matched Keychain common name (when the identity was found)
#   FOLIO_IDENTITY_HASH    matched certificate SHA-1 (when the identity was found)
#
# Returns 0 only when the identity is a valid "Developer ID Application" certificate.
folio_verify_explicit_identity() {
  local requested="${1:-}"
  local valid_out="" all_out="" line="" hash="" cn=""
  local lower_requested=""
  local valid_cn="" valid_hash="" all_cn="" all_hash=""

  FOLIO_IDENTITY_STATUS="missing"
  FOLIO_IDENTITY_CN=""
  FOLIO_IDENTITY_HASH=""

  requested="$(printf '%s' "$requested" | /usr/bin/sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  if [[ -z "$requested" ]]; then
    return 1
  fi
  lower_requested="$(printf '%s' "$requested" | /usr/bin/tr '[:upper:]' '[:lower:]')"

  # 1. Look for the identity among *valid* code-signing identities.
  valid_out="$(folio_security_valid_identities)"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    hash="$(folio_identity_line_hash "$line")"
    [[ -n "$hash" ]] || continue
    cn="$(folio_identity_line_cn "$line")"
    if [[ "$cn" == "$requested" ]]; then
      valid_cn="$cn"
      valid_hash="$hash"
      break
    fi
    if [[ "$(printf '%s' "$hash" | /usr/bin/tr '[:upper:]' '[:lower:]')" == "$lower_requested" ]]; then
      valid_cn="$cn"
      valid_hash="$hash"
      break
    fi
  done <<< "$valid_out"

  if [[ -n "$valid_hash" ]]; then
    FOLIO_IDENTITY_CN="$valid_cn"
    FOLIO_IDENTITY_HASH="$valid_hash"
    case "$valid_cn" in
      "Developer ID Application:"*)
        FOLIO_IDENTITY_STATUS="ok"
        return 0
        ;;
      *)
        FOLIO_IDENTITY_STATUS="not-developer-id"
        return 1
        ;;
    esac
  fi

  # 2. Not valid: distinguish "exists but untrusted/expired" from "not installed at all".
  all_out="$(folio_security_all_identities)"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    hash="$(folio_identity_line_hash "$line")"
    [[ -n "$hash" ]] || continue
    cn="$(folio_identity_line_cn "$line")"
    if [[ "$cn" == "$requested" ]]; then
      all_cn="$cn"
      all_hash="$hash"
      break
    fi
    if [[ "$(printf '%s' "$hash" | /usr/bin/tr '[:upper:]' '[:lower:]')" == "$lower_requested" ]]; then
      all_cn="$cn"
      all_hash="$hash"
      break
    fi
  done <<< "$all_out"

  if [[ -n "$all_hash" ]]; then
    FOLIO_IDENTITY_CN="$all_cn"
    FOLIO_IDENTITY_HASH="$all_hash"
    FOLIO_IDENTITY_STATUS="invalid"
    return 1
  fi

  FOLIO_IDENTITY_STATUS="missing"
  return 1
}
