#!/usr/bin/env bash
# Remove symlinks created by install.sh.
set -euo pipefail

bin_dir="$HOME/.local/bin"

[[ -L "$bin_dir/agent-sessions" ]] && rm -v "$bin_dir/agent-sessions" || true

echo "Uninstalled."
