#!/bin/bash
#
# Tests for test/bin/vm_ram_budget.sh and its integration points.
#
# The tests use fake virsh and sudo commands backed by state files, so they
# need neither libvirt nor root access. Scenario processes are simulated by
# child bash processes to exercise the locking and the owner liveness checks.
#
# Usage: test/bin/tests/vm_ram_budget_test.sh
# Set VM_RAM_TEST_SEED to reproduce the random hold times of a run.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$(dirname "${TESTS_DIR}")"
WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/vm-ram-budget-test.XXXXXXXX")"
OBSERVER_PID=""
CHILD_PIDS=()

# Stop the background processes that are still running before removing the
# work directory
cleanup() {
    local pids
    # A second interrupt must not stop the cleanup half way
    trap '' INT TERM
    pids="$(jobs -p)"
    if [ -n "${pids}" ]; then
        # shellcheck disable=SC2086  # one PID per word
        kill ${pids} 2>/dev/null || true
        wait 2>/dev/null || true
    fi
    rm -rf "${WORKDIR}"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# common.sh is not sourced because it queries the host when loaded. Define
# what the budget library needs from it instead.
error() {
    echo "ERROR: $* [$(caller)]" 1>&2
}
TESTDIR="$(dirname "${BIN_DIR}")"
export IMAGEDIR="${WORKDIR}/images"
# Use the default VM RAM defined in common.sh
VM_DEFAULT_MEMORY_MIB="$(awk -F'=' '/^VM_DEFAULT_MEMORY_MIB=/ { print $2 }' "${BIN_DIR}/common.sh")"
export VM_DEFAULT_MEMORY_MIB
# shellcheck source=test/bin/vm_ram_budget.sh
source "${BIN_DIR}/vm_ram_budget.sh"

export BIN_DIR
export VM_RAM_BUDGET_POLL_INTERVAL=0.2
export VM_RAM_VERIFY_INTERVAL=0.05
export VM_RAM_SHUTDOWN_VERIFY_TIMEOUT=1
export VM_RAM_VIRSH_TIMEOUT=2
export VM_RAM_LOCK_TIMEOUT=30
# Admissions that must succeed get their RAM within seconds, so a regression
# fails quickly; the concurrent cases use a generous timeout as the test may
# run on a busy machine, and the cases expecting a timeout set a short one
export VM_RAM_BUDGET_WAIT_TIMEOUT=30
CONCURRENT_WAIT_TIMEOUT=600
SEED="${VM_RAM_TEST_SEED:-$$}"
RANDOM="${SEED}"

## Fake commands

mkdir -p "${WORKDIR}/bin" "${WORKDIR}/fixtures"

cat > "${WORKDIR}/bin/sudo" <<'EOF'
#!/bin/bash
exec "$@"
EOF

# Domains are FAKE_VIRSH_DIR/domains/<name>.state (libvirt state) and
# <name>.kib (configured memory). A <name>.destroy file containing "fail"
# makes the power off fail. The fail-list and hang-domstate files in
# FAKE_VIRSH_DIR simulate libvirt errors.
cat > "${WORKDIR}/bin/virsh" <<'EOF'
#!/bin/bash
set -euo pipefail
d="${FAKE_VIRSH_DIR}"
domains="${d}/domains"
echo "$*" >> "${d}/calls.log"
cmd="${1:-}"
shift || true

set_state() {
    echo "${2}" > "${domains}/${1}.state.tmp.$$"
    mv -f "${domains}/${1}.state.tmp.$$" "${domains}/${1}.state"
}

case "${cmd}" in
list)
    if [ -e "${d}/fail-list" ]; then
        echo "error: failed to connect to the hypervisor" >&2
        exit 1
    fi
    all=false
    for arg in "$@"; do
        [ "${arg}" = "--all" ] && all=true
    done
    for f in "${domains}"/*.state; do
        [ -e "${f}" ] || continue
        if "${all}" || [ "$(cat "${f}")" != "shut off" ]; then
            basename "${f}" .state
        fi
    done
    echo ""
    ;;
domstate)
    if [ -e "${d}/hang-domstate" ]; then
        sleep 30
    fi
    if [ ! -e "${domains}/${1}.state" ]; then
        echo "error: failed to get domain '${1}'" >&2
        exit 1
    fi
    cat "${domains}/${1}.state"
    echo ""
    ;;
dominfo)
    if [ ! -e "${domains}/${1}.state" ]; then
        echo "error: failed to get domain '${1}'" >&2
        exit 1
    fi
    echo "Name:           ${1}"
    echo "State:          $(cat "${domains}/${1}.state")"
    echo "Max memory:     $(cat "${domains}/${1}.kib") KiB"
    ;;
destroy)
    name="${*: -1}"
    if [ -f "${VM_RAM_BUDGET_DIR}/ledger" ]; then
        echo "charged-at-destroy ${name} $(awk -F'\t' -v v="${name}" '$1 == "V" && $3 == v { c++ } END { print c + 0 }' "${VM_RAM_BUDGET_DIR}/ledger")" >> "${d}/calls.log"
    fi
    if [ "$(cat "${domains}/${name}.destroy" 2>/dev/null || true)" = "fail" ]; then
        echo "error: failed to destroy domain '${name}'" >&2
        exit 1
    fi
    set_state "${name}" "shut off"
    ;;
*)
    echo "fake virsh: unsupported command '${cmd}'" >&2
    exit 1
    ;;
esac
EOF

# A simulated scenario process.
# Arguments: scenario scenario_script hold_seconds mode vm:mib...
# Modes: normal (reclaim on exit), fail-shutdown (the power off fails),
# crash (exit without reclaiming), admit-only (exit before launching VMs)
cat > "${WORKDIR}/child.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
error() {
    echo "ERROR: $* [$(caller)]" 1>&2
}
source "${BIN_DIR}/vm_ram_budget.sh"
SCENARIO="${1}"
script="${2}"
hold="${3}"
mode="${4}"
shift 4
VM_RAM_MANAGED_SCENARIO=true

vm_ram_admit_scenario "${SCENARIO}" "${script}" || exit "$?"
if [ "${mode}" = "admit-only" ]; then
    exit 0
fi
for spec in "$@"; do
    vm="${spec%:*}"
    mib="${spec#*:}"
    vm_ram_charge_vm "${SCENARIO}" "${vm}" "${mib}"
    echo $(( mib * 1024 )) > "${FAKE_VIRSH_DIR}/domains/${vm}.kib"
    echo "running" > "${FAKE_VIRSH_DIR}/domains/${vm}.state.tmp.$$"
    mv -f "${FAKE_VIRSH_DIR}/domains/${vm}.state.tmp.$$" "${FAKE_VIRSH_DIR}/domains/${vm}.state"
    if [ "${mode}" = "fail-shutdown" ]; then
        echo "fail" > "${FAKE_VIRSH_DIR}/domains/${vm}.destroy"
    fi
done
sleep "${hold}"
if [ "${mode}" = "crash" ]; then
    exit 0
fi
vm_ram_reclaim_scenario "${SCENARIO}"
EOF

# A process that starts the sampler and exits without stopping it
# Arguments: file to write the sampler PID to
cat > "${WORKDIR}/sampler-child.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
error() {
    echo "ERROR: $* [$(caller)]" 1>&2
}
source "${BIN_DIR}/vm_ram_budget.sh"
VM_RAM_SAMPLE_INTERVAL=0.1
vm_ram_sampler_start
echo "${VM_RAM_SAMPLER_PID}" > "${1}"
sleep 0.5
EOF

export PATH="${WORKDIR}/bin:${PATH}"
chmod +x "${WORKDIR}/bin/sudo" "${WORKDIR}/bin/virsh" "${WORKDIR}/child.sh" "${WORKDIR}/sampler-child.sh"
CHILD="${WORKDIR}/child.sh"

cat > "${WORKDIR}/fixtures/one.sh" <<'EOF'
scenario_create_vms() {
    launch_vm rhel102-bootc
}
EOF
cat > "${WORKDIR}/fixtures/two.sh" <<'EOF'
scenario_create_vms() {
    launch_vm rhel102-bootc --vmname host1
    launch_vm rhel102-bootc --vmname host2
}
EOF
cat > "${WORKDIR}/fixtures/big.sh" <<'EOF'
scenario_create_vms() {
    launch_vm rhel102-bootc --fips --vm_vcpus 4 --vm_memory 8192
}
EOF
cat > "${WORKDIR}/fixtures/quoted.sh" <<'EOF'
scenario_create_vms() {
    launch_vm rhel102-bootc --vm_memory "6144"
}
EOF
cat > "${WORKDIR}/fixtures/variable.sh" <<'EOF'
scenario_create_vms() {
    launch_vm rhel102-bootc --vm_memory "${MEMORY}"
}
EOF
cat > "${WORKDIR}/fixtures/commented.sh" <<'EOF'
scenario_create_vms() {
    # launch_vm rhel102-bootc --vm_memory 8192
    launch_vm rhel102-bootc
}
EOF
cat > "${WORKDIR}/fixtures/none.sh" <<'EOF'
scenario_create_vms() {
    exit_if_image_not_found "missing"
}
EOF
FIXTURES="${WORKDIR}/fixtures"

## Helpers

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    echo "PASS: $*"
}

assert_eq() {
    [ "${1}" = "${2}" ] || fail "${3}: expected '${2}', got '${1}'"
}

now_ms() {
    echo $(( $(date +%s%N) / 1000000 ))
}

held() {
    _vm_ram_held
}

ledger_lines() {
    awk 'END { print NR }' "${VM_RAM_BUDGET_DIR}/ledger"
}

# Print the number of ledger records of a scenario
scenario_records() {
    awk -F'\t' -v s="${1}" '$2 == s { n++ } END { print n + 0 }' "${VM_RAM_BUDGET_DIR}/ledger"
}

count_events() {
    awk -F'\t' -v e="${1}" '$2 == e { n++ } END { print n + 0 }' "${VM_RAM_BUDGET_DIR}/events.log"
}

max_held() {
    awk -F'\t' '$6 + 0 > m { m = $6 + 0 } END { print m + 0 }' "${VM_RAM_BUDGET_DIR}/events.log"
}

# Return 0 if the process exists and is not a zombie
pid_running() {
    [ -e "/proc/${1}/status" ] && ! grep -q '^State:[[:space:]]*Z' "/proc/${1}/status" 2>/dev/null
}

# Arguments: name state [mib]
fake_domain() {
    echo $(( ${3:-${VM_DEFAULT_MEMORY_MIB}} * 1024 )) > "${FAKE_VIRSH_DIR}/domains/${1}.kib"
    echo "${2}" > "${FAKE_VIRSH_DIR}/domains/${1}.state.tmp"
    mv -f "${FAKE_VIRSH_DIR}/domains/${1}.state.tmp" "${FAKE_VIRSH_DIR}/domains/${1}.state"
}

# Start a simulated scenario process in the background.
# Arguments: log_file child_arguments...
start_child() {
    local -r log="${1}"
    shift
    "${CHILD}" "$@" > "${log}" 2>&1 &
    CHILD_PIDS+=("$!")
}

# Arguments: case_name budget_mib
setup_case() {
    local -r case_dir="${WORKDIR}/${1}"
    export VM_RAM_BUDGET_DIR="${case_dir}/budget"
    export FAKE_VIRSH_DIR="${case_dir}/virsh"
    export SCENARIO_INFO_DIR="${case_dir}/scenario-info"
    export VM_RAM_BUDGET_MIB="${2}"
    VM_RAM_MANAGED_SCENARIO=true
    mkdir -p "${FAKE_VIRSH_DIR}/domains" "${SCENARIO_INFO_DIR}"
    touch "${FAKE_VIRSH_DIR}/calls.log"
    vm_ram_budget_init "" > "${case_dir}/init.log"
}

# Record the maximum configured RAM of the fake domains that are not shut
# off, independently of the ledger, until stopped or until the test is gone
start_observer() {
    local -r out="${1}"
    local -r test_pid="$$"
    (
        set +e
        local max=0
        local sum
        local f
        while kill -0 "${test_pid}" 2>/dev/null; do
            sum=0
            for f in "${FAKE_VIRSH_DIR}"/domains/*.state; do
                [ -e "${f}" ] || continue
                if [ "$(cat "${f}" 2>/dev/null)" != "shut off" ]; then
                    sum=$(( sum + $(cat "${f%.state}.kib" 2>/dev/null || echo 0) ))
                fi
            done
            if [ "${sum}" -gt "${max}" ]; then
                max="${sum}"
                echo "${max}" > "${out}"
            fi
            sleep 0.01
        done
    ) &
    OBSERVER_PID=$!
}

stop_observer() {
    kill "${OBSERVER_PID}" 2>/dev/null || true
    wait "${OBSERVER_PID}" 2>/dev/null || true
    OBSERVER_PID=""
}

## Test cases

test_disabled_and_lane_selection() {
    local -r case_dir="${WORKDIR}/disabled"
    mkdir -p "${case_dir}/virsh/domains"
    : > "${case_dir}/virsh/calls.log"
    export FAKE_VIRSH_DIR="${case_dir}/virsh"
    export VM_RAM_BUDGET_DIR="${case_dir}/budget"
    export VM_RAM_BUDGET_MIB=""
    VM_RAM_MANAGED_SCENARIO=true
    vm_ram_budget_init "" || fail "init with the budget disabled"
    vm_ram_admit_scenario "disabled" "${FIXTURES}/one.sh" || fail "admission with the budget disabled"
    vm_ram_charge_vm "disabled" "disabled-host1" "not-a-number" || fail "charge with the budget disabled"
    vm_ram_reclaim_scenario "disabled" || fail "reclaim with the budget disabled"
    # Enabled budget, but not a create-run-shutdown scenario
    VM_RAM_BUDGET_MIB=4096
    VM_RAM_MANAGED_SCENARIO=false
    vm_ram_admit_scenario "disabled" "${FIXTURES}/big.sh" || fail "admission outside create-run-shutdown"
    vm_ram_charge_vm "disabled" "disabled-host1" "8192" || fail "charge outside create-run-shutdown"
    vm_ram_reclaim_scenario "disabled" || fail "reclaim outside create-run-shutdown"
    [ ! -e "${case_dir}/budget" ] || fail "disabled budget must not create its directory"
    assert_eq "$(wc -l < "${case_dir}/virsh/calls.log")" "0" "virsh calls with the budget disabled"

    local path
    for path in /home/u/microshift/test/scenarios-bootc/el10/periodics /home/u/microshift/test/scenarios-bootc/el9/periodics; do
        vm_ram_budget_lane "${path}" || fail "budget lane not selected for ${path}"
        vm_ram_observed_lane "${path}" || fail "observed lane not selected for ${path}"
    done
    for path in /home/u/microshift/test/scenarios-bootc/el10/releases /home/u/microshift/test/scenarios-bootc/el9/releases; do
        if vm_ram_budget_lane "${path}"; then
            fail "budget lane selected for ${path}"
        fi
        vm_ram_observed_lane "${path}" || fail "observed lane not selected for ${path}"
    done
    for path in /home/u/microshift/test/scenarios/periodics /home/u/microshift/test/scenarios/releases \
        /home/u/microshift/test/scenarios-bootc/upstream /home/u/microshift/test/scenarios-bootc/c2cc \
        /home/u/microshift/test/scenarios-rpm/el10/presubmits /home/u/microshift/test/scenarios-bootc/el10/presubmits; do
        if vm_ram_budget_lane "${path}" || vm_ram_observed_lane "${path}"; then
            fail "lane selected for ${path}"
        fi
    done
    pass "H1 disabled budget is a no-op and only bootc periodics enforce the budget"
}

test_budget_validation() {
    local value
    for value in 110592 114440 1; do
        VM_RAM_BUDGET_MIB="${value}" vm_ram_budget_validate 2>/dev/null || fail "budget ${value} must be accepted"
    done
    for value in 114441 0 -1 abc 0100 "" 1.5; do
        if VM_RAM_BUDGET_MIB="${value}" vm_ram_budget_validate 2>/dev/null; then
            fail "budget '${value}' must be rejected"
        fi
    done
    # The 108 GiB budget stays below the 120 GB hard cap
    assert_eq "${VM_RAM_HARD_CAP_BYTES}" "120000000000" "hard cap"
    assert_eq "${VM_RAM_DEFAULT_BUDGET_MIB}" "110592" "default budget"
    [ $(( VM_RAM_DEFAULT_BUDGET_MIB * _VM_RAM_BYTES_PER_MIB )) -le "${VM_RAM_HARD_CAP_BYTES}" ] || fail "default budget above the hard cap"

    setup_case init-failure 110592
    touch "${FAKE_VIRSH_DIR}/fail-list"
    if vm_ram_budget_init "" > /dev/null 2>&1; then
        fail "init must fail when the running VMs cannot be listed"
    fi
    pass "H2 budget validation against the 120 GB hard cap"
}

test_demand_parser() {
    local warnings="${WORKDIR}/parser-warnings.log"
    assert_eq "$(vm_ram_scenario_demand_mib "${FIXTURES}/one.sh")" "${VM_DEFAULT_MEMORY_MIB}" "default size"
    assert_eq "$(vm_ram_scenario_demand_mib "${FIXTURES}/two.sh")" "$(( 2 * VM_DEFAULT_MEMORY_MIB ))" "two VMs"
    assert_eq "$(vm_ram_scenario_demand_mib "${FIXTURES}/big.sh")" "8192" "--vm_memory override"
    assert_eq "$(vm_ram_scenario_demand_mib "${FIXTURES}/quoted.sh")" "6144" "quoted --vm_memory"
    assert_eq "$(vm_ram_scenario_demand_mib "${FIXTURES}/commented.sh")" "${VM_DEFAULT_MEMORY_MIB}" "commented launch_vm"
    assert_eq "$(vm_ram_scenario_demand_mib "${FIXTURES}/none.sh")" "0" "no VM"
    assert_eq "$(vm_ram_scenario_demand_mib "${FIXTURES}/variable.sh" 2>"${warnings}")" "${VM_DEFAULT_MEMORY_MIB}" "variable --vm_memory"
    grep -q "WARNING" "${warnings}" || fail "variable --vm_memory must produce a warning"

    # The scenarios of the bootc lanes must be readable without warnings
    local dir
    local f
    local demand
    local total
    local dirs=0
    for dir in "${TESTDIR}"/scenarios-bootc/el*/periodics "${TESTDIR}"/scenarios-bootc/el*/releases; do
        if [ ! -d "${dir}" ] || ! vm_ram_observed_lane "${dir}"; then
            continue
        fi
        dirs=$(( dirs + 1 ))
        total=0
        for f in "${dir}"/*.sh; do
            demand="$(vm_ram_scenario_demand_mib "${f}" 2>"${warnings}")"
            if [ -s "${warnings}" ]; then
                fail "unexpected parser warning for ${f}: $(cat "${warnings}")"
            fi
            [ "${demand}" -gt 0 ] || fail "no VM found in ${f}"
            total=$(( total + demand ))
        done
        echo "    static guest RAM demand of ${dir#"${TESTDIR}"/}: ${total} MiB"
    done
    [ "${dirs}" -gt 0 ] || fail "no bootc periodic or release scenario directory found under ${TESTDIR}"
    pass "H3 static demand parser"
}

test_admission_arithmetic() {
    setup_case arithmetic 110592
    local i
    for i in $(seq 1 27); do
        vm_ram_admit_scenario "s${i}" "${FIXTURES}/one.sh" > /dev/null || fail "scenario ${i} not admitted"
    done
    assert_eq "$(held)" "110592" "held after 27 admissions"
    if VM_RAM_BUDGET_WAIT_TIMEOUT=0 vm_ram_admit_scenario "s28" "${FIXTURES}/one.sh" > /dev/null 2>&1; then
        fail "the 28th scenario must not fit in 108 GiB"
    fi
    vm_ram_reclaim_scenario "s1" > /dev/null
    vm_ram_admit_scenario "s28" "${FIXTURES}/one.sh" > /dev/null || fail "the 28th scenario must fit after a release"
    assert_eq "$(held)" "110592" "held after the replacement"
    pass "H4 27 default VMs fit in 108 GiB, the 28th waits for a release"
}

test_concurrent_starts() {
    setup_case concurrent 16384
    local -r observed="${WORKDIR}/concurrent-observed"
    echo 0 > "${observed}"
    start_observer "${observed}"

    local first=${#CHILD_PIDS[@]}
    local i
    local vms=0
    local hold
    local script
    local specs
    for i in $(seq 0 39); do
        hold="$(printf '0.%02d' $(( 5 + RANDOM % 20 )))"
        case $(( i % 3 )) in
        0)
            script="two.sh"
            specs=("c${i}-host1:4096" "c${i}-host2:4096")
            ;;
        1)
            script="big.sh"
            specs=("c${i}-host1:8192")
            ;;
        2)
            script="one.sh"
            specs=("c${i}-host1:4096")
            ;;
        esac
        vms=$(( vms + ${#specs[@]} ))
        # A slower poll keeps the test reliable on a busy machine
        VM_RAM_BUDGET_POLL_INTERVAL=0.5 VM_RAM_BUDGET_WAIT_TIMEOUT="${CONCURRENT_WAIT_TIMEOUT}" \
            start_child "${WORKDIR}/c${i}.log" "c${i}" "${FIXTURES}/${script}" "${hold}" normal "${specs[@]}"
    done
    for i in $(seq 0 39); do
        wait "${CHILD_PIDS[$(( first + i ))]}" || fail "concurrent scenario c${i} failed (seed ${SEED}): $(cat "${WORKDIR}/c${i}.log")"
    done
    stop_observer

    [ "$(max_held)" -le 16384 ] || fail "reserved guest RAM reached $(max_held) MiB above the 16384 MiB budget"
    [ "$(cat "${observed}")" -le $(( 16384 * 1024 )) ] || fail "running guests reached $(cat "${observed}") KiB above the budget"
    [ "$(cat "${observed}")" -gt 0 ] || fail "the observer did not see any running guest"
    assert_eq "$(count_events admit)" "40" "admitted scenarios"
    assert_eq "$(count_events charge)" "${vms}" "charged VMs"
    assert_eq "$(count_events release)" "${vms}" "released VMs"
    assert_eq "$(count_events topup)" "0" "top-ups"
    [ "$(count_events defer)" -gt 0 ] || fail "no scenario had to wait, the test does not exercise contention"
    assert_eq "$(ledger_lines)" "0" "ledger records left"
    pass "H5 40 concurrent scenarios never exceed the budget ($(count_events defer) waited, peak $(max_held) MiB, seed ${SEED})"
}

test_multi_vm_admission() {
    setup_case multivm-timeout 10240
    vm_ram_admit_scenario "a" "${FIXTURES}/one.sh" > /dev/null
    if VM_RAM_BUDGET_WAIT_TIMEOUT=1 "${CHILD}" "b" "${FIXTURES}/two.sh" 0 normal "b-host1:4096" "b-host2:4096" > "${WORKDIR}/b.log" 2>&1; then
        fail "a two-VM scenario must not be admitted with 6144 MiB free"
    fi
    assert_eq "$(scenario_records b)" "0" "partial reservation of a waiting scenario"
    assert_eq "$(count_events timeout)" "1" "admission timeouts"
    [ ! -e "${FAKE_VIRSH_DIR}/domains/b-host1.state" ] || fail "a VM was launched without admission"

    setup_case multivm-concurrent 12288
    local -r observed="${WORKDIR}/multivm-observed"
    echo 0 > "${observed}"
    start_observer "${observed}"
    VM_RAM_BUDGET_WAIT_TIMEOUT="${CONCURRENT_WAIT_TIMEOUT}" start_child "${WORKDIR}/c.log" \
        "c" "${FIXTURES}/two.sh" 0.5 normal "c-host1:4096" "c-host2:4096"
    local -r pid_c="${CHILD_PIDS[-1]}"
    VM_RAM_BUDGET_WAIT_TIMEOUT="${CONCURRENT_WAIT_TIMEOUT}" start_child "${WORKDIR}/d.log" \
        "d" "${FIXTURES}/two.sh" 0.5 normal "d-host1:4096" "d-host2:4096"
    local -r pid_d="${CHILD_PIDS[-1]}"
    wait "${pid_c}" || fail "scenario c failed: $(cat "${WORKDIR}/c.log")"
    wait "${pid_d}" || fail "scenario d failed: $(cat "${WORKDIR}/d.log")"
    stop_observer
    assert_eq "$(count_events defer)" "1" "two-VM scenarios that waited"
    [ "$(max_held)" -le 12288 ] || fail "reserved guest RAM reached $(max_held) MiB"
    [ "$(cat "${observed}")" -le $(( 8192 * 1024 )) ] || fail "both two-VM scenarios ran at the same time"
    assert_eq "$(ledger_lines)" "0" "ledger records left"
    pass "H6 multi-VM scenarios are admitted atomically, without partial reservations"
}

test_charge_guard() {
    setup_case charge 8192
    vm_ram_admit_scenario "g" "${FIXTURES}/one.sh" > /dev/null
    vm_ram_charge_vm "g" "g-host1" 4096 || fail "charge within the reservation"
    assert_eq "$(held)" "4096" "held after the first charge"
    vm_ram_charge_vm "g" "g-host2" 4096 || fail "charge with a top-up"
    assert_eq "$(held)" "8192" "held after the top-up"
    assert_eq "$(count_events topup)" "1" "top-ups"
    vm_ram_charge_vm "g" "g-host2" 4096 || fail "repeated charge of the same VM"
    assert_eq "$(held)" "8192" "held after a repeated charge"

    local -r start="$(now_ms)"
    if vm_ram_charge_vm "g" "g-host3" 4096 > "${WORKDIR}/charge.log" 2>&1; then
        fail "a charge beyond the budget must be refused"
    fi
    [ $(( $(now_ms) - start )) -lt 5000 ] || fail "a refused charge must not wait"
    grep -q "Guest RAM budget report" "${WORKDIR}/charge.log" || fail "a refused charge must print the budget report"
    assert_eq "$(count_events refuse)" "1" "refused charges"
    assert_eq "$(held)" "8192" "held after a refused charge"

    local value
    for value in abc 0 0100 "" -4096; do
        if vm_ram_charge_vm "g" "g-host4" "${value}" 2>/dev/null; then
            fail "VM memory '${value}' must be rejected"
        fi
    done
    vm_ram_reclaim_scenario "g" > /dev/null
    assert_eq "$(ledger_lines)" "0" "ledger records left"
    pass "H7 VMs beyond the reservation are only launched when the budget has room"
}

test_verified_release() {
    setup_case release 110592
    vm_ram_admit_scenario "r" "${FIXTURES}/two.sh" > /dev/null
    vm_ram_charge_vm "r" "r-host1" 4096
    vm_ram_charge_vm "r" "r-host2" 4096
    fake_domain "r-host1" "running"
    fake_domain "r-host2" "running"
    # The second VM is removed, for example by a failed virt-install retry
    rm -f "${FAKE_VIRSH_DIR}/domains/r-host2."*
    vm_ram_reclaim_scenario "r" > /dev/null
    assert_eq "$(cat "${FAKE_VIRSH_DIR}/domains/r-host1.state")" "shut off" "state after the reclaim"
    assert_eq "$(ledger_lines)" "0" "ledger records left"
    assert_eq "$(count_events release)" "2" "released VMs"
    grep -q "charged-at-destroy r-host1 1" "${FAKE_VIRSH_DIR}/calls.log" || fail "the VM RAM must be released after the power off"
    assert_eq "$(awk -F'\t' '$2 == "release"' "${SCENARIO_INFO_DIR}/r/vm-ram-budget.log" | wc -l)" "2" "scenario budget log"
    pass "H8 RAM is released after the VM is confirmed shut off or removed"
}

test_failed_shutdown() {
    setup_case failed-shutdown 8192
    "${CHILD}" "f" "${FIXTURES}/one.sh" 0 fail-shutdown "f-host1:4096" > "${WORKDIR}/f.log" 2>&1 || \
        fail "scenario f failed: $(cat "${WORKDIR}/f.log")"
    grep -q "WARNING: Could not confirm that f-host1 powered off" "${WORKDIR}/f.log" || fail "missing warning for the retained VM"
    assert_eq "$(held)" "4096" "held with a retained VM"
    assert_eq "$(awk -F'\t' '$1 == "V" && $3 == "f-host1" { print $5 }' "${VM_RAM_BUDGET_DIR}/ledger")" "retained" "retained VM state"
    assert_eq "$(count_events retain)" "1" "retain events"
    vm_ram_budget_summary > "${WORKDIR}/retained-summary.log"
    grep -q "V f f-host1 4096 retained" "${WORKDIR}/retained-summary.log" || fail "the summary must list the retained VM"

    # The retained RAM blocks a scenario that needs it
    if VM_RAM_BUDGET_WAIT_TIMEOUT=1 vm_ram_admit_scenario "big" "${FIXTURES}/big.sh" > /dev/null 2>&1; then
        fail "the retained VM RAM must not be reused"
    fi
    # Once libvirt can power it off, the next admission reclaims it
    rm -f "${FAKE_VIRSH_DIR}/domains/f-host1.destroy"
    vm_ram_admit_scenario "big" "${FIXTURES}/big.sh" > /dev/null || fail "the retained VM RAM must be reclaimed"
    assert_eq "$(cat "${FAKE_VIRSH_DIR}/domains/f-host1.state")" "shut off" "state after the reaper"
    assert_eq "$(scenario_records f)" "0" "records of the reclaimed scenario"
    assert_eq "$(held)" "8192" "held after the reclaim"
    pass "H9 VMs that fail to power off stay counted until confirmed off"
}

test_virsh_errors() {
    setup_case virsh-errors 110592
    vm_ram_admit_scenario "e" "${FIXTURES}/one.sh" > /dev/null
    vm_ram_charge_vm "e" "e-host1" 4096
    fake_domain "e-host1" "running"
    touch "${FAKE_VIRSH_DIR}/fail-list"
    vm_ram_reclaim_scenario "e" > /dev/null 2>&1
    rm -f "${FAKE_VIRSH_DIR}/fail-list"
    assert_eq "$(held)" "4096" "held when libvirt cannot be queried"

    vm_ram_admit_scenario "h" "${FIXTURES}/one.sh" > /dev/null
    vm_ram_charge_vm "h" "h-host1" 4096
    fake_domain "h-host1" "running"
    touch "${FAKE_VIRSH_DIR}/hang-domstate"
    local -r start="$(now_ms)"
    VM_RAM_VIRSH_TIMEOUT=1 vm_ram_reclaim_scenario "h" > /dev/null 2>&1
    local -r elapsed=$(( $(now_ms) - start ))
    rm -f "${FAKE_VIRSH_DIR}/hang-domstate"
    [ "${elapsed}" -lt 30000 ] || fail "a hanging virsh command blocked the reclaim for ${elapsed} ms"
    assert_eq "$(held)" "8192" "held when the VM state cannot be read"
    assert_eq "$(count_events release)" "0" "released VMs with unknown state"
    pass "H10 libvirt errors and hangs keep the RAM counted without blocking (${elapsed} ms)"
}

test_owner_liveness() {
    setup_case liveness 110592
    # A live scenario whose VM is not defined yet must keep its charge
    vm_ram_admit_scenario "l" "${FIXTURES}/one.sh" > /dev/null
    vm_ram_charge_vm "l" "l-host1" 4096
    _vm_ram_reap
    assert_eq "$(scenario_records l)" "2" "records of a live scenario"

    # A scenario process that ended without reclaiming its running VM
    "${CHILD}" "k" "${FIXTURES}/one.sh" 0 crash "k-host1:4096" > "${WORKDIR}/k.log" 2>&1 || \
        fail "scenario k failed: $(cat "${WORKDIR}/k.log")"
    _vm_ram_reap
    if grep -q "^destroy.* k-host1$" "${FAKE_VIRSH_DIR}/calls.log"; then
        fail "the VM of a scenario that did not reclaim it must not be powered off"
    fi
    assert_eq "$(awk -F'\t' '$1 == "V" && $3 == "k-host1"' "${VM_RAM_BUDGET_DIR}/ledger" | wc -l)" "1" "charge of a running orphan VM"
    vm_ram_budget_summary > "${WORKDIR}/orphan-summary.log"
    grep -q "V k k-host1 4096 charged" "${WORKDIR}/orphan-summary.log" || fail "the summary must list the RAM still charged by a finished scenario"
    fake_domain "k-host1" "shut off"
    _vm_ram_reap
    assert_eq "$(scenario_records k)" "0" "records of a finished scenario"

    # A scenario process that ended before launching its VMs
    "${CHILD}" "m" "${FIXTURES}/two.sh" 0 admit-only > "${WORKDIR}/m.log" 2>&1 || fail "scenario m failed"
    assert_eq "$(scenario_records m)" "1" "reservation before the reaper"
    _vm_ram_reap
    assert_eq "$(scenario_records m)" "0" "unused reservation of a finished scenario"
    assert_eq "$(held)" "4096" "held by the live scenario only"
    pass "H11 the reaper never releases live scenarios nor powers off unreclaimed VMs"
}

test_bounded_deferral() {
    setup_case deferral 4096
    vm_ram_admit_scenario "a" "${FIXTURES}/one.sh" > /dev/null
    local start
    local rc=0
    start="$(now_ms)"
    VM_RAM_BUDGET_WAIT_TIMEOUT=2 vm_ram_admit_scenario "b" "${FIXTURES}/one.sh" > "${WORKDIR}/deferral.log" 2>&1 || rc=$?
    local elapsed=$(( $(now_ms) - start ))
    assert_eq "${rc}" "1" "admission timeout return code"
    if [ "${elapsed}" -lt 1000 ] || [ "${elapsed}" -ge 30000 ]; then
        fail "admission timeout took ${elapsed} ms"
    fi
    grep -q "budget: 4096 MiB, held: 4096 MiB" "${WORKDIR}/deferral.log" || fail "the diagnostic must show the budget"
    grep -q "S a - 4096 admitted" "${WORKDIR}/deferral.log" || fail "the diagnostic must list the ledger"
    grep -q "was not admitted: 4096 MiB" "${WORKDIR}/deferral.log" || fail "the diagnostic must show the request"

    # The report also shows the libvirt view of the VMs
    fake_domain "a-host1" "running"
    _vm_ram_budget_report > "${WORKDIR}/report.log"
    grep -q "a-host1 running ${VM_DEFAULT_MEMORY_MIB}" "${WORKDIR}/report.log" || fail "the report must list the libvirt domains"

    rc=0
    start="$(now_ms)"
    vm_ram_admit_scenario "c" "${FIXTURES}/big.sh" > "${WORKDIR}/reject.log" 2>&1 || rc=$?
    elapsed=$(( $(now_ms) - start ))
    assert_eq "${rc}" "2" "oversized scenario return code"
    [ "${elapsed}" -lt 5000 ] || fail "an oversized scenario must fail immediately"
    grep -q "more than the budget" "${WORKDIR}/reject.log" || fail "missing oversized scenario diagnostic"
    pass "H12 admission waits are bounded and fail with a budget diagnostic"
}

test_external_domains() {
    local -r case_dir="${WORKDIR}/external"
    export FAKE_VIRSH_DIR="${case_dir}/virsh"
    mkdir -p "${FAKE_VIRSH_DIR}/domains"
    : > "${FAKE_VIRSH_DIR}/calls.log"
    fake_domain "leftover" "running" 8192
    fake_domain "stopped" "shut off" 4096
    setup_case external 12288
    grep -q "Guest RAM of the 1 VMs already running: 8192 MiB" "${case_dir}/init.log" || fail "running VMs not counted at init"
    assert_eq "$(held)" "8192" "held by running VMs at init"
    if VM_RAM_BUDGET_WAIT_TIMEOUT=1 vm_ram_admit_scenario "x" "${FIXTURES}/big.sh" > /dev/null 2>&1; then
        fail "the RAM of running VMs must be counted"
    fi
    if grep -q "^destroy.* leftover$" "${FAKE_VIRSH_DIR}/calls.log"; then
        fail "VMs running at init must not be powered off"
    fi
    fake_domain "leftover" "shut off" 8192
    vm_ram_admit_scenario "x" "${FIXTURES}/big.sh" > /dev/null || fail "the RAM of a stopped VM must be released"
    assert_eq "$(awk -F'\t' '$1 == "X"' "${VM_RAM_BUDGET_DIR}/ledger" | wc -l)" "0" "external records left"
    pass "H13 VMs running before the job are counted until they stop"
}

test_ledger_failures() {
    # A ledger that cannot be written must not admit nor charge anything
    setup_case write-failure 8192
    if [ "$(id -u)" -eq 0 ]; then
        echo "    skipping the read-only ledger checks: file permissions do not apply to root"
    else
        chmod a-w "${VM_RAM_BUDGET_DIR}/ledger"
        if vm_ram_admit_scenario "w" "${FIXTURES}/one.sh" > "${WORKDIR}/write.log" 2>&1; then
            fail "a scenario must not be admitted when the ledger cannot be written"
        fi
        grep -q "Failed to update the guest RAM ledger" "${WORKDIR}/write.log" || fail "missing ledger write diagnostic"
        chmod u+w "${VM_RAM_BUDGET_DIR}/ledger"
        vm_ram_admit_scenario "w" "${FIXTURES}/one.sh" > /dev/null
        chmod a-w "${VM_RAM_BUDGET_DIR}/ledger"
        if vm_ram_charge_vm "w" "w-host1" 4096 > "${WORKDIR}/write.log" 2>&1; then
            fail "a VM must not be charged when the ledger cannot be written"
        fi
        chmod u+w "${VM_RAM_BUDGET_DIR}/ledger"
        assert_eq "$(awk -F'\t' '$1 == "V"' "${VM_RAM_BUDGET_DIR}/ledger" | wc -l)" "0" "charges written to a read-only ledger"
    fi

    # The VMs are powered off even when the ledger lock cannot be taken, and
    # their RAM is returned once their scenario process is gone
    setup_case lock-timeout 110592
    VM_RAM_LOCK_TIMEOUT=1 start_child "${WORKDIR}/n.log" "n" "${FIXTURES}/one.sh" 3 normal "n-host1:4096"
    local -r pid_n="${CHILD_PIDS[-1]}"
    local i
    for i in $(seq 1 100); do
        [ -e "${FAKE_VIRSH_DIR}/domains/n-host1.state" ] && break
        sleep 0.1
    done
    [ -e "${FAKE_VIRSH_DIR}/domains/n-host1.state" ] || fail "scenario n did not launch its VM: $(cat "${WORKDIR}/n.log")"
    flock -o "${VM_RAM_BUDGET_DIR}/ledger.lock" sleep 8 &
    local -r pid_lock=$!
    CHILD_PIDS+=("${pid_lock}")
    wait "${pid_n}" || fail "scenario n failed: $(cat "${WORKDIR}/n.log")"
    kill "${pid_lock}" 2>/dev/null || true
    wait "${pid_lock}" 2>/dev/null || true
    grep -q "Reading the guest RAM ledger without its lock" "${WORKDIR}/n.log" || fail "missing lock timeout warning: $(cat "${WORKDIR}/n.log")"
    assert_eq "$(cat "${FAKE_VIRSH_DIR}/domains/n-host1.state")" "shut off" "state after a reclaim without the lock"
    assert_eq "$(scenario_records n)" "2" "records kept when the ledger could not be updated"
    _vm_ram_reap
    assert_eq "$(scenario_records n)" "0" "records of a powered off VM after its process ended"

    # A VM is not launched when its charge cannot take the ledger lock
    vm_ram_admit_scenario "o" "${FIXTURES}/one.sh" > /dev/null
    flock -o "${VM_RAM_BUDGET_DIR}/ledger.lock" sleep 8 &
    local -r pid_lock2=$!
    CHILD_PIDS+=("${pid_lock2}")
    sleep 0.2
    if VM_RAM_LOCK_TIMEOUT=1 vm_ram_charge_vm "o" "o-host1" 4096 > "${WORKDIR}/charge-lock.log" 2>&1; then
        fail "a VM must not be charged without the ledger lock"
    fi
    kill "${pid_lock2}" 2>/dev/null || true
    wait "${pid_lock2}" 2>/dev/null || true
    grep -q "timed out waiting for the guest RAM ledger lock" "${WORKDIR}/charge-lock.log" || fail "missing charge lock timeout diagnostic"

    # A lock file that cannot be opened is a ledger failure, not a full budget
    setup_case lock-open 110592
    rm -f "${VM_RAM_BUDGET_DIR}/ledger.lock"
    mkdir "${VM_RAM_BUDGET_DIR}/ledger.lock"
    local -r start="$(now_ms)"
    if vm_ram_admit_scenario "q" "${FIXTURES}/one.sh" > "${WORKDIR}/lock-open.log" 2>&1; then
        fail "a scenario must not be admitted when the ledger lock cannot be opened"
    fi
    [ $(( $(now_ms) - start )) -lt 10000 ] || fail "a ledger lock that cannot be opened must fail without waiting"
    grep -q "Failed to update the guest RAM ledger" "${WORKDIR}/lock-open.log" || fail "missing lock open diagnostic for the admission"
    if vm_ram_charge_vm "q" "q-host1" 4096 > "${WORKDIR}/lock-open.log" 2>&1; then
        fail "a VM must not be charged when the ledger lock cannot be opened"
    fi
    grep -q "failed to update the guest RAM ledger" "${WORKDIR}/lock-open.log" || fail "missing lock open diagnostic for the charge"
    rmdir "${VM_RAM_BUDGET_DIR}/ledger.lock"
    assert_eq "$(awk -F'\t' '$1 == "V"' "${VM_RAM_BUDGET_DIR}/ledger" | wc -l)" "0" "charges without the ledger lock"
    pass "ledger write failures fail closed and lock timeouts still power off the VMs"
}

test_sampler_and_summary() {
    setup_case sampler 110592
    fake_domain "a" "running" 4096
    fake_domain "b" "running" 8192
    fake_domain "c" "shut off" 4096
    local sample
    sample="$(_vm_ram_sample)"
    [[ "${sample}" =~ guests=2.guest_mib=12288 ]] || fail "unexpected sample: ${sample}"

    VM_RAM_SAMPLE_INTERVAL=0.1 vm_ram_sampler_start
    local -r sampler_pid="${VM_RAM_SAMPLER_PID}"
    local i
    for i in $(seq 1 300); do
        [ -s "${VM_RAM_BUDGET_DIR}/samples.log" ] && break
        sleep 0.1
    done
    vm_ram_sampler_stop
    if pid_running "${sampler_pid}"; then
        fail "the sampler must stop"
    fi
    [ -s "${VM_RAM_BUDGET_DIR}/samples.log" ] || fail "the sampler did not record any sample"
    vm_ram_budget_summary > "${WORKDIR}/summary.log"
    grep -q "peak running guests: 2, peak guest RAM: 12288 MiB" "${WORKDIR}/summary.log" || fail "summary misses the samples"
    grep -q "peak reserved guest RAM: 0 MiB" "${WORKDIR}/summary.log" || fail "summary misses the budget events"

    # The sampler of a process that exits without stopping it ends too
    "${WORKDIR}/sampler-child.sh" "${WORKDIR}/sampler.pid"
    local -r orphan_pid="$(cat "${WORKDIR}/sampler.pid")"
    for i in $(seq 1 300); do
        pid_running "${orphan_pid}" || break
        sleep 0.1
    done
    if pid_running "${orphan_pid}"; then
        kill "${orphan_pid}" 2>/dev/null || true
        fail "the sampler must end when its parent process is gone"
    fi
    pass "sampler and summary report the configured guest RAM"
}

# Print a block of lines joined on one line, without the comment lines, from
# the line matching the first pattern to the following line matching the
# second one
join_block() {
    awk -v b="${1}" -v e="${2}" '/^[[:space:]]*#/ { next } $0 ~ b { f = 1 } f { s = s " " $0 } f && $0 ~ e { print s; exit }' "${3}"
}

test_integration() {
    local -r scenario_sh="${BIN_DIR}/scenario.sh"
    local -r ci_phase_sh="${BIN_DIR}/ci_phase_boot_and_test.sh"
    local block
    local re

    # launch_vm charges the VM before checking for or creating it, and stops
    # when the charge is refused
    block="$(join_block '^launch_vm\\(\\) \\{' '^\\}' "${scenario_sh}")"
    re='local vm_memory="\$\{VM_DEFAULT_MEMORY_MIB\}".* if ! vm_ram_charge_vm "\$\{SCENARIO\}" "\$\{full_vmname\}" "\$\{vm_memory\}"; then +record_junit "\$\{vmname\}" "vm-ram-admission" "FAILED" +return 1 +fi .*if sudo virsh dominfo "\$\{full_vmname\}".*virt-install'
    [[ "${block}" =~ ${re} ]] || fail "launch_vm does not charge the VM RAM before creating the VM"
    assert_eq "${VM_DEFAULT_MEMORY_MIB}" "4096" "default VM memory"

    # action_create installs the reclaiming exit trap, then reserves the RAM
    # of all the VMs and stops when it is refused, before creating them
    block="$(join_block '^action_create\\(\\) \\{' '^\\}' "${scenario_sh}")"
    re='vm_ram_reclaim_scenario "\$\{SCENARIO\}" \|\| true ; .*EXIT .*if vm_ram_scenario_managed; then +if ! vm_ram_admit_scenario "\$\{SCENARIO\}" "\$\{SCENARIO_SCRIPT\}"; then +record_junit "setup" "vm-ram-admission" "FAILED" +return 1 +fi +record_junit "setup" "vm-ram-admission" "OK" +fi +check_dependencies +scenario_create_vms'
    [[ "${block}" =~ ${re} ]] || fail "action_create does not reserve the VM RAM before creating the VMs"

    # Every exit trap saves the PCP, SOS and JUnit reports before reclaiming
    local traps
    traps="$(awk '/trap \047rc=/ { t = 1; s = "" } t { s = s " " $0 } t && /EXIT$/ { print s; t = 0 }' "${scenario_sh}")"
    assert_eq "$(wc -l <<< "${traps}")" "2" "number of diagnostic exit traps"
    re='collect_pcp_reports \|\| true ; \\ +sos_report true \|\| rc=1 ; \\ +close_junit ; \\ +vm_ram_reclaim_scenario "\$\{SCENARIO\}" \|\| true ; \\ +exit "\$\{rc\}"'
    local trap_line
    while read -r trap_line; do
        [[ "${trap_line}" =~ ${re} ]] || fail "exit trap does not save the reports before reclaiming the VMs: ${trap_line}"
    done <<< "${traps}"

    # Passed create-run-shutdown scenarios also save the reports first
    block="$(join_block '^    create-run-shutdown\\)' ';;' "${scenario_sh}")"
    re='VM_RAM_MANAGED_SCENARIO=true +action_create "\$@" +action_run "\$@" .*collect_pcp_reports \|\| true +sos_report true \|\| rc=1 .*if vm_ram_scenario_managed; then +trap - EXIT +close_junit +vm_ram_reclaim_scenario "\$\{SCENARIO\}" \|\| true +else +trap "close_junit" EXIT +shutdown_scenario_vms'
    [[ "${block}" =~ ${re} ]] || fail "create-run-shutdown does not save the reports before reclaiming the VMs"

    # Only the bootc periodic lanes enable the budget, and the guest RAM is
    # sampled while the scenarios run
    block="$(grep -v '^[[:space:]]*#' "${ci_phase_sh}" | tr '\n' ' ')"
    re='enforce_guest_ram_budget=false .*elif vm_ram_budget_lane "\$\{SCENARIO_SOURCES\}"; then .* scenario_action="create-run-shutdown" +enforce_guest_ram_budget=true +export VM_RAM_BUDGET_MIB=.* vm_ram_budget_init "\$\{SCENARIOS_TO_RUN\}" +fi +if ! "\$\{enforce_guest_ram_budget\}"; then +unset VM_RAM_BUDGET_MIB +fi .*if vm_ram_observed_lane "\$\{SCENARIO_SOURCES\}"; then +vm_ram_sampler_start +fi .*bash -x \./bin/scenario\.sh "\$\{scenario_action\}".* vm_ram_sampler_stop .*vm_ram_budget_summary'
    [[ "${block}" =~ ${re} ]] || fail "ci_phase_boot_and_test.sh does not wire the guest RAM budget"
    pass "H14 the scenario and CI scripts reserve before launching and save the reports before reclaiming"
}

test_disabled_and_lane_selection
test_budget_validation
test_demand_parser
test_admission_arithmetic
test_concurrent_starts
test_multi_vm_admission
test_charge_guard
test_verified_release
test_failed_shutdown
test_virsh_errors
test_owner_liveness
test_bounded_deferral
test_external_domains
test_ledger_failures
test_sampler_and_summary
test_integration
echo "All guest RAM budget tests passed"
