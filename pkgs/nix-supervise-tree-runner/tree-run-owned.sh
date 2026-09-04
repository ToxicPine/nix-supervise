#!/usr/bin/env bash
set -euo pipefail

usage="usage: nix-supervise-tree-run-owned [-n NOTIFICATION_FD] RUNTIME_DIRECTORY"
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

tree_runtime_directory="${1:?${usage}}"
scan_directory="${tree_runtime_directory}/scan"
ready_marker="${tree_runtime_directory}/scan-ready"
shutdown_timeout_ms="${NIX_SUPERVISE_SHUTDOWN_TIMEOUT_MS:-30000}"
start_timeout_ms="${NIX_SUPERVISE_START_TIMEOUT_MS:-30000}"

if [[ ! "${start_timeout_ms}" =~ ^[0-9]+$ ]]; then
  echo "nix-supervise-tree-run-owned: start timeout must be milliseconds" >&2
  exit 2
fi
if [[ -n "${notification_fd}" && ! "${notification_fd}" =~ ^[0-9]+$ ]]; then
  echo "nix-supervise-tree-run-owned: notification fd must be a number" >&2
  exit 2
fi

rm -f "${ready_marker}"
install -d -m 0700 "${scan_directory}" "${scan_directory}/.s6-svscan"

scan_pid=""
shutdown_status=0
terminated=0
readiness_fifo="${tree_runtime_directory}/.scan-readiness.$$"

# The trap only records the request; the main flow calls shutdown_tree so
# every shutdown step runs in ordinary control flow.
trap 'terminated=1' TERM INT

shutdown_tree() {
  trap '' TERM INT
  rm -f "${readiness_fifo}"
  if [[ -L "${tree_runtime_directory}/live" ]]; then
    s6-rc -b -D -a -t "${shutdown_timeout_ms}" -l "${tree_runtime_directory}/live" change \
      || shutdown_status=$?
  fi
  if ! s6-svscanctl -t "${scan_directory}"; then
    [[ -z "${scan_pid}" ]] || kill -TERM "${scan_pid}" 2>/dev/null || true
  fi
  [[ -z "${scan_pid}" ]] || wait "${scan_pid}" 2>/dev/null || true
  rm -f "${ready_marker}"
  exit "${shutdown_status}"
}

rm -f "${readiness_fifo}"
mkfifo -m 0600 "${readiness_fifo}"

if [[ -n "${notification_fd}" ]]; then
  # Close the notification descriptor first: it may be 3, which the scan then
  # receives as its readiness pipe.
  s6-svscan -d 3 "${scan_directory}" {notification_fd}>&- 3>"${readiness_fifo}" &
else
  s6-svscan -d 3 "${scan_directory}" 3>"${readiness_fifo}" &
fi
scan_pid=$!

scan_ready=0
start_timeout_seconds=$(((start_timeout_ms + 999) / 1000))
if IFS= read -r -t "${start_timeout_seconds}" <"${readiness_fifo}"; then
  if s6-svscanctl -a "${scan_directory}" >/dev/null 2>&1; then
    : >"${ready_marker}"
    scan_ready=1
    # Readiness notification in the s6 convention: one newline on the
    # host-provided descriptor, then close it so the host sees end of file.
    if [[ -n "${notification_fd}" ]]; then
      printf "\n" >&"${notification_fd}" || true
      exec {notification_fd}>&-
    fi
  fi
fi
rm -f "${readiness_fifo}"

if ((terminated)); then
  shutdown_tree
fi

if ((scan_ready == 0)); then
  echo "nix-supervise-tree-run-owned: scan did not become ready: ${scan_directory}" >&2
  kill -TERM "${scan_pid}" 2>/dev/null || true
  wait "${scan_pid}" 2>/dev/null || true
  exit 3
fi

scan_status=0
while :; do
  if wait "${scan_pid}"; then
    scan_status=0
  else
    scan_status=$?
  fi
  if ((terminated)); then
    shutdown_tree
  fi
  # A wait interrupted for any other reason resumes; a reaped scan ends it.
  kill -0 "${scan_pid}" 2>/dev/null || break
done
rm -f "${ready_marker}"
exit "${scan_status}"
