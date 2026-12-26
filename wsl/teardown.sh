#!/usr/bin/env bash
# One-time-use teardown: stop the sidecar and delete the install directory inside WSL.
# Keeps a copy of the decision logs unless --no-keep-results is given.
# Usage: teardown.sh [--yes] [--no-keep-results] [--keep-dir DIR]
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require_linux

YES=0; KEEP=1; KEEP_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=1 ;;
    --no-keep-results) KEEP=0 ;;
    --keep-dir) KEEP_DIR="${2:-}"; shift ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

[ -d "$ALDERSON_HOME" ] || { echo "Nothing to remove: $ALDERSON_HOME does not exist."; exit 0; }
[ -f "$ALDERSON_HOME/$ALDERSON_MARKER" ] || die "$ALDERSON_HOME has no $ALDERSON_MARKER marker; refusing to delete it."
case "$(realpath "$ALDERSON_HOME")" in
  /|"$HOME"|"") die "Refusing to delete $ALDERSON_HOME." ;;
esac

if [ "$YES" != "1" ]; then
  read -r -p "Delete $ALDERSON_HOME ? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { echo "Cancelled."; exit 0; }
fi

"$(dirname "${BASH_SOURCE[0]}")/stop.sh" || true

if [ "$KEEP" = "1" ] && [ -d "$ALDERSON_HOME/decisions" ]; then
  KEEP_DIR="${KEEP_DIR:-$HOME/alderson-shadow-results-$(date +%Y%m%d-%H%M%S)}"
  mkdir -p "$KEEP_DIR"
  cp -r "$ALDERSON_HOME/decisions/." "$KEEP_DIR/" 2>/dev/null || true
  [ -f "$ALDERSON_HOME/logs/sidecar.log" ] && cp "$ALDERSON_HOME/logs/sidecar.log" "$KEEP_DIR/" || true
  echo "Saved decision logs to $KEEP_DIR"
fi

TARGET="$(realpath "$ALDERSON_HOME")"
cd "$HOME"
rm -rf -- "$TARGET"
echo "Removed $TARGET"
echo "If this ran in a dedicated WSL distro, remove the distro from Windows PowerShell with:"
echo "  .\\windows\\Remove-AldersonWslDistro.ps1"
