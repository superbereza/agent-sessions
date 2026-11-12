#!/usr/bin/env bash
# Put the `agent-sessions` CLI on your shell PATH (~/.local/bin). The skill is
# delivered by the plugin/marketplace (or your agent's manifest), so this does
# NOT symlink it.
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

bin_dir="$HOME/.local/bin"

chmod +x "$repo_dir/bin/agent-sessions"

mkdir -p "$bin_dir"

ln -sfn "$repo_dir/bin/agent-sessions"              "$bin_dir/agent-sessions"

echo "Installed: $bin_dir/agent-sessions"
echo
echo "Verify with: agent-sessions --help"
