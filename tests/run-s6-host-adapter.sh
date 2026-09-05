#!/usr/bin/env bash
set -euo pipefail

generations="$1"
test_root="$2"
mkdir -p "${test_root}"
parent="${test_root}/parent"
parent_pid=""
stalled_scan_pid=""

cleanup() {
  local status=$?
  if [[ -n "${stalled_scan_pid}" ]]; then
    kill -CONT "${stalled_scan_pid}" 2>/dev/null || true
  fi
  if [[ -n "${parent_pid}" ]]; then
    kill -TERM "${parent_pid}" 2>/dev/null || true
    wait "${parent_pid}" || true
  fi
  if ((status != 0)); then
    cat "${test_root}"/*.log >&2 || true
  fi
  rm -rf "${test_root}"
}
trap cleanup EXIT

apply() {
  "${generations}/$1/bin/nix-supervise-system-apply-current" >"${test_root}/$1.log" 2>&1
}

tree_pid() {
  s6-svstat -o pid "${parent}/live/servicedirs/system-10-tree-child"
}

assert_dead() {
  if kill -0 "$1" 2>/dev/null; then
    echo "process $1 survived tree shutdown" >&2
    exit 1
  fi
}

nix-supervise-tree-run fixed root "${parent}" >"${test_root}/parent.log" 2>&1 &
parent_pid=$!
nix-supervise-tree-wait "${parent}" 5000

apply base
original_runner=$(tree_pid)
original_worker=$(cat "${test_root}/worker-pid")
test "$(cat "${test_root}/generation")" = base
kill -0 "${original_worker}"

# A failed activation must leave the scan and its current child services up.
if apply failed; then
  echo "expected failed child activation" >&2
  exit 1
fi
test "$(tree_pid)" = "${original_runner}"
kill -0 "${original_worker}"
apply refreshed
test "$(cat "${test_root}/generation")" = refreshed
test "$(tree_pid)" = "${original_runner}"
test "$(cat "${test_root}/worker-pid")" = "${original_worker}"

# Moving the tree must stop the old runner and start/apply at the new path.
apply moved
test "$(tree_pid)" != "${original_runner}"
test ! -e "${test_root}/child-a/scan-ready"
test -e "${test_root}/child-b/scan-ready"
test "$(cat "${test_root}/generation")" = moved
moved_worker=$(cat "${test_root}/worker-pid")
assert_dead "${original_worker}"
apply removed
test ! -e "${test_root}/child-b/scan-ready"
assert_dead "${moved_worker}"

# A stalled empty scan cannot cooperate with shutdown. Escalation must also
# kill it, releasing the scan lock so a replacement can start at that path.
apply stalled
runner=$(tree_pid)
read -r stalled_scan_pid _ <"/proc/${runner}/task/${runner}/children" || true
test -n "${stalled_scan_pid}"
kill -STOP "${stalled_scan_pid}"
s6-rc -d -t 15000 -l "${parent}/live" change system-10-tree-child
if s6-svscanctl -a "${test_root}/stalled/scan" 2>/dev/null; then
  echo "stalled scan survived shutdown escalation" >&2
  exit 1
fi
stalled_scan_pid=""

# Restart the same tree after escalation, then remove it through the graph.
apply stalled
nix-supervise-tree-wait "${test_root}/stalled" 5000
apply removed

# Parent shutdown must finish the child graph before stopping its dependency.
apply base
worker=$(cat "${test_root}/worker-pid")
kill -TERM "${parent_pid}"
wait "${parent_pid}"
parent_pid=""
assert_dead "${worker}"
test ! -e "${test_root}/child-a/scan-ready"
test "$(tail -n 2 "${test_root}/events")" = $'child-down\nparent-down'
