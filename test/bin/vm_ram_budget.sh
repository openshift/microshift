#!/bin/bash
#
# Guest RAM admission budget for scenario VMs.
#
# This file is sourced by scenario.sh and ci_phase_boot_and_test.sh after
# common.sh. The functions that reserve, charge and release guest RAM do
# nothing unless the budget is enabled (VM_RAM_BUDGET_MIB, which
# ci_phase_boot_and_test.sh only sets for the lanes matched by
# vm_ram_budget_lane) and the scenario runs with the create-run-shutdown
# action (VM_RAM_MANAGED_SCENARIO).
#
# The budget covers the RAM configured for libvirt guests (virt-install
# --memory). It does not cover QEMU or other hypervisor overhead, which must
# be monitored separately (see vm_ram_sampler_start).
#
# How the budget is enforced:
# - A scenario reserves the RAM of all its VMs, computed from the launch_vm
#   arguments in the scenario file, before creating any of them. When the
#   budget does not have room, the scenario waits for a bounded time and then
#   fails with a diagnostic report. Waiting scenarios are not queued: the
#   first one that fits when RAM is released is admitted, so a large request
#   can wait longer than smaller ones.
# - launch_vm charges every VM against the scenario reservation before the VM
#   is created. A VM that does not fit the reservation is only created when
#   the budget has room for the difference; it never waits.
# - When the scenario exits, after its diagnostics were collected, its VMs are
#   powered off. Their RAM is only returned to the budget once libvirt shows
#   them as shut off or removed. VMs in any other state, or whose state cannot
#   be read, stay counted until a later check confirms they are off.
# - All the reads and updates of the shared ledger are serialized with flock.

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script must be sourced, not executed."
    exit 1
fi

# The aggregate configured RAM of running or starting guests must never exceed
# this value in a job (bytes).
VM_RAM_HARD_CAP_BYTES=120000000000
# The scheduling budget used when the enforcement is enabled: 108 GiB
# shellcheck disable=SC2034  # used by ci_phase_boot_and_test.sh
VM_RAM_DEFAULT_BUDGET_MIB=110592
# Scenario sources for which the budget is enforced
VM_RAM_BUDGET_LANE_REGEX='scenarios-bootc/el[0-9]+/periodics'
# Scenario sources for which the guest RAM is sampled without enforcement
VM_RAM_OBSERVED_LANE_REGEX='scenarios-bootc/el[0-9]+/(periodics|releases)'

# Empty means that the budget is not enforced
VM_RAM_BUDGET_MIB="${VM_RAM_BUDGET_MIB:-}"
VM_RAM_BUDGET_DIR="${VM_RAM_BUDGET_DIR:-${IMAGEDIR}/vm-ram-budget}"
# Maximum time a scenario waits for the budget to have room (seconds)
VM_RAM_BUDGET_WAIT_TIMEOUT="${VM_RAM_BUDGET_WAIT_TIMEOUT:-1800}"
# Time between two admission attempts (seconds)
VM_RAM_BUDGET_POLL_INTERVAL="${VM_RAM_BUDGET_POLL_INTERVAL:-15}"
# Maximum time to wait for the ledger lock (seconds)
VM_RAM_LOCK_TIMEOUT="${VM_RAM_LOCK_TIMEOUT:-60}"
# Maximum duration of a single virsh command (seconds)
VM_RAM_VIRSH_TIMEOUT="${VM_RAM_VIRSH_TIMEOUT:-120}"
# Maximum time to wait for a VM to be shown as shut off after a power off (seconds)
VM_RAM_SHUTDOWN_VERIFY_TIMEOUT="${VM_RAM_SHUTDOWN_VERIFY_TIMEOUT:-180}"
# Time between two VM state checks while waiting for a power off (seconds)
VM_RAM_VERIFY_INTERVAL="${VM_RAM_VERIFY_INTERVAL:-5}"
# Time between two guest RAM samples (seconds)
VM_RAM_SAMPLE_INTERVAL="${VM_RAM_SAMPLE_INTERVAL:-30}"

_VM_RAM_BYTES_PER_MIB=1048576
# Exit code of a locked section that could not get the lock (EX_TEMPFAIL)
_VM_RAM_LOCK_TIMEOUT_RC=75
# Exit code of a locked section that could not open the lock file (EX_IOERR)
_VM_RAM_LOCK_OPEN_RC=74

# Ledger records, one per line, tab-separated:
#   type  scenario  vm  mib  state  owner_pid  epoch
# S - RAM reserved by a scenario (vm is "-")
# V - RAM charged by a VM of a scenario; the sum of the V records of a
#     scenario never exceeds its S record
# X - VM that was already running when the budget was initialized
# The held RAM is the sum of the S and X records.

## Lane selection

# Return 0 if the guest RAM budget must be enforced for the scenario sources
vm_ram_budget_lane() {
    [[ "${1}" =~ ${VM_RAM_BUDGET_LANE_REGEX} ]]
}

# Return 0 if the guest RAM must be sampled for the scenario sources
vm_ram_observed_lane() {
    [[ "${1}" =~ ${VM_RAM_OBSERVED_LANE_REGEX} ]]
}

vm_ram_budget_enabled() {
    [ -n "${VM_RAM_BUDGET_MIB:-}" ]
}

# Return 0 if the current scenario process must reserve, charge and reclaim
# guest RAM. The create-run-shutdown action sets VM_RAM_MANAGED_SCENARIO.
vm_ram_scenario_managed() {
    vm_ram_budget_enabled && [ "${VM_RAM_MANAGED_SCENARIO:-false}" = "true" ]
}

## Helpers

# Validate a positive amount of MiB without leading zeros (bash would
# otherwise read it as an octal number)
_vm_ram_valid_mib() {
    [[ "${1}" =~ ^[1-9][0-9]{0,8}$ ]]
}

vm_ram_budget_validate() {
    local -r budget="${VM_RAM_BUDGET_MIB:-}"

    if ! _vm_ram_valid_mib "${budget}"; then
        error "VM_RAM_BUDGET_MIB must be a positive number of MiB, got '${budget}'"
        return 1
    fi
    if [ $(( budget * _VM_RAM_BYTES_PER_MIB )) -gt "${VM_RAM_HARD_CAP_BYTES}" ]; then
        error "VM_RAM_BUDGET_MIB=${budget} MiB exceeds the hard cap of ${VM_RAM_HARD_CAP_BYTES} bytes"
        return 1
    fi
    return 0
}

_vm_ram_now() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

_vm_ram_virsh() {
    timeout --kill-after=10 "${VM_RAM_VIRSH_TIMEOUT}" sudo virsh "$@" </dev/null
}

_vm_ram_pid_alive() {
    [[ "${1}" =~ ^[0-9]+$ ]] && kill -0 "${1}" 2>/dev/null
}

_vm_ram_require_ledger() {
    if [ ! -f "${VM_RAM_BUDGET_DIR}/ledger" ]; then
        error "The guest RAM budget is enabled but ${VM_RAM_BUDGET_DIR} was not initialized by vm_ram_budget_init"
        return 1
    fi
}

# Run the arguments as a command while holding the exclusive ledger lock.
# The command runs in a subshell, so it can only return data on stdout.
_vm_ram_locked() {
    (
        if ! exec 9>>"${VM_RAM_BUDGET_DIR}/ledger.lock"; then
            echo "ERROR: Cannot open the guest RAM ledger lock in ${VM_RAM_BUDGET_DIR}" >&2
            exit "${_VM_RAM_LOCK_OPEN_RC}"
        fi
        if ! flock -w "${VM_RAM_LOCK_TIMEOUT}" 9; then
            echo "ERROR: Timed out after ${VM_RAM_LOCK_TIMEOUT}s waiting for the guest RAM ledger lock" >&2
            exit "${_VM_RAM_LOCK_TIMEOUT_RC}"
        fi
        "$@"
    )
}

# Print the held RAM of a ledger file ("-" for stdin)
_vm_ram_held() {
    awk -F'\t' '$1 == "S" || $1 == "X" { s += $4 } END { print s + 0 }' "${1:-${VM_RAM_BUDGET_DIR}/ledger}"
}

# The functions below are only called while holding the ledger lock

# Rewrite the ledger through the awk program given as arguments
_vm_ram_ledger_update() {
    local -r tmp="${VM_RAM_BUDGET_DIR}/ledger.tmp.${BASHPID}"
    awk -F'\t' -v OFS='\t' "$@" "${VM_RAM_BUDGET_DIR}/ledger" > "${tmp}" && \
        mv -f "${tmp}" "${VM_RAM_BUDGET_DIR}/ledger"
}

# Arguments: event scenario vm mib detail
# The held RAM is recorded after the event was applied to the ledger
_vm_ram_event() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$(_vm_ram_now)" "${1}" "${2}" "${3}" "${4}" "$(_vm_ram_held)" "${5:-}" \
        >> "${VM_RAM_BUDGET_DIR}/events.log"
}

# Arguments: scenario mib owner_pid
_vm_ram_add_reservation() {
    printf 'S\t%s\t-\t%s\tadmitted\t%s\t%s\n' "${1}" "${2}" "${3}" "$(date +%s)" >> "${VM_RAM_BUDGET_DIR}/ledger"
}

# Print the reservation of a scenario owner, or nothing
_vm_ram_reserved() {
    awk -F'\t' -v s="${1}" -v p="${2}" '$1 == "S" && $2 == s && $6 == p { print $4; exit }' \
        "${VM_RAM_BUDGET_DIR}/ledger"
}

# Print the RAM charged by the VMs of a scenario owner
_vm_ram_charged() {
    awk -F'\t' -v s="${1}" -v p="${2}" '$1 == "V" && $2 == s && $6 == p { c += $4 } END { print c + 0 }' \
        "${VM_RAM_BUDGET_DIR}/ledger"
}

# Set the reservation of a scenario owner to the RAM still charged by its VMs,
# or remove it when no VM is left
# shellcheck disable=SC2016  # single-quoted awk programs
_vm_ram_shrink_reservation() {
    local -r scenario="${1}"
    local -r pid="${2}"
    local -r state="${3}"
    local charged
    charged="$(_vm_ram_charged "${scenario}" "${pid}")"

    if [ "${charged}" -eq 0 ]; then
        _vm_ram_ledger_update -v s="${scenario}" -v p="${pid}" '!($1 == "S" && $2 == s && $6 == p)'
    else
        _vm_ram_ledger_update -v s="${scenario}" -v p="${pid}" -v m="${charged}" -v st="${state}" \
            '$1 == "S" && $2 == s && $6 == p { $4 = m; $5 = st } { print }'
    fi
}

# Arguments: scenario mib owner_pid waited_seconds
# Returns 0 when admitted, 1 when the budget has no room and 2 when the
# ledger cannot be updated
_vm_ram_try_admit() {
    local -r scenario="${1}"
    local -r mib="${2}"
    local -r pid="${3}"
    local -r waited="${4}"
    local held

    if [ -n "$(_vm_ram_reserved "${scenario}" "${pid}")" ]; then
        return 0
    fi
    held="$(_vm_ram_held)" || return 2
    if [ $(( held + mib )) -gt "${VM_RAM_BUDGET_MIB}" ]; then
        return 1
    fi
    _vm_ram_add_reservation "${scenario}" "${mib}" "${pid}" || return 2
    _vm_ram_event "admit" "${scenario}" "-" "${mib}" "waited=${waited}s"
    return 0
}

# Arguments: scenario vm mib owner_pid
# Returns 0 when charged, 1 when the budget has no room and 2 when the
# ledger cannot be updated
# shellcheck disable=SC2016  # single-quoted awk programs
_vm_ram_try_charge() {
    local -r scenario="${1}"
    local -r vm="${2}"
    local -r mib="${3}"
    local -r pid="${4}"
    local reserved
    local charged
    local held
    local delta

    # A VM name is only counted once, whatever scenario process charged it,
    # for example after a virt-install retry or when the VM already exists
    if awk -F'\t' -v v="${vm}" '$1 == "V" && $3 == v { f = 1 } END { exit !f }' "${VM_RAM_BUDGET_DIR}/ledger"; then
        return 0
    fi

    reserved="$(_vm_ram_reserved "${scenario}" "${pid}")"
    charged="$(_vm_ram_charged "${scenario}" "${pid}")"
    delta=$(( charged + mib - ${reserved:-0} ))
    if [ "${delta}" -gt 0 ]; then
        held="$(_vm_ram_held)" || return 2
        if [ $(( held + delta )) -gt "${VM_RAM_BUDGET_MIB}" ]; then
            _vm_ram_event "refuse" "${scenario}" "${vm}" "${mib}" "missing=${delta}"
            return 1
        fi
        if [ -n "${reserved}" ]; then
            _vm_ram_ledger_update -v s="${scenario}" -v p="${pid}" -v m="$(( reserved + delta ))" \
                '$1 == "S" && $2 == s && $6 == p { $4 = m } { print }' || return 2
        else
            _vm_ram_add_reservation "${scenario}" "${delta}" "${pid}" || return 2
        fi
        _vm_ram_event "topup" "${scenario}" "-" "${delta}" ""
    fi
    printf 'V\t%s\t%s\t%s\tcharged\t%s\t%s\n' "${scenario}" "${vm}" "${mib}" "${pid}" "$(date +%s)" \
        >> "${VM_RAM_BUDGET_DIR}/ledger" || return 2
    _vm_ram_event "charge" "${scenario}" "${vm}" "${mib}" ""
    return 0
}

# Print the VMs charged by a scenario owner
_vm_ram_owned_vms() {
    awk -F'\t' -v s="${1}" -v p="${2}" '$1 == "V" && $2 == s && $6 == p { print $3 }' \
        "${VM_RAM_BUDGET_DIR}/ledger"
}

# Arguments: scenario owner_pid [released_vm...]
# shellcheck disable=SC2016  # single-quoted awk programs
_vm_ram_finish_reclaim() {
    local -r scenario="${1}"
    local -r pid="${2}"
    shift 2
    local vm
    local mib

    for vm in "$@"; do
        mib="$(awk -F'\t' -v v="${vm}" -v p="${pid}" '$1 == "V" && $3 == v && $6 == p { print $4; exit }' \
            "${VM_RAM_BUDGET_DIR}/ledger")"
        _vm_ram_ledger_update -v v="${vm}" -v p="${pid}" '!($1 == "V" && $3 == v && $6 == p)' || return 1
        _vm_ram_event "release" "${scenario}" "${vm}" "${mib:-0}" ""
    done

    _vm_ram_ledger_update -v s="${scenario}" -v p="${pid}" \
        '$1 == "V" && $2 == s && $6 == p { $5 = "retained" } { print }' || return 1
    _vm_ram_shrink_reservation "${scenario}" "${pid}" "retained" || return 1
    while IFS=$'\t' read -r vm mib; do
        [ -n "${vm}" ] || continue
        _vm_ram_event "retain" "${scenario}" "${vm}" "${mib}" "power off not confirmed"
    done < <(awk -F'\t' -v s="${scenario}" -v p="${pid}" '$1 == "V" && $2 == s && $6 == p { print $3 "\t" $4 }' \
        "${VM_RAM_BUDGET_DIR}/ledger")
}

# Arguments: list of type:name:owner_pid records confirmed as off
# shellcheck disable=SC2016  # single-quoted awk programs
_vm_ram_reap_apply() {
    local record
    local type
    local name
    local pid
    local scenario
    local mib
    local remaining
    local -A scenarios=()

    for record in "$@"; do
        IFS=':' read -r type name pid <<< "${record}"
        read -r scenario mib < <(awk -F'\t' -v t="${type}" -v n="${name}" -v p="${pid}" \
            '$1 == t && $3 == n && $6 == p { print $2, $4; exit }' "${VM_RAM_BUDGET_DIR}/ledger") || continue
        _vm_ram_ledger_update -v t="${type}" -v n="${name}" -v p="${pid}" '!($1 == t && $3 == n && $6 == p)' || continue
        _vm_ram_event "reap" "${scenario}" "${name}" "${mib}" "confirmed off"
        if [ "${type}" = "V" ]; then
            scenarios["${scenario}:${pid}"]=1
        fi
    done

    # Return the unused reservations of the scenarios whose process is gone
    while IFS=$'\t' read -r scenario pid; do
        [ -n "${scenario}" ] || continue
        if ! _vm_ram_pid_alive "${pid}"; then
            scenarios["${scenario}:${pid}"]=1
        fi
    done < <(awk -F'\t' '$1 == "S" { print $2 "\t" $6 }' "${VM_RAM_BUDGET_DIR}/ledger")

    for record in "${!scenarios[@]}"; do
        scenario="${record%:*}"
        pid="${record##*:}"
        if _vm_ram_pid_alive "${pid}"; then
            continue
        fi
        mib="$(_vm_ram_reserved "${scenario}" "${pid}")"
        [ -n "${mib}" ] || continue
        _vm_ram_shrink_reservation "${scenario}" "${pid}" "retained" || continue
        remaining="$(_vm_ram_reserved "${scenario}" "${pid}")"
        if [ "${mib}" -ne "${remaining:-0}" ]; then
            _vm_ram_event "reap" "${scenario}" "-" "$(( mib - ${remaining:-0} ))" "unused reservation of a finished scenario"
        fi
    done
}

## VM state

# Print the configured RAM of a libvirt domain in MiB
_vm_ram_domain_mib() {
    local info
    info="$(_vm_ram_virsh dominfo "${1}")" || return 1
    awk '/^Max memory:/ && $4 == "KiB" { printf "%d\n", ($3 + 1023) / 1024; found = 1 } END { exit !found }' <<< "${info}"
}

# Print the name and the configured RAM in MiB of every running domain,
# with "unknown" when the RAM cannot be read. Fails if libvirt cannot list
# the domains.
_vm_ram_running_domains() {
    local domains
    local dom
    local mib

    domains="$(_vm_ram_virsh list --name)" || return 1
    for dom in ${domains}; do
        mib="$(_vm_ram_domain_mib "${dom}")" || mib="unknown"
        printf '%s\t%s\n' "${dom}" "${mib}"
    done
}

# Return 0 if the domain is shut off or does not exist, 1 if it is in any
# other state and 2 if its state cannot be read
_vm_ram_domain_is_off() {
    local -r name="${1}"
    local names
    local state

    if ! names="$(_vm_ram_virsh list --all --name)"; then
        return 2
    fi
    if ! grep -qxF -- "${name}" <<< "${names}"; then
        return 0
    fi
    if ! state="$(_vm_ram_virsh domstate "${name}")"; then
        return 2
    fi
    if [ "$(head -1 <<< "${state}")" = "shut off" ]; then
        return 0
    fi
    return 1
}

# Request a graceful power off, followed by a forced one, without waiting
_vm_ram_power_off() {
    local -r name="${1}"

    if _vm_ram_domain_is_off "${name}"; then
        return 0
    fi
    _vm_ram_virsh destroy --graceful "${name}" || true
    if _vm_ram_domain_is_off "${name}"; then
        return 0
    fi
    _vm_ram_virsh destroy "${name}" || true
}

# Wait until the domain is shut off or removed, at most the given seconds
_vm_ram_wait_off() {
    local -r name="${1}"
    local -r deadline=$(( $(date +%s) + ${2} ))

    while true; do
        if _vm_ram_domain_is_off "${name}"; then
            return 0
        fi
        if [ "$(date +%s)" -ge "${deadline}" ]; then
            return 1
        fi
        sleep "${VM_RAM_VERIFY_INTERVAL}"
    done
}

# Return the RAM of VMs left by scenario processes that are gone, once the VMs
# are confirmed as off. VMs retained after a failed power off are powered off
# again, as their scenario already collected its diagnostics. VMs of scenario
# processes that ended without reclaiming them are never powered off here.
_vm_ram_reap() {
    local snapshot
    local type
    local scenario
    local vm
    local mib
    local state
    local pid
    local epoch
    local confirmed=()

    snapshot="$(_vm_ram_locked cat "${VM_RAM_BUDGET_DIR}/ledger")" || return 0
    while IFS=$'\t' read -r type scenario vm mib state pid epoch; do
        case "${type}" in
        X)
            if _vm_ram_domain_is_off "${vm}"; then
                confirmed+=("X:${vm}:${pid}")
            fi
            ;;
        V)
            if _vm_ram_pid_alive "${pid}"; then
                continue
            fi
            if [ "${state}" = "retained" ]; then
                _vm_ram_power_off "${vm}"
            fi
            if _vm_ram_domain_is_off "${vm}"; then
                confirmed+=("V:${vm}:${pid}")
            fi
            ;;
        esac
    done <<< "${snapshot}"

    _vm_ram_locked _vm_ram_reap_apply "${confirmed[@]}" || true
}

# Print the state of the budget, the ledger and the libvirt domains
_vm_ram_budget_report() {
    local -r now="$(date +%s)"
    local snapshot
    local held
    local type
    local scenario
    local vm
    local mib
    local state
    local pid
    local epoch
    local alive
    local names
    local name

    snapshot="$(_vm_ram_locked cat "${VM_RAM_BUDGET_DIR}/ledger")" || snapshot=""
    held="$(_vm_ram_held - <<< "${snapshot}")"

    echo "Guest RAM budget report"
    echo "  hard cap: ${VM_RAM_HARD_CAP_BYTES} bytes, budget: ${VM_RAM_BUDGET_MIB} MiB, held: ${held} MiB, free: $(( VM_RAM_BUDGET_MIB - held )) MiB"
    echo "  ledger (type scenario vm MiB state owner_pid owner_alive age_s):"
    while IFS=$'\t' read -r type scenario vm mib state pid epoch; do
        [ -n "${type}" ] || continue
        alive="no"
        if _vm_ram_pid_alive "${pid}"; then
            alive="yes"
        fi
        printf '    %s %s %s %s %s %s %s %s\n' "${type}" "${scenario}" "${vm}" "${mib}" "${state}" "${pid}" "${alive}" "$(( now - epoch ))"
    done <<< "${snapshot}"

    echo "  libvirt domains (name state max_memory_MiB):"
    if ! names="$(_vm_ram_virsh list --all --name)"; then
        echo "    failed to list the libvirt domains"
        return 0
    fi
    for name in ${names}; do
        if state="$(_vm_ram_virsh domstate "${name}" 2>/dev/null)"; then
            state="$(head -1 <<< "${state}")"
        else
            state="unknown"
        fi
        mib="$(_vm_ram_domain_mib "${name}" 2>/dev/null)" || mib="unknown"
        printf '    %s %s %s\n' "${name}" "${state:-unknown}" "${mib}"
    done
}

## Public functions

# Initialize the budget for a job and count the VMs already running.
# Arguments: directory with the scenarios to run, for the demand report
# (may be empty)
vm_ram_budget_init() {
    vm_ram_budget_enabled || return 0
    vm_ram_budget_validate || return 1

    local -r scenario_dir="${1:-}"
    local running
    local dom
    local mib
    local total=0
    local count=0

    rm -rf "${VM_RAM_BUDGET_DIR:?}"
    mkdir -p "${VM_RAM_BUDGET_DIR}"
    : > "${VM_RAM_BUDGET_DIR}/ledger"
    : > "${VM_RAM_BUDGET_DIR}/events.log"

    if ! running="$(_vm_ram_running_domains)"; then
        error "Failed to list the running libvirt domains for the guest RAM budget"
        return 1
    fi
    while IFS=$'\t' read -r dom mib; do
        [ -n "${dom}" ] || continue
        if [ "${mib}" = "unknown" ]; then
            error "Failed to read the configured RAM of the running domain ${dom}"
            return 1
        fi
        if ! printf 'X\t-\t%s\t%s\texternal\t-\t%s\n' "${dom}" "${mib}" "$(date +%s)" >> "${VM_RAM_BUDGET_DIR}/ledger"; then
            error "Failed to write the guest RAM ledger"
            return 1
        fi
        total=$(( total + mib ))
        count=$(( count + 1 ))
    done <<< "${running}"
    _vm_ram_locked _vm_ram_event "init" "-" "-" "${total}" \
        "budget=${VM_RAM_BUDGET_MIB}MiB cap=${VM_RAM_HARD_CAP_BYTES}B running_guests=${count}"

    echo "Guest RAM budget: ${VM_RAM_BUDGET_MIB} MiB, hard cap: ${VM_RAM_HARD_CAP_BYTES} bytes"
    echo "Guest RAM of the ${count} VMs already running: ${total} MiB"
    if [ -n "${scenario_dir}" ] && [ -d "${scenario_dir}" ]; then
        local f
        local demand
        local demand_total=0
        echo "Static guest RAM demand of the scenarios (from the launch_vm arguments):"
        for f in "${scenario_dir}"/*.sh; do
            [ -f "${f}" ] || continue
            demand="$(vm_ram_scenario_demand_mib "${f}")"
            demand_total=$(( demand_total + demand ))
            printf '  %8d MiB  %s\n' "${demand}" "$(basename "${f}" .sh)"
        done
        printf '  %8d MiB  total\n' "${demand_total}"
    fi
}

# Print the guest RAM a scenario file needs, from its launch_vm arguments.
# Only single-line launch_vm calls are read. A --vm_memory value that is not
# a literal number is counted with the default size. VMs that are not found
# this way (line continuations, loops, helper functions) are still charged
# when launched, but then only start if the budget has room, without waiting.
vm_ram_scenario_demand_mib() {
    local -r script="${1}"

    awk -v def="${VM_DEFAULT_MEMORY_MIB:?}" -v file="${script}" '
        /^[[:space:]]*launch_vm([[:space:]]|$)/ {
            mib = def
            for (i = 2; i <= NF; i++) {
                if ($i != "--vm_memory") {
                    continue
                }
                value = (i < NF) ? $(i + 1) : ""
                gsub(/["\047]/, "", value)
                if (value ~ /^[1-9][0-9]*$/) {
                    mib = value
                } else {
                    printf("WARNING: %s:%d: cannot read the --vm_memory value, counting %d MiB until the VM is launched\n", file, NR, def) > "/dev/stderr"
                }
            }
            total += mib
        }
        END { print total + 0 }
    ' "${script}"
}

# Reserve the guest RAM of all the VMs of a scenario, waiting for a bounded
# time when the budget does not have room.
# Arguments: scenario scenario_script
# Returns 0 when admitted, 1 on timeout or error and 2 if the scenario can
# never fit.
vm_ram_admit_scenario() {
    vm_ram_scenario_managed || return 0

    local -r scenario="${1}"
    local -r script="${2}"
    local -r start="$(date +%s)"
    local -r deadline=$(( start + VM_RAM_BUDGET_WAIT_TIMEOUT ))
    local mib
    local rc
    local attempt
    local deferred=false

    _vm_ram_require_ledger || return 1
    if ! mib="$(vm_ram_scenario_demand_mib "${script}")"; then
        error "Failed to compute the guest RAM demand of ${script}"
        return 1
    fi
    if [ "${mib}" -gt "${VM_RAM_BUDGET_MIB}" ]; then
        error "Scenario ${scenario} needs ${mib} MiB of guest RAM, more than the budget of ${VM_RAM_BUDGET_MIB} MiB"
        _vm_ram_locked _vm_ram_event "reject" "${scenario}" "-" "${mib}" "larger than the budget" || true
        _vm_ram_budget_report
        return 2
    fi

    while true; do
        # Only look for RAM to reclaim when the budget has no room
        for attempt in try reap-and-try; do
            if [ "${attempt}" = "reap-and-try" ]; then
                _vm_ram_reap
            fi
            rc=0
            _vm_ram_locked _vm_ram_try_admit "${scenario}" "${mib}" "$$" "$(( $(date +%s) - start ))" || rc=$?
            case "${rc}" in
            0)
                echo "Admitted ${scenario}: ${mib} MiB of guest RAM after waiting $(( $(date +%s) - start ))s"
                return 0
                ;;
            1|"${_VM_RAM_LOCK_TIMEOUT_RC}")
                ;;
            *)
                error "Failed to update the guest RAM ledger in ${VM_RAM_BUDGET_DIR} for ${scenario}"
                return 1
                ;;
            esac
        done
        if ! "${deferred}"; then
            deferred=true
            echo "Waiting up to ${VM_RAM_BUDGET_WAIT_TIMEOUT}s for ${mib} MiB of guest RAM for ${scenario}"
            _vm_ram_locked _vm_ram_event "defer" "${scenario}" "-" "${mib}" "" || true
        fi
        if [ "$(date +%s)" -ge "${deadline}" ]; then
            error "Scenario ${scenario} was not admitted: ${mib} MiB of guest RAM did not become available in the budget of ${VM_RAM_BUDGET_MIB} MiB within ${VM_RAM_BUDGET_WAIT_TIMEOUT}s"
            _vm_ram_locked _vm_ram_event "timeout" "${scenario}" "-" "${mib}" "waited=$(( $(date +%s) - start ))s" || true
            _vm_ram_budget_report
            return 1
        fi
        sleep "${VM_RAM_BUDGET_POLL_INTERVAL}"
    done
}

# Charge the RAM of a VM to the current scenario before the VM is created.
# Arguments: scenario full_vmname mib
vm_ram_charge_vm() {
    vm_ram_scenario_managed || return 0

    local -r scenario="${1}"
    local -r vm="${2}"
    local -r mib="${3}"
    local rc=0

    _vm_ram_require_ledger || return 1
    if ! _vm_ram_valid_mib "${mib}"; then
        error "Invalid VM memory size '${mib}' for ${vm}: expected a positive number of MiB"
        return 1
    fi
    _vm_ram_locked _vm_ram_try_charge "${scenario}" "${vm}" "${mib}" "$$" || rc=$?
    case "${rc}" in
    0)
        return 0
        ;;
    1)
        error "Not enough guest RAM budget to launch ${vm} with ${mib} MiB beyond the reservation of ${scenario}"
        _vm_ram_budget_report
        ;;
    "${_VM_RAM_LOCK_TIMEOUT_RC}")
        error "Could not charge ${vm}: timed out waiting for the guest RAM ledger lock"
        ;;
    *)
        error "Could not charge ${vm}: failed to update the guest RAM ledger in ${VM_RAM_BUDGET_DIR}"
        ;;
    esac
    return 1
}

# Power off the VMs of a scenario and return the RAM of the VMs confirmed as
# off. Must only be called after the scenario diagnostics were collected.
# VMs that cannot be confirmed as off stay counted.
# Arguments: scenario
vm_ram_reclaim_scenario() {
    vm_ram_scenario_managed || return 0

    local -r scenario="${1}"
    local vms
    local vm
    local released=()
    local retained=()

    _vm_ram_require_ledger || return 1
    if ! vms="$(_vm_ram_locked _vm_ram_owned_vms "${scenario}" "$$")"; then
        # Ledger rewrites are atomic, so the VMs can still be read to power
        # them off. Their RAM is returned by a later admission check once
        # they are confirmed off.
        echo "WARNING: Reading the guest RAM ledger without its lock to power off the VMs of ${scenario}"
        vms="$(_vm_ram_owned_vms "${scenario}" "$$")" || vms=""
    fi
    for vm in ${vms}; do
        _vm_ram_power_off "${vm}"
        if _vm_ram_wait_off "${vm}" "${VM_RAM_SHUTDOWN_VERIFY_TIMEOUT}"; then
            released+=("${vm}")
        else
            retained+=("${vm}")
        fi
    done
    if ! _vm_ram_locked _vm_ram_finish_reclaim "${scenario}" "$$" "${released[@]}"; then
        error "Failed to update the guest RAM ledger for ${scenario}; its guest RAM is returned by a later admission check once its VMs are confirmed off"
    fi

    if [ "${#retained[@]}" -gt 0 ]; then
        echo "WARNING: Could not confirm that ${retained[*]} powered off; their guest RAM stays reserved"
    fi
    mkdir -p "${SCENARIO_INFO_DIR}/${scenario}"
    awk -F'\t' -v s="${scenario}" '$3 == s' "${VM_RAM_BUDGET_DIR}/events.log" \
        > "${SCENARIO_INFO_DIR}/${scenario}/vm-ram-budget.log" || true
    return 0
}

## Sampling

# Print one sample of the configured RAM of the running guests and,
# separately, of the hypervisor memory state
_vm_ram_sample() {
    local running
    local dom
    local mib
    local guests=0
    local guest_mib=0
    local mem_available="na"
    local psi_some="na"
    local psi_full="na"
    local qemu_rss="na"

    if running="$(_vm_ram_running_domains)"; then
        while IFS=$'\t' read -r dom mib; do
            [ -n "${dom}" ] || continue
            guests=$(( guests + 1 ))
            if [ "${mib}" != "unknown" ]; then
                guest_mib=$(( guest_mib + mib ))
            fi
        done <<< "${running}"
    else
        guests="na"
        guest_mib="na"
    fi
    if [ -r /proc/meminfo ]; then
        mem_available="$(awk '/^MemAvailable:/ { printf "%d", $2 / 1024 }' /proc/meminfo)"
    fi
    if [ -r /proc/pressure/memory ]; then
        psi_some="$(awk '$1 == "some" { sub("avg10=", "", $2); print $2 }' /proc/pressure/memory)"
        psi_full="$(awk '$1 == "full" { sub("avg10=", "", $2); print $2 }' /proc/pressure/memory)"
    fi
    if command -v ps &>/dev/null; then
        qemu_rss="$(ps -eo comm=,rss= | awk '$1 ~ /^qemu/ { s += $2 } END { printf "%d", s / 1024 }')"
    fi
    printf '%s\tguests=%s\tguest_mib=%s\thost_mem_available_mib=%s\tpsi_some_avg10=%s\tpsi_full_avg10=%s\tqemu_rss_mib=%s\n' \
        "$(_vm_ram_now)" "${guests}" "${guest_mib}" "${mem_available}" "${psi_some}" "${psi_full}" "${qemu_rss}"
}

# Sample until stopped or until the parent shell is gone
_vm_ram_sampler_loop() {
    local -r parent_pid="${1}"

    set +ex
    while kill -0 "${parent_pid}" 2>/dev/null; do
        _vm_ram_sample >> "${VM_RAM_BUDGET_DIR}/samples.log"
        sleep "${VM_RAM_SAMPLE_INTERVAL}"
    done
}

# Start sampling the configured RAM of the running guests in the background
vm_ram_sampler_start() {
    mkdir -p "${VM_RAM_BUDGET_DIR}"
    : > "${VM_RAM_BUDGET_DIR}/samples.log"
    _vm_ram_sampler_loop "$$" &>/dev/null &
    VM_RAM_SAMPLER_PID=$!
}

vm_ram_sampler_stop() {
    if [ -n "${VM_RAM_SAMPLER_PID:-}" ]; then
        kill "${VM_RAM_SAMPLER_PID}" 2>/dev/null || true
        wait "${VM_RAM_SAMPLER_PID}" 2>/dev/null || true
        VM_RAM_SAMPLER_PID=""
    fi
}

# Print the budget events and the sample statistics of the job
vm_ram_budget_summary() {
    local -r events="${VM_RAM_BUDGET_DIR}/events.log"
    local -r samples="${VM_RAM_BUDGET_DIR}/samples.log"

    if vm_ram_budget_enabled && [ -f "${events}" ]; then
        echo "Guest RAM budget summary (budget ${VM_RAM_BUDGET_MIB} MiB, hard cap ${VM_RAM_HARD_CAP_BYTES} bytes)"
        awk -F'\t' '
            $6 + 0 > peak { peak = $6 + 0 }
            $2 == "admit" { admitted++; w = $7; sub("waited=", "", w); sub("s$", "", w); if (w + 0 > maxwait) { maxwait = w + 0 } }
            $2 == "defer" { deferred++ }
            $2 == "timeout" || $2 == "reject" { failed++ }
            $2 == "refuse" { refused++ }
            $2 == "retain" { retained++ }
            END {
                printf "  peak reserved guest RAM: %d MiB\n", peak
                printf "  admitted scenarios: %d, deferred: %d, max wait: %ds, admission failures: %d, refused VM launches: %d, retain events: %d\n", admitted, deferred, maxwait, failed, refused, retained
            }' "${events}"
        echo "  guest RAM still counted at the end of the job (type scenario vm MiB state owner_pid):"
        awk -F'\t' '{ printf "    %s %s %s %s %s %s\n", $1, $2, $3, $4, $5, $6; n++ } END { if (!n) print "    none" }' \
            "${VM_RAM_BUDGET_DIR}/ledger"
        echo "  events (time event scenario vm MiB held_MiB detail):"
        sed 's/^/    /' "${events}"
    fi

    if [ -s "${samples}" ]; then
        echo "Guest RAM samples (libvirt configured RAM of running guests; host memory values are separate)"
        awk -F'\t' '
            {
                for (i = 2; i <= NF; i++) {
                    split($i, kv, "=")
                    v[kv[1]] = kv[2]
                }
                n++
                if (v["guests"] + 0 > guests) { guests = v["guests"] + 0 }
                if (v["guest_mib"] + 0 > guest_mib) { guest_mib = v["guest_mib"] + 0 }
                if (v["host_mem_available_mib"] != "na" && (min_avail == "" || v["host_mem_available_mib"] + 0 < min_avail)) { min_avail = v["host_mem_available_mib"] + 0 }
                if (v["psi_some_avg10"] + 0 > psi_some) { psi_some = v["psi_some_avg10"] + 0 }
                if (v["psi_full_avg10"] + 0 > psi_full) { psi_full = v["psi_full_avg10"] + 0 }
                if (v["qemu_rss_mib"] + 0 > qemu_rss) { qemu_rss = v["qemu_rss_mib"] + 0 }
            }
            END {
                printf "  samples: %d, peak running guests: %d, peak guest RAM: %d MiB\n", n, guests, guest_mib
                printf "  host: min MemAvailable: %s MiB, max memory PSI avg10 some/full: %.2f/%.2f, peak qemu RSS: %d MiB\n", (min_avail == "" ? "na" : min_avail), psi_some, psi_full, qemu_rss
            }' "${samples}"
    fi
    return 0
}
