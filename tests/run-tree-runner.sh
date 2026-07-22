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
