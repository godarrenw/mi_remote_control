#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORCA_BIN="${ORCA_BIN:-/Applications/Orca.app/Contents/Resources/bin/orca}"

if [[ ! -x "$ORCA_BIN" ]]; then
  if command -v orca >/dev/null 2>&1; then
    ORCA_BIN="$(command -v orca)"
  else
    echo "Error: orca CLI not found at $ORCA_BIN or in PATH." >&2
    exit 1
  fi
fi

echo "==> Validating plugin at $SCRIPT_DIR"
# Exit code 3 means valid manifest/plugin that requires --approve to load.
set +e
"$ORCA_BIN" plugin validate "$SCRIPT_DIR"
VALIDATE_RC=$?
set -e

if [[ $VALIDATE_RC -ne 0 && $VALIDATE_RC -ne 3 ]]; then
  echo "Validation failed with exit code $VALIDATE_RC" >&2
  exit "$VALIDATE_RC"
fi

echo "==> Running plugin unit tests"
"$ORCA_BIN" plugin test "$SCRIPT_DIR"

echo "==> Inspecting plugin & approval fingerprint"
"$ORCA_BIN" plugin inspect "$SCRIPT_DIR"

echo ""
echo "Next steps to load & approve in Orca:"
echo "  1. Enable plugins on the Orca host (if not already enabled):"
echo "     $ORCA_BIN plugin system on"
echo "  2. Install or dev-load with approval:"
echo "     # For development:"
echo "     $ORCA_BIN plugin dev load \"$SCRIPT_DIR\" --approve <fingerprint>"
echo "     # Or install permanently from folder:"
echo "     $ORCA_BIN plugin install \"$SCRIPT_DIR\" --approve <fingerprint>"
echo "     $ORCA_BIN plugin enable local.miremote-bridge --approve <fingerprint>"
