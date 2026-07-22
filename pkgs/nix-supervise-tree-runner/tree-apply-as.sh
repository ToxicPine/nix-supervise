#!/usr/bin/env bash
set -euo pipefail

tree_owner="${1:?usage: nix-supervise-tree-apply-as OWNER RUNTIME_DIRECTORY COMMAND [ARG ...]}"
tree_runtime_directory="${2:?usage: nix-supervise-tree-apply-as OWNER RUNTIME_DIRECTORY COMMAND [ARG ...]}"
shift 2
if (($# == 0)); then
  echo "nix-supervise-tree-apply-as: missing apply command" >&2
  exit 2
fi

nix-supervise-tree-wait "${tree_runtime_directory}" "${NIX_SUPERVISE_START_TIMEOUT_MS:-30000}"

current_uid="$(id -u)"
owner_uid="$(id -u -- "${tree_owner}")"
if [[ "${current_uid}" == "0" ]]; then
  exec s6-setuidgid "${tree_owner}" "$@"
elif [[ "${current_uid}" == "${owner_uid}" ]]; then
  exec "$@"
else
  echo "nix-supervise-tree-apply-as: must run as root or ${tree_owner}" >&2
  exit 2
fi
