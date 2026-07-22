#!/usr/bin/env bash
set -euo pipefail

script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
project_directory="$(cd "${script_directory}/.." && pwd -P)"
cd "${project_directory}"

# /tmp rather than TMPDIR: macOS puts TMPDIR deep under /var/folders, and the
# s6rc-oneshot-runner socket inside the live directory must stay within the
# AF_UNIX sun_path limit.
if (($# == 0)); then
  nix_supervise_test_root="$(mktemp -d /tmp/nix-supervise-e2e.XXXXXX)"
elif (($# == 7)); then
  nix_supervise_test_root="${NIX_SUPERVISE_E2E_ROOT:?set NIX_SUPERVISE_E2E_ROOT when passing prebuilt test packages}"
  rm -rf -- "${nix_supervise_test_root}"
  mkdir -p "${nix_supervise_test_root}"
else
  echo "usage: run-lifecycle.sh [BASE_APPLY EXPANDED_APPLY FAILING_APPLY TREE_RUNNER S6 JQ APPLY_PROGRAM]" >&2
  exit 2
fi
nix_supervise_test_user="$(id -un)"
nix_supervise_tree_owner="${NIX_SUPERVISE_E2E_TREE_OWNER:-${nix_supervise_test_user}}"
if (($# == 0)); then
  nix_supervise_test_user_home="$(cd && pwd -P)"
else
  nix_supervise_test_user_home="${nix_supervise_test_root}"
fi
nix_supervise_tree_pid=""

cleanup_nix_supervise_test() {
  if [[ -n "${nix_supervise_tree_pid}" ]] && kill -0 "${nix_supervise_tree_pid}" 2>/dev/null; then
    kill -TERM "${nix_supervise_tree_pid}" 2>/dev/null || true
    wait "${nix_supervise_tree_pid}" 2>/dev/null || true
  fi
  rm -rf -- "${nix_supervise_test_root}"
}
trap cleanup_nix_supervise_test EXIT

export NIX_SUPERVISE_E2E_ROOT="${nix_supervise_test_root}"
export NIX_SUPERVISE_E2E_USER="${nix_supervise_test_user}"
export NIX_SUPERVISE_E2E_USER_HOME="${nix_supervise_test_user_home}"

if (($# == 0)); then
  export NIX_SUPERVISE_E2E_OBSERVER=nobody
  export NIX_SUPERVISE_E2E_VARIANT=base
  base_apply="$(nix build --no-link --print-out-paths --impure --expr 'import ./tests/home-manager-lifecycle-fixture.nix { }')"
  export NIX_SUPERVISE_E2E_VARIANT=expanded
  expanded_apply="$(nix build --no-link --print-out-paths --impure --expr 'import ./tests/home-manager-lifecycle-fixture.nix { }')"
  export NIX_SUPERVISE_E2E_VARIANT=failing
  failing_apply="$(nix build --no-link --print-out-paths --impure --expr 'import ./tests/home-manager-lifecycle-fixture.nix { }')"

  tree_runner="$(nix build .#treeRunner --no-link --print-out-paths)"
  s6_package="$(nix build '.#s6^out' --no-link --print-out-paths)"
  jq_package="$(nix build 'nixpkgs#jq^bin' --no-link --print-out-paths)"
  apply_program="$(nix build '.#applyProgram' --no-link --print-out-paths)"
else
  base_apply="$1"
  expanded_apply="$2"
  failing_apply="$3"
  tree_runner="$4"
  s6_package="$5"
  jq_package="$6"
  apply_program="$7"
fi
tree_runtime_directory="${nix_supervise_test_root}/runtime/$(id -u -- "${nix_supervise_tree_owner}")"

assert_tree_owner_access() {
  local service_directory="$1"
  test -r "${service_directory}/supervise/status"
  test -w "${service_directory}/supervise/control"
  test -w "${service_directory}/event"
}

export TEST_TOKEN=base-token
missing_manifest_bundle="${nix_supervise_test_root}/missing-manifest-bundle"
mkdir -p "${missing_manifest_bundle}"
if "${apply_program}/bin/nix-supervise-apply" \
  "${missing_manifest_bundle}" \
  "${tree_runtime_directory}" \
  "${nix_supervise_test_root}/state" \
  >"${nix_supervise_test_root}/missing-manifest.log" 2>&1; then
  echo "lifecycle test: apply unexpectedly accepted a bundle without a manifest" >&2
  exit 1
fi
grep -q 'missing manifest' "${nix_supervise_test_root}/missing-manifest.log"

if "${base_apply}/bin/nix-supervise-apply-current" >"${nix_supervise_test_root}/missing-tree.log" 2>&1; then
  echo "lifecycle test: apply unexpectedly accepted a missing scan tree" >&2
  exit 1
fi

"${tree_runner}/bin/nix-supervise-tree-run" \
  fixed "${nix_supervise_test_user}" "${tree_runtime_directory}" \
  >"${nix_supervise_test_root}/tree.log" 2>&1 &
nix_supervise_tree_pid=$!
"${tree_runner}/bin/nix-supervise-tree-wait" "${tree_runtime_directory}" 30000

touch "${tree_runtime_directory}/live"
if "${base_apply}/bin/nix-supervise-apply-current" >"${nix_supervise_test_root}/invalid-live.log" 2>&1; then
  echo "lifecycle test: apply unexpectedly accepted a non-symlink live path" >&2
  exit 1
fi
if ! grep -q 'live path exists but is not an s6-rc symlink' "${nix_supervise_test_root}/invalid-live.log"; then
  cat "${nix_supervise_test_root}/invalid-live.log" >&2
  exit 1
fi
rm "${tree_runtime_directory}/live"

if "${failing_apply}/bin/nix-supervise-apply-current" \
  >"${nix_supervise_test_root}/failed-target.log" 2>&1; then
  echo "lifecycle test: apply unexpectedly accepted a failing startup target" >&2
  exit 1
fi
grep -q 'initial target transition failed' "${nix_supervise_test_root}/failed-target.log"
"${jq_package}/bin/jq" -e '
  .runtime.databaseUpdateSucceeded == true
  and .runtime.observationPolicySucceeded == true
  and .runtime.targetTransitionSucceeded == false
' "${tree_runtime_directory}/current-service-manifest.json" >/dev/null
test -L "${tree_runtime_directory}/live"

"${base_apply}/bin/nix-supervise-apply-current"
stable_service_directory="${tree_runtime_directory}/live/servicedirs/user-6-stable"
restartable_service_directory="${tree_runtime_directory}/live/servicedirs/user-11-restartable"
manual_service_directory="${tree_runtime_directory}/live/servicedirs/user-6-manual"
"${s6_package}/bin/s6-svwait" -u "${stable_service_directory}"
"${s6_package}/bin/s6-svwait" -U "${restartable_service_directory}"
assert_tree_owner_access "${stable_service_directory}"
stable_pid_before="$("${s6_package}/bin/s6-svstat" -o pid "${stable_service_directory}")"
restartable_pid_before="$("${s6_package}/bin/s6-svstat" -o pid "${restartable_service_directory}")"
test "$(cat "${nix_supervise_test_root}/observed-environment")" = base-token
test "$(cat "${nix_supervise_test_root}/observed-configuration")" = configuration-from-nix
test "$(cat "${nix_supervise_test_root}/observed-oneshot")" = oneshot-ran
test ! -e "${nix_supervise_test_root}/observed-manual"
"${s6_package}/bin/s6-svwait" -d "${manual_service_directory}"
test "$(cat "${stable_service_directory}/down-signal")" = TERM
test "$(cat "${stable_service_directory}/lock-fd")" = 9
test "$(cat "${stable_service_directory}/timeout-finish")" = 3000
test "$(cat "${stable_service_directory}/timeout-kill")" = 2000
for _log_attempt in $(seq 1 100); do
  grep -q restartable-log "${nix_supervise_test_root}/state/logs/user-11-restartable/current" 2>/dev/null && break
  sleep 0.05
done
grep -q restartable-log "${nix_supervise_test_root}/state/logs/user-11-restartable/current"

export TEST_TOKEN=expanded-token
"${expanded_apply}/bin/nix-supervise-apply-current"
expanded_service_directory="${tree_runtime_directory}/live/servicedirs/user-8-expanded"
"${s6_package}/bin/s6-svwait" -u "${expanded_service_directory}"
"${s6_package}/bin/s6-svwait" -U "${restartable_service_directory}"
assert_tree_owner_access "${stable_service_directory}"
stable_pid_after="$("${s6_package}/bin/s6-svstat" -o pid "${stable_service_directory}")"
restartable_pid_after="$("${s6_package}/bin/s6-svstat" -o pid "${restartable_service_directory}")"
test "${stable_pid_before}" = "${stable_pid_after}"
test "${restartable_pid_before}" != "${restartable_pid_after}"
test "$(cat "${nix_supervise_test_root}/observed-environment")" = expanded-token

"${base_apply}/bin/nix-supervise-apply-current"
assert_tree_owner_access "${stable_service_directory}"
for _prune_attempt in $(seq 1 100); do
  [[ -e "${expanded_service_directory}" ]] || break
  sleep 0.05
done
test ! -e "${expanded_service_directory}"
test "$(find "${tree_runtime_directory}/gcroots/service-bundles" -type l | wc -l | tr -d ' ')" = 3
test "$("${jq_package}/bin/jq" -r '.services | keys | join(",")' \
  "${tree_runtime_directory}/current-service-manifest.json")" = "user-10-initialize,user-11-restartable,user-6-manual,user-6-stable"
test ! -L "${tree_runtime_directory}/current-service-manifest.json"
active_database="$(readlink -f "${tree_runtime_directory}/live/compiled")"
recorded_database="$("${jq_package}/bin/jq" -r '.runtime.liveDatabase' \
  "${tree_runtime_directory}/current-service-manifest.json")"
test "${recorded_database}" = "${active_database}"
"${jq_package}/bin/jq" -e '
  .runtime.requestedTarget == "default"
  and .runtime.databaseUpdateSucceeded == true
  and .runtime.observationPolicySucceeded == true
  and .runtime.targetTransitionSucceeded == true
' "${tree_runtime_directory}/current-service-manifest.json" >/dev/null

active_database_before="$(readlink -f "${tree_runtime_directory}/live/compiled")"
manifest_before="$(sha256sum "${tree_runtime_directory}/current-service-manifest.json")"
mismatched_bundle="${nix_supervise_test_root}/mismatched-bundle"
mkdir -p "${mismatched_bundle}"
ln -s "${active_database_before}" "${mismatched_bundle}/compiled-database"
"${jq_package}/bin/jq" '.compiledDatabase = "/does/not/match-the-bundle"' \
  "${tree_runtime_directory}/current-service-manifest.json" >"${mismatched_bundle}/manifest.json"
if "${apply_program}/bin/nix-supervise-apply" \
  "${mismatched_bundle}" \
  "${tree_runtime_directory}" \
  "${nix_supervise_test_root}/state" \
  >"${nix_supervise_test_root}/mismatched-bundle.log" 2>&1; then
  echo "lifecycle test: apply unexpectedly accepted a mismatched compiled database" >&2
  exit 1
fi
grep -q 'manifest compiled database does not match bundle' \
  "${nix_supervise_test_root}/mismatched-bundle.log"
test "$(readlink -f "${tree_runtime_directory}/live/compiled")" = "${active_database_before}"
test "$(sha256sum "${tree_runtime_directory}/current-service-manifest.json")" = "${manifest_before}"

kill -TERM "${nix_supervise_tree_pid}"
wait "${nix_supervise_tree_pid}"
nix_supervise_tree_pid=""
test ! -e "${tree_runtime_directory}/scan-ready"
test "$(cat "${nix_supervise_test_root}/observed-oneshot-down")" = oneshot-stopped
test -L "${tree_runtime_directory}/environment"
touch "${tree_runtime_directory}/.conversion.stale"

# A new container/boot epoch must discard the old live database before the
# selected generation repopulates the tree, and the selected generation's
# oneshots must run again in the fresh epoch.
rm -f "${nix_supervise_test_root}/observed-oneshot"
export NIX_SUPERVISE_RUNTIME_EPOCH=nix-supervise-e2e-second-epoch
"${tree_runner}/bin/nix-supervise-tree-run" \
  fixed "${nix_supervise_test_user}" "${tree_runtime_directory}" \
  >>"${nix_supervise_test_root}/tree.log" 2>&1 &
nix_supervise_tree_pid=$!
"${tree_runner}/bin/nix-supervise-tree-wait" "${tree_runtime_directory}" 30000
test ! -e "${tree_runtime_directory}/live"
test ! -L "${tree_runtime_directory}/environment"
test ! -e "${tree_runtime_directory}/.conversion.stale"
"${base_apply}/bin/nix-supervise-apply-current"
"${s6_package}/bin/s6-svwait" -u "${stable_service_directory}"
assert_tree_owner_access "${stable_service_directory}"
test "$(cat "${nix_supervise_test_root}/observed-oneshot")" = oneshot-ran
test ! -e "${expanded_service_directory}"
test "$(find "${tree_runtime_directory}/gcroots/service-bundles" -type l | wc -l | tr -d ' ')" = 1

kill -TERM "${nix_supervise_tree_pid}"
wait "${nix_supervise_tree_pid}"
nix_supervise_tree_pid=""

printf 'lifecycle-ok stable-pid=%s\n' "${stable_pid_before}"
