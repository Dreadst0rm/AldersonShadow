#!/usr/bin/env bash
# Shared settings for the Alderson one-time WSL package.
# Sourced by the other scripts. Not meant to be run directly.

# Install location inside WSL. Override with ALDERSON_HOME if needed.
ALDERSON_HOME="${ALDERSON_HOME:-$HOME/alderson-shadow}"

# Localhost only. The sidecar has no authentication, so these scripts refuse any other bind address.
ALDERSON_HOST="127.0.0.1"
ALDERSON_PORT="${ALDERSON_PORT:-8080}"

ALDERSON_MARKER=".alderson-shadow-install"
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "ERROR: $*" >&2; exit 1; }

require_linux() {
  [ "$(uname -s)" = "Linux" ] || die "Run this inside WSL (Linux), not from Windows."
}
