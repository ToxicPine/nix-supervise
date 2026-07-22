#!/usr/bin/env bash
set -euo pipefail

service_bundle_path="${1:?usage: nix-supervise-apply SERVICE_BUNDLE RUNTIME_DIRECTORY STATE_DIRECTORY}"
tree_runtime_directory="${2:?usage: nix-supervise-apply SERVICE_BUNDLE RUNTIME_DIRECTORY STATE_DIRECTORY}"
state_directory="${3:?usage: nix-supervise-apply SERVICE_BUNDLE RUNTIME_DIRECTORY STATE_DIRECTORY}"

manifest_path="${service_bundle_path}/manifest.json"

if [[ ! -r "${manifest_path}" ]]; then
  echo "nix-supervise-apply: missing manifest: ${manifest_path}" >&2
  exit 2
fi
if [[ "${tree_runtime_directory}" != /* || "${tree_runtime_directory}" == "/" ]]; then
  echo "nix-supervise-apply: runtime directory must be a non-root absolute path" >&2
  exit 2
fi
if [[ "${state_directory}" != /* || "${state_directory}" == "/" ]]; then
  echo "nix-supervise-apply: state directory must be a non-root absolute path" >&2
  exit 2
fi

current_user_id="$(id -u)"
runtime_owner_id="$(stat -c %u "${tree_runtime_directory}" 2>/dev/null || true)"
if [[ ! -d "${tree_runtime_directory}" || "${runtime_owner_id}" != "${current_user_id}" ]]; then
  echo "nix-supervise-apply: missing current-user-owned runtime boundary: ${tree_runtime_directory}" >&2
  exit 3
fi

mkdir -p "${state_directory}"
tree_runtime_directory="$(cd "${tree_runtime_directory}" && pwd -P)"
state_directory="$(cd "${state_directory}" && pwd -P)"
scan_directory="${tree_runtime_directory}/scan"
live_state_link="${tree_runtime_directory}/live"

mkdir -p \
  "${tree_runtime_directory}/databases" \
  "${tree_runtime_directory}/environments" \
  "${tree_runtime_directory}/gcroots/service-bundles" \
  "${state_directory}/logs"
chmod 0700 \
  "${tree_runtime_directory}" \
  "${tree_runtime_directory}/databases" \
  "${tree_runtime_directory}/environments" \
  "${tree_runtime_directory}/gcroots" \
  "${tree_runtime_directory}/gcroots/service-bundles" \
  "${state_directory}"

if [[ "${NIX_SUPERVISE_APPLY_LOCKED:-0}" != "1" ]]; then
  exec s6-setlock -w "${tree_runtime_directory}/apply.lock" \
    env NIX_SUPERVISE_APPLY_LOCKED=1 "$0" "$@"
fi

compiled_database="$(jq -er '.compiledDatabase | strings' "${manifest_path}")"
bundle_compiled_database="$(readlink -f "${service_bundle_path}/compiled-database")"
if [[ "$(readlink -f "${compiled_database}")" != "${bundle_compiled_database}" ]]; then
  echo "nix-supervise-apply: manifest compiled database does not match bundle" >&2
  exit 2
fi

# Starting a oneshot connects to the s6rc-oneshot-runner Unix socket inside
# the live directory; sun_path allows 108 bytes on Linux and 104 on macOS.
# Fail early with a clear error instead of an opaque connection failure.
oneshot_count="$(jq '[.services[] | select((.type // "longrun") == "oneshot")] | length' "${manifest_path}")"
oneshot_runner_socket="${tree_runtime_directory}/live/servicedirs/s6rc-oneshot-runner/s"
if ((oneshot_count > 0 && ${#oneshot_runner_socket} > 100)); then
  echo "nix-supervise-apply: runtime directory too deep for the oneshot runner socket (${#oneshot_runner_socket} > 100 bytes): ${oneshot_runner_socket}" >&2
  exit 2
fi

s6-rc-db -c "${compiled_database}" check
if ! s6-svscanctl -a "${scan_directory}" >/dev/null 2>&1; then
  echo "nix-supervise-apply: scan root is not ready: ${scan_directory}" >&2
  exit 3
fi

create_gc_root() {
  local root_path="$1"
  local target_path="$2"
  rm -f "${root_path}"
  nix-store --add-root "${root_path}" --indirect --realise "${target_path}" >/dev/null
}

replace_symlink_atomically() {
  local target_path="$1"
  local link_path="$2"
  local temporary_link="${link_path}.new.$$"
  rm -f "${temporary_link}"
  ln -s "${target_path}" "${temporary_link}"
  mv -Tf "${temporary_link}" "${link_path}"
}

restore_link() {
  local previous_target="$1"
  local link_path="$2"
  if [[ -n "${previous_target}" ]]; then
    replace_symlink_atomically "${previous_target}" "${link_path}"
  else
    rm -f "${link_path}"
  fi
}

previous_manifest_path=""
if [[ -f "${tree_runtime_directory}/current-service-manifest.json" ]]; then
  previous_manifest_path="$(readlink -f "${tree_runtime_directory}/current-service-manifest.json")"
fi

if [[ -n "${previous_manifest_path}" ]]; then
  previous_producer="$(jq -c '.producer // null' "${previous_manifest_path}")"
  selected_producer="$(jq -c '.producer // null' "${manifest_path}")"
  if [[ "${previous_producer}" != "null" \
    && "${selected_producer}" != "null" \
    && "${previous_producer}" != "${selected_producer}" ]]; then
    echo "nix-supervise-apply: warning: producer changed from ${previous_producer} to ${selected_producer}" >&2
  fi
fi

service_bundle_id="${service_bundle_path##*/}"
service_bundle_gc_root="${tree_runtime_directory}/gcroots/service-bundles/${service_bundle_id}"
service_bundle_gc_root_preexisted=0
[[ ! -e "${service_bundle_gc_root}" && ! -L "${service_bundle_gc_root}" ]] \
  || service_bundle_gc_root_preexisted=1
# PID-preserving updates can leave old processes using previous closures, so
# every applied bundle stays rooted until the tree runner starts a new epoch.
create_gc_root \
  "${service_bundle_gc_root}" \
  "${service_bundle_path}"

# s6-rc-init needs writable service directories, so materialize a private,
# boot-scoped copy of the compiled store database.
compiled_database_id="${compiled_database##*/}"
writable_database_directory="${tree_runtime_directory}/databases/${compiled_database_id}"

materialize_writable_database() {
  [[ ! -d "${writable_database_directory}" ]] || return 0

  local staging_database_directory
  staging_database_directory="$(mktemp -d "${tree_runtime_directory}/databases/.new.XXXXXX")"
  if ! cp -a "${compiled_database}/." "${staging_database_directory}/" \
    || ! chmod -R u+rwX,go-rwx "${staging_database_directory}" \
    || ! s6-rc-db -c "${staging_database_directory}" check \
    || ! mv -T "${staging_database_directory}" "${writable_database_directory}"
  then
    rm -rf "${staging_database_directory}"
    return 1
  fi
}

materialize_writable_database
s6-rc-db -c "${writable_database_directory}" check

previous_configuration_target="$(readlink -f "${state_directory}/configuration" 2>/dev/null || true)"
previous_environment_target="$(readlink -f "${tree_runtime_directory}/environment" 2>/dev/null || true)"
staged_environment_directory=""
conversion_file=""
inputs_staged=0
live_database_committed=0

cleanup_on_exit() {
  local exit_status=$?
  trap - EXIT
  [[ -z "${conversion_file}" ]] || rm -f "${conversion_file}" || true

  if ((live_database_committed == 0)); then
    if ((inputs_staged != 0)); then
      set +e
      restore_link "${previous_configuration_target}" "${state_directory}/configuration"
      restore_link "${previous_environment_target}" "${tree_runtime_directory}/environment"
      set -e
    fi
    [[ -z "${staged_environment_directory}" ]] || rm -rf "${staged_environment_directory}" || true
    if ((service_bundle_gc_root_preexisted == 0)); then
      rm -f "${service_bundle_gc_root}" || true
    fi
  fi

  exit "${exit_status}"
}
trap cleanup_on_exit EXIT

staged_environment_directory="$(mktemp -d "${tree_runtime_directory}/environments/.new.XXXXXX")"
chmod 0700 "${staged_environment_directory}"

declare -A environment_restart_services=()
service_names="$(jq -r '.services | keys[]' "${manifest_path}")"
while IFS= read -r service_name; do
  [[ -n "${service_name}" ]] || continue
  mkdir -p "${staged_environment_directory}/${service_name}"
  chmod 0700 "${staged_environment_directory}/${service_name}"

  # Oneshots have no logger pair, so only longruns get a log directory.
  service_type="$(jq -r --arg service "${service_name}" '.services[$service].type // "longrun"' "${manifest_path}")"
  if [[ "${service_type}" == "longrun" ]]; then
    mkdir -p "${state_directory}/logs/${service_name}"
    chmod 0700 "${state_directory}/logs/${service_name}"
  fi

  variable_names="$(jq -r --arg service "${service_name}" '.services[$service].passEnvironment[]' "${manifest_path}")"
  while IFS= read -r variable_name; do
    [[ -n "${variable_name}" ]] || continue
    if [[ -v "${variable_name}" ]]; then
      printf '%s' "${!variable_name}" >"${staged_environment_directory}/${service_name}/${variable_name}"
    else
      : >"${staged_environment_directory}/${service_name}/${variable_name}"
    fi
    chmod 0600 "${staged_environment_directory}/${service_name}/${variable_name}"
  done <<<"${variable_names}"

  if [[ -n "${previous_manifest_path}" ]] \
    && jq -e --arg service "${service_name}" '.services[$service] != null' "${previous_manifest_path}" >/dev/null \
    && jq -e --arg service "${service_name}" '.services[$service].restartOnChange == true' "${manifest_path}" >/dev/null \
    && ! diff -qr "${tree_runtime_directory}/environment/${service_name}" "${staged_environment_directory}/${service_name}" >/dev/null 2>&1
  then
    environment_restart_services["${service_name}"]=1
  fi
done <<<"${service_names}"

inputs_staged=1
replace_symlink_atomically "${service_bundle_path}/configuration" "${state_directory}/configuration"
replace_symlink_atomically "${staged_environment_directory}" "${tree_runtime_directory}/environment"

commit_service_bundle() {
  local active_database_directory="$1"
  local database_update_succeeded="$2"
  local observation_policy_succeeded="$3"
  local target_transition_succeeded="$4"
  local runtime_manifest_path="${tree_runtime_directory}/current-service-manifest.json"
  local temporary_runtime_manifest="${runtime_manifest_path}.new.$$"

  jq \
    --arg live_database "${active_database_directory}" \
    --arg requested_target default \
    --argjson database_update_succeeded "${database_update_succeeded}" \
    --argjson observation_policy_succeeded "${observation_policy_succeeded}" \
    --argjson target_transition_succeeded "${target_transition_succeeded}" \
    '. + {runtime: {
      liveDatabase: $live_database,
      requestedTarget: $requested_target,
      databaseUpdateSucceeded: $database_update_succeeded,
      observationPolicySucceeded: $observation_policy_succeeded,
      targetTransitionSucceeded: $target_transition_succeeded
    }}' \
    "${manifest_path}" >"${temporary_runtime_manifest}"
  chmod 0600 "${temporary_runtime_manifest}"
  mv -Tf "${temporary_runtime_manifest}" "${runtime_manifest_path}"
  live_database_committed=1

  if [[ -n "${previous_environment_target}" \
    && "${previous_environment_target}" != "${staged_environment_directory}" \
    && "${previous_environment_target}" == "${tree_runtime_directory}/environments/"* ]]; then
    rm -rf "${previous_environment_target}" || true
  fi

  for candidate_database_directory in "${tree_runtime_directory}/databases/"*; do
    [[ -d "${candidate_database_directory}" ]] || continue
    candidate_database_target="$(readlink -f "${candidate_database_directory}")"
    if [[ "${candidate_database_target}" != "${active_database_directory}" ]]; then
      chmod -R u+w "${candidate_database_directory}" 2>/dev/null || true
      rm -rf "${candidate_database_directory}" || true
    fi
  done

}

reconcile_observation_policy() {
  local next_observer_count previous_observer_count
  next_observer_count="$(
    jq '[.services[] | .observableBy | ((.users // []) + (.groups // []))[]] | length' "${manifest_path}"
  )"
  previous_observer_count=0
  if [[ -n "${previous_manifest_path}" ]]; then
    previous_observer_count="$(
      jq '[.services[] | .observableBy | ((.users // []) + (.groups // []))[]] | length' "${previous_manifest_path}"
    )"
  fi
  if ((next_observer_count == 0 && previous_observer_count == 0)); then
    return 0
  fi

  nix-supervise-acl "${tree_runtime_directory}" "${manifest_path}"
}

# Initialize once, then replace the live database online. The default bundle
# is always an exact, pruned target rather than an additive request.
if [[ ! -L "${live_state_link}" ]]; then
  if [[ -e "${live_state_link}" ]]; then
    echo "nix-supervise-apply: live path exists but is not an s6-rc symlink: ${live_state_link}" >&2
    exit 3
  fi

  s6-rc-init -d -c "${writable_database_directory}" -l "${live_state_link}" -t 30000 "${scan_directory}"
  live_database_committed=1
  if ! reconcile_observation_policy; then
    commit_service_bundle "${writable_database_directory}" true false null
    echo "nix-supervise-apply: failed to reconcile observation policy" >&2
    exit 1
  fi
  if ! s6-rc -p -u -l "${live_state_link}" change default; then
    active_database_directory="$(readlink -f "${live_state_link}/compiled")"
    if [[ "${active_database_directory}" == "${writable_database_directory}" ]]; then
      commit_service_bundle "${active_database_directory}" true true false
    fi
    echo "nix-supervise-apply: initial target transition failed" >&2
    exit 1
  fi
  commit_service_bundle "${writable_database_directory}" true true true
  exit 0
fi

active_database_before="$(readlink -f "${live_state_link}/compiled")"

declare -A restart_services=()
if [[ -n "${previous_manifest_path}" ]]; then
  while IFS= read -r service_name; do
    [[ -n "${service_name}" ]] || continue
    if jq -e --arg service "${service_name}" '.services[$service].restartOnChange == true' "${manifest_path}" >/dev/null \
      && jq -e --arg service "${service_name}" '.services[$service] != null' "${previous_manifest_path}" >/dev/null
    then
      previous_definition_hash="$(jq -r --arg service "${service_name}" '.services[$service].definitionHash' "${previous_manifest_path}")"
      next_definition_hash="$(jq -r --arg service "${service_name}" '.services[$service].definitionHash' "${manifest_path}")"
      [[ "${previous_definition_hash}" == "${next_definition_hash}" ]] || restart_services["${service_name}"]=1
    fi
  done <<<"${service_names}"
fi
for service_name in "${!environment_restart_services[@]}"; do
  restart_services["${service_name}"]=1
done

conversion_file="$(mktemp "${tree_runtime_directory}/.conversion.XXXXXX")"
for service_name in "${!restart_services[@]}"; do
  printf '%s restart\n' "${service_name}" >>"${conversion_file}"
done

database_update_status=0
if [[ "${active_database_before}" != "${writable_database_directory}" ]]; then
  if ! s6-rc-update -n -l "${live_state_link}" -f "${conversion_file}" "${writable_database_directory}"; then
    echo "nix-supervise-apply: rejected s6-rc update during dry-run" >&2
    exit 1
  fi

  if s6-rc-update -l "${live_state_link}" -f "${conversion_file}" "${writable_database_directory}"; then
    database_update_status=0
  else
    database_update_status=$?
  fi
elif ((${#restart_services[@]} > 0)); then
  service_names_to_restart=("${!restart_services[@]}")
  s6-rc -d -l "${live_state_link}" change "${service_names_to_restart[@]}"
fi

active_database_after="$(readlink -f "${live_state_link}/compiled")"
if [[ "${active_database_after}" != "${writable_database_directory}" ]]; then
  echo "nix-supervise-apply: database switch failed; live database remains ${active_database_after}" >&2
  ((database_update_status != 0)) && exit "${database_update_status}"
  exit 1
fi
if [[ "${active_database_before}" != "${writable_database_directory}" ]]; then
  live_database_committed=1
fi

observation_policy_status=0
if reconcile_observation_policy; then
  observation_policy_status=0
else
  observation_policy_status=$?
fi

if ((observation_policy_status != 0)); then
  target_transition_status=1
elif s6-rc -p -u -l "${live_state_link}" change default; then
  target_transition_status=0
else
  target_transition_status=$?
fi

database_update_succeeded=true
observation_policy_succeeded=true
target_transition_succeeded=true
((database_update_status == 0)) || database_update_succeeded=false
((observation_policy_status == 0)) || observation_policy_succeeded=false
((target_transition_status == 0)) || target_transition_succeeded=false
commit_service_bundle \
  "${active_database_after}" \
  "${database_update_succeeded}" \
  "${observation_policy_succeeded}" \
  "${target_transition_succeeded}"

if ((database_update_status != 0 || observation_policy_status != 0 || target_transition_status != 0)); then
  echo "nix-supervise-apply: live database committed, but reconciliation or transition failed" >&2
  exit 1
fi
