#!/usr/bin/env bash
# Install Alderson (Python ONNX runtime) into a private directory inside WSL.
# This public repository does not ship ONNX weights or vendored runtime source;
# setup downloads them from upstream (internet required).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require_linux

RUNTIME_REF="${ALDERSON_RUNTIME_REF:-main}"
RUNTIME_REPO="${ALDERSON_RUNTIME_REPO:-https://github.com/divergentlabsxyz/alderson}"
HF_MODEL="${ALDERSON_HF_MODEL:-divergentlabs/alderson}"

echo "Alderson one-time install"
echo "  install dir : $ALDERSON_HOME"
echo "  bind        : $ALDERSON_HOST:$ALDERSON_PORT (localhost only)"
echo "  mode        : shadow (score and log decisions; never blocks traffic)"
echo "  runtime ref : $RUNTIME_REF ($RUNTIME_REPO)"

if [ -e "$ALDERSON_HOME" ] && [ ! -f "$ALDERSON_HOME/$ALDERSON_MARKER" ]; then
  die "$ALDERSON_HOME exists and was not created by this package. Pick another ALDERSON_HOME."
fi

command -v python3 >/dev/null || die "python3 not found. In Ubuntu WSL: sudo apt-get install -y python3 python3-venv curl"
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' \
  || die "Python 3.11 or newer is required (found $(python3 --version))."

if ! command -v uv >/dev/null; then
  if [ -x "$HOME/.local/bin/uv" ]; then
    export PATH="$HOME/.local/bin:$PATH"
  else
    echo "uv not found. Installing uv for this user from https://astral.sh/uv/install.sh"
    command -v curl >/dev/null || die "curl not found. In Ubuntu WSL: sudo apt-get install -y curl"
    curl -LsSf https://astral.sh/uv/install.sh | sh
    export PATH="$HOME/.local/bin:$PATH"
    command -v uv >/dev/null || die "uv install failed."
  fi
fi

mkdir -p "$ALDERSON_HOME"/{src,models,logs,run,decisions,input}
touch "$ALDERSON_HOME/$ALDERSON_MARKER"

echo "Fetching runtime from GitHub (ref $RUNTIME_REF)"
command -v git >/dev/null || die "git not found. In Ubuntu WSL: sudo apt-get install -y git"
rm -rf "$ALDERSON_HOME/src/alderson"
git clone "$RUNTIME_REPO" "$ALDERSON_HOME/src/alderson"
git -C "$ALDERSON_HOME/src/alderson" checkout --quiet "$RUNTIME_REF"

echo "Downloading ONNX bundle from Hugging Face ($HF_MODEL)"
if command -v hf >/dev/null; then
  hf download "$HF_MODEL" --include "onnx/*" --local-dir "$ALDERSON_HOME/models/alderson"
else
  uvx --from huggingface-hub hf download "$HF_MODEL" --include "onnx/*" --local-dir "$ALDERSON_HOME/models/alderson"
fi

echo "Verifying ONNX bundle SHA-256 checksums from manifest.json"
( cd "$ALDERSON_HOME/models/alderson/onnx" && python3 - <<'PY'
import hashlib, json, sys
m = json.load(open("manifest.json"))
bad = False
for name, want in m["sha256"].items():
    got = hashlib.sha256(open(name, "rb").read()).hexdigest()
    ok = got == want
    bad |= not ok
    print(f"  {name}: {'OK' if ok else 'MISMATCH'}")
sys.exit(1 if bad else 0)
PY
) || die "Checksum verification failed. Do not start the sidecar."

echo "Creating uv virtual environment and installing the Python runtime"
cd "$ALDERSON_HOME"
uv venv --python python3 "$ALDERSON_HOME/.venv"
uv pip install --python "$ALDERSON_HOME/.venv/bin/python" "$ALDERSON_HOME/src/alderson/python"

# Copy helper scripts so they keep working if the package folder is removed.
mkdir -p "$ALDERSON_HOME/bin"
cp "$PKG_DIR"/wsl/*.sh "$ALDERSON_HOME/bin/"
cp "$PKG_DIR"/wsl/hooks-shadow.json "$ALDERSON_HOME/hooks-shadow.json"
if [ -d "$PKG_DIR/samples" ]; then
  cp -r "$PKG_DIR/samples/." "$ALDERSON_HOME/input/"
fi
chmod +x "$ALDERSON_HOME"/bin/*.sh

echo
echo "Install finished."
echo "Next:"
echo "  $ALDERSON_HOME/bin/start.sh"
echo "  $ALDERSON_HOME/bin/healthcheck.sh"
echo "  $ALDERSON_HOME/bin/score-sample.sh"
echo "  $ALDERSON_HOME/bin/score-file.sh <telemetry file you supply>"