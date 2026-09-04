#!/usr/bin/env bash
set -euo pipefail

usage="usage: nix-supervise-tree-run [-n NOTIFICATION_FD] user|fixed OWNER RUNTIME_ROOT_OR_DIRECTORY"
notification_fd=""
while getopts ":n:" option; do
  case "${option}" in
    n) notification_fd="${OPTARG}" ;;
    *)
      echo "${usage}" >&2
      exit 2
      ;;
  esac
done
shift $((OPTIND - 1))

runtime_mode="${1:?${usage}}"
tree_owner="${2:?${usage}}"
runtime_location="${3:?${usage}}"

if [[ "${runtime_mode}" != "user" && "${runtime_mode}" != "fixed" ]]; then
  echo "nix-supervise-tree-run: runtime mode must be user or fixed" >&2
  exit 2
fi
if [[ "${runtime_location}" != /* || "${runtime_location}" == "/" ]]; then
  echo "nix-supervise-tree-run: runtime location must be a non-root absolute path" >&2
  exit 2
fi
if [[ -n "${notification_fd}" && ! "${notification_fd}" =~ ^[0-9]+$ ]]; then
  echo "nix-supervise-tree-run: notification fd must be a number" >&2
  exit 2
fi

tree_owner_uid="$(id -u -- "${tree_owner}")"
tree_owner_gid="$(id -g -- "${tree_owner}")"
if [[ "${runtime_mode}" == "user" ]]; then
  runtime_parent="${runtime_location}"
  tree_runtime_directory="${runtime_parent}/${tree_owner_uid}"
else
  tree_runtime_directory="${runtime_location}"
  runtime_parent="$(dirname "${tree_runtime_directory}")"
fi

current_uid="$(id -u)"
if [[ "${current_uid}" == "0" ]]; then
  install -d -m 0711 -o 0 -g 0 "${runtime_parent}"
  install -d -m 0700 -o "${tree_owner_uid}" -g "${tree_owner_gid}" "${tree_runtime_directory}"
elif [[ "${current_uid}" != "${tree_owner_uid}" ]]; then
  echo "nix-supervise-tree-run: must run as root or ${tree_owner}" >&2
  exit 2
else
  install -d -m 0700 "${tree_runtime_directory}"
fi

runtime_owner_uid="$(stat -c %u "${tree_runtime_directory}")"
if [[ "${runtime_owner_uid}" != "${tree_owner_uid}" ]]; then
  echo "nix-supervise-tree-run: runtime directory owner mismatch" >&2
  exit 3
fi

if [[ -n "${NIX_SUPERVISE_RUNTIME_EPOCH:-}" ]]; then
  runtime_epoch_id="$(printf '%s' "${NIX_SUPERVISE_RUNTIME_EPOCH}" | sha256sum | cut -d ' ' -f 1)"
elif [[ -r /proc/sys/kernel/random/boot_id ]]; then
  linux_boot_id="$(tr -d '\n' </proc/sys/kernel/random/boot_id)"
  pid_namespace_inode="$(stat -Lc %i /proc/1/ns/pid 2>/dev/null || true)"
  runtime_epoch_id="$(printf '%s:%s' "${linux_boot_id}" "${pid_namespace_inode}" | sha256sum | cut -d ' ' -f 1)"
elif [[ -x /usr/sbin/sysctl ]]; then
  runtime_epoch_id="$(/usr/sbin/sysctl -n kern.boottime | sha256sum | cut -d ' ' -f 1)"
else
  echo "nix-supervise-tree-run: cannot determine the runtime epoch" >&2
  exit 3
fi

runtime_epoch_marker="${tree_runtime_directory}/runtime-epoch-id"
previous_runtime_epoch_id="$(sed -n '1p' "${runtime_epoch_marker}" 2>/dev/null || true)"
if [[ "${previous_runtime_epoch_id}" != "${runtime_epoch_id}" ]]; then
  # These are exclusively boot-scoped tree entries. Persistent logs and
  # configuration live outside the runtime directory.
  rm -rf -- \
    "${tree_runtime_directory}/databases" \
    "${tree_runtime_directory}/environments" \
    "${tree_runtime_directory}/gcroots" \
    "${tree_runtime_directory}/scan"
  rm -f -- \
    "${tree_runtime_directory}/apply.lock" \
    "${tree_runtime_directory}/current-service-manifest.json" \
    "${tree_runtime_directory}/environment" \
    "${tree_runtime_directory}/host-boot-id" \
    "${tree_runtime_directory}/live" \
    "${tree_runtime_directory}/scan-ready" \
    "${tree_runtime_directory}"/.conversion.*
  temporary_runtime_epoch_marker="${runtime_epoch_marker}.new.$$"
  printf '%s\n' "${runtime_epoch_id}" >"${temporary_runtime_epoch_marker}"
  chmod 0600 "${temporary_runtime_epoch_marker}"
  mv -Tf "${temporary_runtime_epoch_marker}" "${runtime_epoch_marker}"
fi

if [[ "${current_uid}" == "0" ]]; then
  install -d -m 0700 -o "${tree_owner_uid}" -g "${tree_owner_gid}" \
    "${tree_runtime_directory}/scan" \
    "${tree_runtime_directory}/scan/.s6-svscan"
else
  install -d -m 0700 \
    "${tree_runtime_directory}/scan" \
    "${tree_runtime_directory}/scan/.s6-svscan"
fi

owned_arguments=()
if [[ -n "${notification_fd}" ]]; then
  owned_arguments+=(-n "${notification_fd}")
fi
owned_arguments+=("${tree_runtime_directory}")

if [[ "${current_uid}" == "0" ]]; then
  exec s6-setuidgid "${tree_owner}" nix-supervise-tree-run-owned "${owned_arguments[@]}"
else
  exec nix-supervise-tree-run-owned "${owned_arguments[@]}"
fi
