#!/usr/bin/env bash
set -euo pipefail

# Formats Swift sources in-place using the Swift toolchain's built-in swift-format.
#
# Usage:
#   ./scripts/format.sh [paths...]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  sed -n '4,7p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

if ! swift format --version >/dev/null 2>&1; then
  echo "error: 'swift format' is not available in the active Swift toolchain (requires Swift 6+)." >&2
  exit 1
fi

cd "$REPO_ROOT"

if [[ $# -gt 0 ]]; then
  swift format -i -r -p "$@"
else
  swift format -i -r -p Sources Tests Package.swift
fi
