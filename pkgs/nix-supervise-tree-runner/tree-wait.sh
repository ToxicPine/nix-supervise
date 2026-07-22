#!/usr/bin/env bash
set -euo pipefail

tree_runtime_directory="${1:?usage: nix-supervise-tree-wait RUNTIME_DIRECTORY [TIMEOUT_MS]}"
timeout_ms="${2:-30000}"
scan_directory="${tree_runtime_directory}/scan"
ready_marker="${tree_runtime_directory}/scan-ready"

if [[ ! "${timeout_ms}" =~ ^[0-9]+$ ]]; then
  echo "nix-supervise-tree-wait: timeout must be milliseconds" >&2
  exit 2
fi

attempts=$((timeout_ms / 50 + 1))
for ((_attempt = 0; _attempt < attempts; _attempt++)); do
  if [[ -f "${ready_marker}" ]] && s6-svscanctl -a "${scan_directory}" >/dev/null 2>&1; then
    exit 0
  fi
  sleep 0.05
done

echo "nix-supervise-tree-wait: scan did not become ready: ${scan_directory}" >&2
exit 3
