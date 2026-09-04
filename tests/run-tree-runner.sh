#!/usr/bin/env bash
set -euo pipefail

tree_runner="${1:?usage: run-tree-runner.sh TREE_RUNNER}"
test_root="${NIX_SUPERVISE_E2E_ROOT:-$(mktemp -d /tmp/nix-supervise-tree-runner.XXXXXX)}"
tree_owner="$(id -un)"
tree_directory="${test_root}/tree"
tree_pid=""

cleanup() {
  if [[ -n "${tree_pid}" ]] && kill -0 "${tree_pid}" 2>/dev/null; then
    kill -TERM "${tree_pid}" 2>/dev/null || true
    wait "${tree_pid}" 2>/dev/null || true
  fi
  rm -rf -- "${test_root}"
}
trap cleanup EXIT

expect_status() {
  local expected_status="$1"
  shift

  set +e
  "$@" >"${test_root}/command.stdout" 2>"${test_root}/command.stderr"
  local actual_status=$?
  set -e
  if ((actual_status != expected_status)); then
    echo "expected status ${expected_status}, got ${actual_status}: $*" >&2
    cat "${test_root}/command.stderr" >&2
    exit 1
  fi
}

rm -rf -- "${test_root}"
mkdir -p "${test_root}"

expect_status 2 "${tree_runner}/bin/nix-supervise-tree-run" invalid "${tree_owner}" "${tree_directory}"
expect_status 2 "${tree_runner}/bin/nix-supervise-tree-run" fixed "${tree_owner}" relative
expect_status 2 "${tree_runner}/bin/nix-supervise-tree-run" fixed "${tree_owner}" /
expect_status 2 "${tree_runner}/bin/nix-supervise-tree-wait" "${tree_directory}" invalid
expect_status 3 "${tree_runner}/bin/nix-supervise-tree-wait" "${tree_directory}" 0
expect_status 2 "${tree_runner}/bin/nix-supervise-tree-apply-as" "${tree_owner}" "${tree_directory}"

"${tree_runner}/bin/nix-supervise-tree-run" fixed "${tree_owner}" "${tree_directory}" &
tree_pid=$!
"${tree_runner}/bin/nix-supervise-tree-wait" "${tree_directory}" 5000

"${tree_runner}/bin/nix-supervise-tree-apply-as" \
  "${tree_owner}" \
  "${tree_directory}" \
  touch "${test_root}/applied"
test -e "${test_root}/applied"

kill -TERM "${tree_pid}"
wait "${tree_pid}"
tree_pid=""
test ! -e "${tree_directory}/scan-ready"

# Readiness notification: one newline on the requested descriptor once the
# scan answers, then end of file.
expect_status 2 "${tree_runner}/bin/nix-supervise-tree-run" -n invalid fixed "${tree_owner}" "${tree_directory}"
notification_fifo="${test_root}/notification"
mkfifo -m 0600 "${notification_fifo}"
"${tree_runner}/bin/nix-supervise-tree-run" -n 3 fixed "${tree_owner}" "${tree_directory}" 3>"${notification_fifo}" &
tree_pid=$!
exec {notification_reader}<"${notification_fifo}"
IFS= read -r -t 5 -u "${notification_reader}" notification_line
test -z "${notification_line}"
test -e "${tree_directory}/scan-ready"
if IFS= read -r -t 5 -u "${notification_reader}" _trailing; then
  echo "expected end of file after the readiness notification" >&2
  exit 1
fi
exec {notification_reader}<&-
"${tree_runner}/bin/nix-supervise-tree-wait" "${tree_directory}" 5000
kill -TERM "${tree_pid}"
wait "${tree_pid}"
tree_pid=""
