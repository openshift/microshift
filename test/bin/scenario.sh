#!/bin/bash
#
# This script should be run on the hypervisor to manage the VMs needed
# for a scenario.

set -euo pipefail

SCENARIO_MERGE_OUTPUT_STREAMS=${SCENARIO_MERGE_OUTPUT_STREAMS:-false}
if "${SCENARIO_MERGE_OUTPUT_STREAMS}"; then
    exec 2>&1
fi

SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=test/bin/common.sh
source "${SCRIPTDIR}/common.sh"
# shellcheck source=test/bin/common_versions.sh
source "${SCRIPTDIR}/common_versions.sh"

LVM_SYSROOT_SIZE="15360"
PULL_SECRET="${PULL_SECRET:-${HOME}/.pull-secret.json}"
XTRACE_ENABLED=false
case "$-" in
    *x*) XTRACE_ENABLED=true ;;
esac
set +x
PULL_SECRET_CONTENT="$(jq -c . "${PULL_SECRET}")"
if "${XTRACE_ENABLED}"; then
    set -x
fi
VM_BOOT_TIMEOUT=1200 # Overall total boot times are around 15m
VM_GREENBOOT_TIMEOUT=1800 # Greenboot readiness may take up to 15-30m depending on the load
SKIP_SOS=${SKIP_SOS:-false}  # may be overridden in global settings file
SKIP_PCP=${SKIP_PCP:-false}  # may be overridden in global settings file
SKIP_GREENBOOT=${SKIP_GREENBOOT:-false}  # may be overridden in scenario file
GREENBOOT_TIMEOUT=${GREENBOOT_TIMEOUT:-600}  # may be overridden in scenario file
# Container image signature verification should be disabled by default in the
# main branch because not all the images are signed
IMAGE_SIGSTORE_ENABLED=false # may be overridden in scenario file
VNC_CONSOLE=${VNC_CONSOLE:-false}  # may be overridden in global settings file
TEST_RANDOMIZATION="all"  # may be overridden in scenario file
TEST_EXCLUDES="none"  # may be overridden in scenario file
TEST_EXECUTION_TIMEOUT="${TEST_EXECUTION_TIMEOUT:-30m}" # may be overriden in scenario file or CI config
SUBSCRIPTION_MANAGER_PLUGIN="${SUBSCRIPTION_MANAGER_PLUGIN:-${SCRIPTDIR}/subscription_manager_register.sh}"  # may be overridden in global settings file
RUN_HOST_OVERRIDE=""  # target any given VM for running scenarios

declare -i TESTCASES=0
declare -i FAILURES=0
declare -i SKIPPED=0
TIMESTAMP="$(date --iso-8601=ns)"

full_vm_name() {
    local -r base="${1}"
    local -r type="$(get_scenario_type_from_path "${SCENARIO_SCRIPT}")"
    # Add a type suffix to the name to allow running scenarios from different
    # build types on the same hypervisor
    echo "${SCENARIO//@/-}-${type}-${base}"
}

# hostname validation
# based on https://github.com/rhinstaller/anaconda/blob/c95142f76735a2e9ae6d845f8569d46632ddd619/pyanaconda/network.py#L96-L120
validate_vm_hostname() {
    local vm_name="$1"

    if [ -z "${vm_name}" ]; then
        error "VM hostname cannot be empty string"
        record_junit "${vm_name}" "vm_hostname_validation" "FAILED"
        exit 1
    fi

    if [ ${#vm_name} -gt 64 ]; then
        error "VM hostname is too long"
        record_junit "${vm_name}" "vm_hostname_validation" "FAILED"
        exit 1
    fi

    if ! echo "${vm_name}" | grep -E '^([a-zA-Z0-9]+-*[a-zA-Z0-9]+)+$|^[a-zA-Z0-9]+$' > /dev/null; then
        error "VM hostname is invalid"
        record_junit "${vm_name}" "vm_hostname_validation" "FAILED"
        exit 1
    fi

    record_junit "${vm_name}" "vm_hostname_validation" "OK"
}

vm_property_filename() {
    local -r vmname="$1"
    local -r property="$2"

    echo "${SCENARIO_INFO_DIR}/${SCENARIO}/vms/${vmname}/${property}"
}

get_vm_property() {
    local -r vmname="$1"
    local -r property="$2"
    local -r property_file="$(vm_property_filename "${vmname}" "${property}")"
    cat "${property_file}"
}

set_vm_property() {
    local -r vmname="$1"
    local -r property="$2"
    local -r value="$3"
    local -r property_file="$(vm_property_filename "${vmname}" "${property}")"
    mkdir -p "$(dirname "${property_file}")"
    echo "${value}" > "${property_file}"
}

run_command_on_vm() {
    local -r vmname="$1"
    shift
    local -r command="$*"

    local -r ip=$(get_vm_property "${vmname}" ip)
    local -r ssh_port=$(get_vm_property "${vmname}" ssh_port)

    local term_opt=""
    if [ -t 0 ] ; then
        # Allocate pseudo-terminal for SSH commands when stdin is a terminal
        # Necessary in devenv for entering input i.e. system registration, etc.
        term_opt="-t"
    fi

    # Must return normally so local variables are cleaned up on command failure,
    # otherwise stale values and readonly attributes break SOS collection
    local rc=0
    ssh "redhat@${ip}" -p "${ssh_port}" ${term_opt} "${command}" || rc=$?
    return "${rc}"
}

copy_file_to_vm() {
    local -r vmname="$1"
    local -r local_filename="$2"
    local -r remote_filename="$3"

    local ip
    ip=$(get_vm_property "${vmname}" ip)
    if [ "${ip}" != "${ip#*:[0-9a-fA-F]}" ]; then
      ip="[${ip}]"
    fi
    local -r ssh_port=$(get_vm_property "${vmname}" ssh_port)

    # Must return normally so local variables are cleaned up on command failure,
    # otherwise stale values and readonly attributes break SOS collection
    local rc=0
    scp -P "${ssh_port}" "${local_filename}" "redhat@${ip}:${remote_filename}" || rc=$?
    return "${rc}"
}

copy_file_from_vm() {
    local -r vmname="$1"
    local -r remote_filename="$2"
    local -r local_filename="$3"

    local ip
    ip=$(get_vm_property "${vmname}" ip)
    if [ "${ip}" != "${ip#*:[0-9a-fA-F]}" ]; then
      ip="[${ip}]"
    fi
    local -r ssh_port=$(get_vm_property "${vmname}" ssh_port)

    # Must return normally so local variables are cleaned up on command failure,
    # otherwise stale values and readonly attributes break SOS collection
    local rc=0
    scp -P "${ssh_port}" "redhat@${ip}:${remote_filename}" "${local_filename}" || rc=$?
    return "${rc}"
}

sos_report() {
    local -r junit="${1:-false}"

    if "${SKIP_SOS}"; then
        echo "Skipping sos reports"
        if "${junit}"; then
            record_junit "post_setup" "sos-report" "SKIP"
        fi
        return
    fi

    echo "Creating sos reports"
    local vmname
    local ip
    local scenario_result=0
    for vmdir in "${SCENARIO_INFO_DIR}"/"${SCENARIO}"/vms/*; do
        if [ ! -d "${vmdir}" ]; then
            # skip log files, etc.
            continue
        fi

        vmname=$(basename "${vmdir}")
        ip=$(get_vm_property "${vmname}" ip)

        sos_func="sos_report_for_vm"
        if [ -z "${ip}" ]; then
            echo "Creating sos reports offline"
            sos_func="sos_report_for_vm_offline"
        fi

        if ! "${sos_func}" "${vmdir}" "${vmname}"; then
            scenario_result=1
            if "${junit}"; then
                record_junit "${vmname}" "sos-report" "FAILED"
            fi
        else
            if "${junit}"; then
                record_junit "${vmname}" "sos-report" "OK"
            fi
        fi
    done
    return "${scenario_result}"
}

sos_report_for_vm() {
    local -r vmdir="${1}"
    local -r vmname="${2}"

    local -r vm_ip=$(get_vm_property "${vmname}" ip)
    wait_for_ssh "${vm_ip}" 120 || {
        echo "WARNING: SSH not available, skipping SOS collection for ${vmname}"
        return
    }

    # Some scenarios do not start with MicroShift installed, so we
    # can't rely on the wrapper being there or working if it
    # is. Copy the script to the host, just in case, along with a
    # wrapper that knows how to execute it or the installed version.

    copy_file_to_vm "${vmname}" "${ROOTDIR}/test/assets/sos-wrapper.sh" "/tmp/sos-wrapper.sh"
    copy_file_to_vm "${vmname}" "${ROOTDIR}/scripts/microshift-sos-report.sh" "/tmp/microshift-sos-report.sh"
    run_command_on_vm "${vmname}" "sudo bash -x /tmp/sos-wrapper.sh"
    mkdir -p "${vmdir}/sos"
    copy_file_from_vm "${vmname}" "/tmp/sosreport-*" "${vmdir}/sos/" || {
        echo "WARNING: Ignoring an error when copying sos report files"
    }

    run_command_on_vm "${vmname}" "sudo journalctl > /tmp/journal_$(date +'%Y-%m-%d_%H:%M:%S').log"
    copy_file_from_vm "${vmname}" "/tmp/journal*.log" "${vmdir}/sos" || {
        echo "WARNING: Ignoring an error when copying journal"
    }

    # Also copy the logs from the /var/log/anaconda directory to
    # collect information about potentially failed installations.
    # Note: we cannot use `anaconda` sos report plugin because
    # it also includes the kickstart files that may expose the
    # OpenShift Pull Secret and SSH keys.
    run_command_on_vm "${vmname}" \
        "sudo mkdir -p /tmp/var-log-anaconda && \
         sudo cp /var/log/anaconda/*.log /tmp/var-log-anaconda/ && \
         sudo chmod +r /tmp/var-log-anaconda/*.log"
    mkdir -p "${vmdir}/anaconda"
    copy_file_from_vm "${vmname}" "/tmp/var-log-anaconda/*.log" "${vmdir}/anaconda" || {
        echo "WARNING: Ignoring an error when copying anaconda logs"
    }
}

invoke_qemu_script() {
    timeout --verbose --foreground 2m \
        "${ROOTDIR}/_output/robotenv/bin/python" "${ROOTDIR}/test/resources/qemu-guest-agent.py" "$@"
}

sos_report_for_vm_offline() {
    local -r vmdir="${1}"
    local -r vmname="${2}"
    local -r full_vmname="$(full_vm_name "${vmname}")"

    "${ROOTDIR}/scripts/fetch_tools.sh" "robotframework"

    invoke_qemu_script "wait" \
        "--vm" "${full_vmname}"

    invoke_qemu_script "upload" \
        "--vm"  "${full_vmname}" \
        "--src" "${ROOTDIR}/test/assets/sos-wrapper.sh" \
        "--dst" "/tmp/sos-wrapper.sh"

    invoke_qemu_script "upload" \
        "--vm"  "${full_vmname}" \
        "--src" "${ROOTDIR}/scripts/microshift-sos-report.sh" \
        "--dst" "/tmp/microshift-sos-report.sh"

    invoke_qemu_script "bash" \
        "--vm"  "${full_vmname}" \
        "--args"  "sudo bash -x /tmp/sos-wrapper.sh"

    mkdir -p "${vmdir}/sos"

    invoke_qemu_script "download" \
        "--vm"  "${full_vmname}" \
        "--src_dir" "/tmp/" \
        "--dst_dir" "${vmdir}/sos/" \
        "--filename" "sosreport-*"

    invoke_qemu_script "bash" \
        "--vm"  "${full_vmname}" \
        "--args"  "sudo journalctl > /tmp/journal_$(date +'%Y-%m-%d_%H:%M:%S').log"

    invoke_qemu_script "download" \
        "--vm"  "${full_vmname}" \
        "--src_dir" "/tmp/" \
        "--dst_dir" "${vmdir}/sos/" \
        "--filename" "journal*.log"

    # Also copy the logs from the /var/log/anaconda directory
    invoke_qemu_script "bash" \
        "--vm"  "${full_vmname}" \
        "--args"  "sudo mkdir -p /tmp/var-log-anaconda"

    invoke_qemu_script "bash" \
        "--vm"  "${full_vmname}" \
        "--args"  'sudo cp /var/log/anaconda/*.log /tmp/var-log-anaconda/'

    invoke_qemu_script "bash" \
        "--vm"  "${full_vmname}" \
        "--args"  "sudo chmod +r /tmp/var-log-anaconda/*.log"

    mkdir -p "${vmdir}/anaconda"

    invoke_qemu_script "download" \
        "--vm"  "${full_vmname}" \
        "--src_dir" "/tmp/var-log-anaconda/" \
        "--dst_dir" "${vmdir}/anaconda/" \
        "--filename" "*.log"
}

# Install and start PCP on a VM whose image does not include it, using the
# same package and services as the image blueprints, so that
# collect_pcp_reports finds guest archives. The VM must be registered and its
# RHEL release pinned, so the packages come from that release. Failures are
# only logged, as in the PCP collection, because the metrics are diagnostic
# data.
#
# Arguments:
#   vmname -- VM name (e.g. "host1")
configure_vm_pcp() {
    local -r vmname="$1"

    if "${SKIP_PCP}"; then
        echo "Skipping PCP setup on ${vmname}"
        return 0
    fi

    echo "Setting up PCP on ${vmname}"
    if ! run_command_on_vm "${vmname}" "sudo dnf install -y pcp-zeroconf" ; then
        echo "WARNING: Failed to install the PCP packages on ${vmname}, skipping PCP setup"
        return 0
    fi
    if ! run_command_on_vm "${vmname}" "sudo systemctl enable --now pmcd pmlogger" ; then
        echo "WARNING: Failed to enable and start the PCP services on ${vmname}"
    fi
}

collect_pcp_reports_for_vm() {
    local -r vmdir="${1}"
    local -r vmname="${2}"

    echo "Collecting PCP data from ${vmname}"
    run_command_on_vm "${vmname}" "sudo systemctl stop --now pmlogger" || true

    if ! run_command_on_vm "${vmname}" "test -d /var/log/pcp/pmlogger" ; then
        echo "WARNING: No PCP data directory on ${vmname}, skipping collection"
        return 0
    fi

    run_command_on_vm "${vmname}" \
        "sudo tar czf /tmp/pcp-archives.tar.gz -C /var/log/pcp/pmlogger ." || true

    mkdir -p "${vmdir}/pcp"
    copy_file_from_vm "${vmname}" "/tmp/pcp-archives.tar.gz" "${vmdir}/pcp/" || {
        echo "WARNING: Failed to collect PCP data from ${vmname}"
    }
}

collect_pcp_reports_for_vm_offline() {
    local -r vmdir="${1}"
    local -r vmname="${2}"
    local -r full_vmname="$(full_vm_name "${vmname}")"

    echo "Collecting PCP data offline from ${vmname}"

    "${ROOTDIR}/scripts/fetch_tools.sh" "robotframework"

    invoke_qemu_script "wait" \
        "--vm" "${full_vmname}"

    invoke_qemu_script "bash" \
        "--vm" "${full_vmname}" \
        "--args" "sudo systemctl stop --now pmlogger"

    invoke_qemu_script "bash" \
        "--vm" "${full_vmname}" \
        "--args" "sudo tar czf /tmp/pcp-archives.tar.gz -C /var/log/pcp/pmlogger ."

    mkdir -p "${vmdir}/pcp"

    invoke_qemu_script "download" \
        "--vm" "${full_vmname}" \
        "--src_dir" "/tmp/" \
        "--dst_dir" "${vmdir}/pcp/" \
        "--filename" "pcp-archives.tar.gz"
}

collect_pcp_reports() {
    if "${SKIP_PCP}"; then
        echo "Skipping PCP collection"
        return 0
    fi

    echo "Collecting PCP reports"
    for vmdir in "${SCENARIO_INFO_DIR}"/"${SCENARIO}"/vms/*; do
        if [ ! -d "${vmdir}" ]; then
            continue
        fi

        local vmname
        vmname=$(basename "${vmdir}")
        local ip
        ip=$(cat "$(vm_property_filename "${vmname}" "ip")" 2>/dev/null) || true

        local pcp_func="collect_pcp_reports_for_vm"
        if [ -z "${ip}" ]; then
            echo "Collecting PCP reports offline"
            pcp_func="collect_pcp_reports_for_vm_offline"
        fi

        "${pcp_func}" "${vmdir}" "${vmname}" || {
            echo "WARNING: Failed to collect PCP data from ${vmname}"
        }
    done
}

get_lrel_release_image_url() {
    local -r brew_lrel_release_version="$1"
    local -r rhel_version="${2:-9}"
    local image_url=""

    # Strip the rpm release suffix and convert tilde to dash.
    # "4.19.7-202501010000.p0.gc62e92f.assembly.4.19.7.el9" -> "4.19.7"
    # "4.20.0~rc.3-..."                                     -> "4.20.0-rc.3"
    local release_version=""
    release_version="$(echo "${brew_lrel_release_version}" \
        | sed -E 's/(.*)-.*/\1/' \
        | sed -E 's/(.*)~(.*)/\1-\2/')"

    # EC and RC releases have their bootc pullspec published on the mirror.
    local mirror_path=""
    if [[ "${release_version}" == *"ec"* ]]; then
        mirror_path="ocp-dev-preview"
    elif [[ "${release_version}" == *"rc"* ]]; then
        mirror_path="ocp"
    fi

    if [ -n "${mirror_path}" ]; then
        if ! image_url="$(curl -fsS --retry 3 \
            "https://mirror.openshift.com/pub/openshift-v4/${UNAME_M}/microshift/${mirror_path}/${release_version}/el${rhel_version}/bootc-pullspec.txt")"; then
            image_url=""
        fi
        echo "${image_url}"
        return
    fi

    # GA releases: resolve the arch-specific image digest from the registry.
    local arch=""
    if [[ "${UNAME_M}" =~ x86 ]]; then
        arch="amd64"
    elif [[ "${UNAME_M}" =~ aarch ]]; then
        arch="arm64"
    fi

    # Resolve the arch-specific digest from both registries
    local -r image_path="openshift${release_version%%.*}/microshift-bootc-rhel${rhel_version}"
    local -r image_tag="v${release_version}"
    local -r prod_registry="registry.redhat.io"
    local -r stage_registry="registry.stage.redhat.io"

    local prod_sha=""
    local stage_sha=""
    for registry in "${prod_registry}" "${stage_registry}"; do
        local sha_id=""
        if sha_id=$(skopeo inspect --raw --authfile "${PULL_SECRET}" \
            "docker://${registry}/${image_path}:${image_tag}" 2>/dev/null | \
            jq -r ".manifests[] | select(.platform.architecture==\"${arch}\") | .digest" 2>/dev/null); then
            if [[ "${sha_id}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
                case "${registry}" in
                    "${prod_registry}")  prod_sha="${sha_id}" ;;
                    "${stage_registry}") stage_sha="${sha_id}" ;;
                esac
            fi
        fi
    done

    # Select registry with the following priority:
    # 1. use stage if it is available and prod is unavailable (e.g., pre-GA release)
    # 2. use stage if it is available and has a newer digest than prod (e.g., new z-stream not yet in prod)
    # 3. use prod if it is available and stage is available and has same digest as prod (e.g., post GA)
    # 4. use prod if it is available and stage is unavailable
    local selected_registry=""
    if [[ -n "${stage_sha}" && -z "${prod_sha}" ]]; then
        selected_registry="${stage_registry}"
    elif [[ -n "${stage_sha}" && -n "${prod_sha}" && "${stage_sha}" != "${prod_sha}" ]]; then
        selected_registry="${stage_registry}"
    elif [[ -n "${stage_sha}" && -n "${prod_sha}" && "${stage_sha}" == "${prod_sha}" ]]; then
        selected_registry="${prod_registry}"
    elif [[ -z "${stage_sha}" && -n "${prod_sha}" ]]; then
        selected_registry="${prod_registry}"
    fi

    if [[ -n "${selected_registry}" ]]; then
        local selected_sha
        case "${selected_registry}" in
            "${prod_registry}")  selected_sha="${prod_sha}" ;;
            "${stage_registry}") selected_sha="${stage_sha}" ;;
        esac
        image_url="${selected_registry}/${image_path}@${selected_sha}"
    fi
    echo "${image_url}"
}

# Public function to render a unique kickstart from a template for a
# VM in a scenario.
#
# Arguments:
#  vmname -- The short name of the VM (e.g., "host1")
#  template -- The path to the kickstart template file, relative to
#              the scenario directory.
#  boot_commit_ref -- The reference to the image that should be booted
#                     first on the host. This usually matches an image
#                     blueprint name.
#  fips_enabled -- Enable FIPS mode (true or false).
#  ipv6_only -- Only use IPv6 single stack configuration by explicitly
#               disabling IPv4 (true or false)
prepare_kickstart() {
    local vmname="$1"
    local template="$2"
    local boot_commit_ref="$3"
    local fips_enabled=${4:-false}
    local ipv6_only=${5:-false}

    local -r full_vmname="$(full_vm_name "${vmname}")"
    local -r output_dir="${SCENARIO_INFO_DIR}/${SCENARIO}/vms/${vmname}"
    local -r vm_hostname="${full_vmname/./-}"
    local -r hostname=$(hostname)
    local ipv6_opt=""
    if ${ipv6_only} ; then
        ipv6_opt="--noipv4 --ipv6 auto"
    fi

    validate_vm_hostname "${vm_hostname}"

    echo "Preparing kickstart file ${template} at ${output_dir}"
    if [ ! -f "${KICKSTART_TEMPLATE_DIR}/${template}" ]; then
        error "No ${template} in ${KICKSTART_TEMPLATE_DIR}"
        record_junit "${vmname}" "prepare_kickstart" "no-template"
        exit 1
    fi

    # For bootc kickstart templates, make sure that commit references are
    # fully qualified. Unqualified references are assumed to be served from
    # the local mirror registry.
    if [[ "${template}" == *bootc* ]] ; then
        if [ "$(dirname "${boot_commit_ref}")" == "." ] ; then
            boot_commit_ref="${MIRROR_REGISTRY_URL}/${boot_commit_ref}"
        fi
    fi

    mkdir -p "${output_dir}"
    for ifile in "${KICKSTART_TEMPLATE_DIR}/${template}" "${KICKSTART_TEMPLATE_DIR}"/includes/*.cfg ; do
        local output_file
        if [[ ${ifile} == *.cfg ]] ; then
            output_file="${output_dir}/$(basename "${ifile}")"
        else
            # The main kickstart file name is hardcoded to kickstart.ks
            output_file="${output_dir}/kickstart.ks"
        fi

        sed -e "s|REPLACE_LVM_SYSROOT_SIZE|${LVM_SYSROOT_SIZE}|g" \
            -e "s|REPLACE_OSTREE_SERVER_URL|${WEB_SERVER_URL}/repo|g" \
            -e "s|REPLACE_BOOTC_REGISTRY_URL|${MIRROR_REGISTRY_URL}|g" \
            -e "s|REPLACE_RPM_SERVER_URL|${WEB_SERVER_URL}/rpm-repos|g" \
            -e "s|REPLACE_MAJOR_VERSION|${MAJOR_VERSION}|g" \
            -e "s|REPLACE_MINOR_VERSION|${MINOR_VERSION}|g" \
            -e "s|REPLACE_BOOT_COMMIT_REF|${boot_commit_ref}|g" \
            -e "s|REPLACE_HOST_NAME|${vm_hostname}|g" \
            -e "s|REPLACE_IPV6_ONLY|${ipv6_opt}|g" \
            -e "s|REPLACE_REDHAT_AUTHORIZED_KEYS|${REDHAT_AUTHORIZED_KEYS}|g" \
            -e "s|REPLACE_FIPS_ENABLED|${fips_enabled}|g" \
            -e "s|REPLACE_MIRROR_HOSTNAME|${hostname}|g" \
            -e "s|REPLACE_MIRROR_PORT|${MIRROR_REGISTRY_PORT}|g" \
            -e "s|REPLACE_VM_BRIDGE_IP|${VM_BRIDGE_IP}|g" \
            -e "s|REPLACE_IMAGE_SIGSTORE_ENABLED|${IMAGE_SIGSTORE_ENABLED}|g" \
            -e "s|REPLACE_GREENBOOT_TIMEOUT|${GREENBOOT_TIMEOUT}|g" \
            "${ifile}" > "${output_file}"

	set +x
        sed -i \
            -e "s|REPLACE_PULL_SECRET|${PULL_SECRET_CONTENT}|g" \
	    "${output_file}"
	if "${XTRACE_ENABLED}"; then
	    set -x
	fi
    done
    record_junit "${vmname}" "prepare_kickstart" "OK"
}

# Checks if provided commit exists in local ostree repository.
# Returns 0 when the ref exists or 1 otherwise.
does_commit_exist() {
    local -r commit="${1}"

    if ostree refs --repo "${IMAGEDIR}/repo" | grep -q "${commit}"; then
        return 0
    else
        return 1
    fi
}

# Checks if provided image ref exists in the mirror registry.
# Returns 0 when the ref exists or 1 otherwise.
does_image_exist() {
    local -r image="${1}"

    if skopeo inspect "docker://${MIRROR_REGISTRY_URL}/${image}" &>/dev/null ; then
        return 0
    else
        return 1
    fi
}

# Exit the script if the commit is not found in the ostree repository.
exit_if_commit_not_found() {
    local -r commit="${1}"
    if ! does_commit_exist "${commit}"; then
        echo "Commit '${commit}' not found in ostree repo - VM can't be created"
        record_junit "${commit}" "build_vm_commit_not_found" "SKIPPED"
        exit 0
    fi
}

# Exit the script if the image is not found in the mirror registry.
exit_if_image_not_found() {
    local -r image="${1}"
    if ! does_image_exist "${image}"; then
        echo "Image '${image}' not found in mirror registry - VM can't be created"
        record_junit "${image}" "build_vm_image_not_found" "SKIPPED"
        exit 0
    fi
}

# Exit the script if Brew RPMs are not found.
exit_if_brew_rpms_not_found() {
    if [[ -z "${BREW_LREL_RELEASE_VERSION:-}" ]]; then
        echo "Brew RPM release version is not set - VM can't be created"
        record_junit "BREW_LREL_RELEASE_VERSION is not set" "brew_rpms_not_found" "SKIPPED"
        exit 0
    fi
}

# Exit the script if the latest release image is not set.
exit_if_image_not_set() {
    local -r release_image_url="${1}"
    if [[ "${release_image_url}" == "" ]] ; then
        echo "Release image URL is not defined - VM can't be created"
        record_junit "release image URL is not defined" "exit_if_image_not_set" "SKIPPED"
        exit 0
    fi
}

# Exit the script if microshift previous Z-stream version does not exist in rhocp repository
exit_if_zprel_not_exist() {
    local -r rhocp_repo="rhocp-${MAJOR_VERSION}.${MINOR_VERSION}-for-rhel-9-${UNAME_M}-rpms"
    local microshift_zprel
    if ! microshift_zprel="$(dnf repoquery -q --repo "${rhocp_repo}" --latest-limit 1 --nvr microshift 2>&1)"; then
        record_junit "repo ${rhocp_repo} does not exist or is not available: ${microshift_zprel}" "exit_if_zprel_not_exist" "SKIPPED"
        exit 0
    fi
    # check if there are any microshift packages found
    if [[ -z ${microshift_zprel} ]]; then
        record_junit "no microshift packages found in ${rhocp_repo} repo" "exit_if_zprel_not_exist" "SKIPPED"
        exit 0
    fi
    # check if the microshift package is the same as the target version
    if [[ "${microshift_zprel}" == "microshift-${BREW_LREL_RELEASE_VERSION}" ]]; then
        record_junit "microshift packages found in ${rhocp_repo} repo ${microshift_zprel} is the same as the target version: ${BREW_LREL_RELEASE_VERSION}" "exit_if_zprel_not_exist" "SKIPPED"
        exit 0
    fi
}

# Show the IP address of the VM
function get_vm_ip {
    local -r vmname="${1}"
    local -r start=$(date +%s)
    local ip
    if [[ "${vmname}" =~ ([0-9]{1,3}\.){3}[0-9]{1,3} ]]; then
            ip="${BASH_REMATCH[0]}"
    else
       ip=$("${ROOTDIR}/scripts/devenv-builder/manage-vm.sh" ip -n "${vmname}" | head -1)
       while true; do
           now=$(date +%s)
           if [ $(( now - start )) -ge ${VM_BOOT_TIMEOUT} ]; then
               echo "Timed out while waiting for IP retrieval" >&2
               return 1
           fi
           sleep 1
           # Try pinging the IP address to avoid stale DHCP leases that would falsely
           # return as the current IP for the VM.
           ip=$("${ROOTDIR}/scripts/devenv-builder/manage-vm.sh" ip -n "${vmname}" | head -1)
           if ping -c 1 -W 1 "${ip}" &> /dev/null; then
             break
           fi
       done
    fi
    echo "${ip}"
}

# Try to login to the host via ssh until the connection is accepted
wait_for_ssh() {
    local -r ip="${1}"
    local -r timeout="${2:-${VM_BOOT_TIMEOUT}}"

    echo "Waiting ${timeout} for ssh access to ${ip}"

    local -r start_time=$(date +%s)
    while [ $(( $(date +%s) - start_time )) -lt "${timeout}" ] ; do
        if ssh -oConnectTimeout=10 -oBatchMode=yes -oStrictHostKeyChecking=accept-new "redhat@${ip}" "echo host is up" ; then
            return 0
        fi
        date
        sleep 5
    done
    # Return an error if non of the ssh attempts succeeded
    return 1
}

wait_for_microshift_to_be_ready() {
    local vmname="${1}"
    shift

    # Handle RUN_HOST_OVERRIDE
    vmname=$(apply_host_override "${vmname}")
    if [ -z "${vmname}" ]; then
        record_junit "${vmname}" "apply_host_override" "FAILED"
        exit 1
    fi

    # Set up kubeconfig for tests
    local -r vm_ip=$(get_vm_property "${vmname}" "ip")
    local -r full_vmname="$(full_vm_name "${vmname}")"

    if [[ "$(get_vm_property "${vmname}" rpm_kickstart 2>/dev/null)" == "installed" ]]; then
        if run_command_on_vm "${vmname}" "sudo /usr/bin/microshift healthcheck --timeout 300s"; then
            record_junit "${vmname}" "pre_test_microshift_healthcheck" "OK"
            return 0
        fi
        record_junit "${vmname}" "pre_test_microshift_healthcheck" "FAILED"
        exit 1
    fi

    # Wait for MicroShift to be ready
    if ! wait_for_greenboot "${full_vmname}" "${vm_ip}"; then
        record_junit "${vmname}" "pre_test_greenboot_check" "FAILED"
        exit 1
    fi
    record_junit "${vmname}" "pre_test_greenboot_check" "OK"
}

# Wait for greenboot health check to complete, without checking the results
wait_for_greenboot() {
    local -r vmname="${1}"
    local -r ip="${2}"

    if "${SKIP_GREENBOOT}"; then
        echo "Skipping greenboot check"
        record_junit "${vmname}" "greenboot-check" "SKIPPED"
        return 0
    fi

    echo "Waiting ${VM_GREENBOOT_TIMEOUT} for greenboot on ${vmname} to complete"

    local -r start_time=$(date +%s)
    local -r ssh_cmd="ssh -oConnectTimeout=10 -oBatchMode=yes -oStrictHostKeyChecking=accept-new redhat@${ip}"
    while [ $(( $(date +%s) - start_time )) -lt "${VM_GREENBOOT_TIMEOUT}" ] ; do
        local svc_state
        svc_state="$(${ssh_cmd} systemctl show --property=SubState --value greenboot-healthcheck || true)"
        if [ "${svc_state}" = "exited" ] ; then
            record_junit "${vmname}" "greenboot-check" "OK"
            return 0
        fi

        # Print the last log and check for terminal failure
        ${ssh_cmd} "sudo journalctl -n 10 -u greenboot-healthcheck" || true

        if [ "${svc_state}" = "failed" ] ; then
            echo "The greenboot service reported a failed state, no need to wait any longer"
            break
        fi

        date
        sleep 10
    done

    # Return an error if none of the ssh attempts succeeded
    record_junit "${vmname}" "greenboot-check" "FAILED"
    return 1
}

start_junit() {
    mkdir -p "$(dirname "${JUNIT_OUTPUT_FILE}")"

    echo "Creating ${JUNIT_OUTPUT_FILE}"

    cat - >"${JUNIT_OUTPUT_FILE}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="infrastructure for ${SCENARIO}" tests="${TESTCASES}" failures="${FAILURES}" skipped="${SKIPPED}" timestamp="${TIMESTAMP}\">
EOF
}

close_junit() {
    echo '</testsuite>' >> "${JUNIT_OUTPUT_FILE}"

    local line="<testsuite name=\"infrastructure for ${SCENARIO}\" tests=\"${TESTCASES}\" failures=\"${FAILURES}\" skipped=\"${SKIPPED}\" timestamp=\"${TIMESTAMP}\">"

    sed -i "2c${line}" "${JUNIT_OUTPUT_FILE}"
}


record_junit() {
    local vmname="$1"
    local step="$2"
    local results="$3"
    TESTCASES=$((TESTCASES+1))
    cat - >>"${JUNIT_OUTPUT_FILE}" <<EOF
<testcase classname="${SCENARIO} ${vmname}" name="${step}">
EOF

    case "${results}" in
        OK)
        ;;
        SKIP*)
        SKIPPED=$((SKIPPED+1));
        cat - >>"${JUNIT_OUTPUT_FILE}" <<EOF
<skipped message="${results}" type="${step}-skipped" />
EOF
        ;;
        *)
        FAILURES=$((FAILURES+1));
        cat - >>"${JUNIT_OUTPUT_FILE}" <<EOF
<failure message="${results}" type="${step}-failure" />
EOF
    esac

    cat - >>"${JUNIT_OUTPUT_FILE}" <<EOF
</testcase>
EOF
}


# Public function to start a VM.
#
# Creates a new VM using the scenario name and the vmname given to
# create a unique name. Uses the boot_blueprint and network
# arguments to select the ISO and networks from which to boot.
# If no network is specified, uses the "default" network.
#
# Usage: launch_vm \
#           <boot_blueprint> \
#           [--vmname <name>] \
#           [--network <name>[,<name>...]] \
#           [--network_mtu <size>] \
#           [--vm_vcpus <vcpus>] \
#           [--vm_memory <memory>] \
#           [--vm_disksize <disksize>] \
#           [--fips] \
#           [--no_network]
#
# Arguments:
#   <boot_blueprint>:               Mandatory. The name of the image blueprint
#                                   used to create the ISO that should be used
#                                   to boot the VM. This is _not_ necessarily the
#                                   image to be installed (see prepare_kickstart).
#   [--vmname <name>]:              The short name of the VM in the scenario
#                                   (e.g., "host1").
#   [--network <name>[,<name>...]]: A comma-separated list for the networks used
#                                   when creating the VM. Each network entry will
#                                   create a NIC and they are repeatable.
#   [--network_mtu <size>]:         Sets the guest-visible MTU on every NIC via
#                                   virt-install's mtu.size sub-option. Required
#                                   in addition to a libvirt network's own <mtu>
#                                   element — QEMU only negotiates a larger MTU
#                                   with the guest's virtio-net driver when the
#                                   domain's own <interface> XML requests it;
#                                   the network-level MTU alone only affects the
#                                   host-side bridge and tap devices.
#   [--no_network]:                 Do not configure any network attachments (and
#                                   therefore no NICs) for the VM.
#   [--vm_vcpus <vcpus>]:           Number of vCPUs for the VM.
#   [--vm_memory <memory>]:         Size of RAM in MB for the VM.
#   [--vm_disksize <disksize>]:     Size of disk in GB for the VM.
#   [--fips]:                       Enable FIPS mode for the VM.
launch_vm() {
    # Set default values for the optional arguments
    local vmname="host1"
    local network="default"
    local network_mtu=""
    local vm_memory=4096
    local vm_vcpus=2
    local vm_disksize=20
    local fips_mode=0
    local kernel_location="images/pxeboot"

    # Parse the mandatory arguments
    local -r boot_blueprint="${1:-}"
    if [ -z "${boot_blueprint}" ]; then
        error "Boot blueprint is not set"
        record_junit "${vmname}" "vm-launch-args" "FAILED"
        exit 1
    fi
    shift

    # Parse the optional arguments
    while [ $# -gt 0 ]; do
        case "$1" in
            --vmname|--vm_vcpus|--vm_memory|--vm_disksize|--network_mtu)
                var="${1/--/}"
                if [ -n "$2" ] && [ "${2:0:1}" != "-" ]; then
                    declare "${var}=$2"
                    shift 2
                else
                    error "Failed parsing arguments: ${var} value not set"
                    record_junit "${vmname}" "vm-launch-args" "FAILED"
                    exit 1
                fi
                ;;
            --network)
                if [ -n "$2" ] && [ "${2:0:1}" != "-" ]; then
                    network="${2//,/ }"
                    shift 2
                else
                    error "Failed parsing network argument: value not set"
                    record_junit "${vmname}" "vm-launch-args" "FAILED"
                    exit 1
                fi
                ;;
            --no_network)
                network=""
                shift
                ;;
            --fips)
                fips_mode=1
                shift
                ;;
            *)
                error "Invalid argument: ${1}"
                record_junit "${vmname}" "vm-launch-args" "FAILED"
                exit 1
                ;;
        esac
    done

    record_junit "${vmname}" "vm-launch-args" "OK"

    local -r full_vmname="$(full_vm_name "${vmname}")"
    local -r kickstart_url="${WEB_SERVER_URL}/scenario-info/${SCENARIO}/vms/${vmname}/kickstart.ks"
    local rpm_kickstart=false
    if [[ "$(get_vm_property "${vmname}" rpm_kickstart 2>/dev/null)" == "requested" ]]; then
        rpm_kickstart=true
    fi

    local -r vm_pool_name="${VM_POOL_BASENAME}-${full_vmname}"
    local -r vm_pool_dir="${VM_DISK_BASEDIR}/${vm_pool_name}"

    # See if the VM already exists
    if sudo virsh dominfo "${full_vmname}" 2>/dev/null; then
        echo "${full_vmname} already exists"
        if "${rpm_kickstart}"; then
            # The existing guest still needs the normal post-boot RPM setup.
            set_vm_property "${vmname}" rpm_kickstart false
        fi
        record_junit "${vmname}" "install_vm" "SKIP"
        return 0
    fi

    echo "Creating ${full_vmname}"

    # Create the pool if it does not exist
    if [ ! -d "${vm_pool_dir}" ] ; then
        mkdir -p "${vm_pool_dir}"
    fi
    if ! sudo virsh pool-info "${vm_pool_name}" &>/dev/null; then
        sudo virsh pool-define-as "${vm_pool_name}" dir --target "${vm_pool_dir}"
        sudo virsh pool-build "${vm_pool_name}"
        sudo virsh pool-start "${vm_pool_name}"
        sudo virsh pool-autostart "${vm_pool_name}"
    fi

    # Prepare network and extra arguments for the VM creation
    # depending on the number of requested NICs and other parameters
    local vm_loc_args
    local vm_network_args
    local vm_extra_args
    local vm_initrd_inject
    vm_loc_args="--location ${VM_DISK_BASEDIR}/${boot_blueprint}.iso,initrd=${kernel_location}/initrd.img,kernel=${kernel_location}/vmlinuz"
    vm_network_args=""
    vm_extra_args="fips=${fips_mode}"
    vm_initrd_inject=""

    # Specify the right console device per each platform. The baud rate
    # setting boost may result in slightly improved speed.
    # The device name is a mandatory option on x86_64 to get the console
    # output from virt-install, but optional on aarch64 platform.
    case "${UNAME_M}" in
    x86_64)
        vm_extra_args+=" console=ttyS0,115200n8 inst.notmux"
        ;;
    aarch64)
        vm_extra_args+=" console=ttyAMA0,115200n8 inst.notmux"
        ;;
    esac

    # Attach the graphical console if specified in the scenario settings
    local graphics_args
    graphics_args="none"
    if "${VNC_CONSOLE}"; then
        graphics_args="vnc,listen=0.0.0.0"
    else
        # The inst.cmdline mode does not allow any interaction and it ensures
        # that %onerror kickstart handlers are executed on failure
        vm_extra_args+=" inst.cmdline"
    fi

    for n in ${network}; do
        # For simplicity we assume that network filters are named the same as the networks
        # If there is a filter with the same name as the network, attach it to the NIC
        if [ "${n}" = "sriov" ] ; then
            vm_network_args+="--network network=default,model=igb"
        else
            vm_network_args+="--network network=${n},model=virtio"
        fi

        if sudo virsh nwfilter-list | awk '{print $2}' | grep -qx "${n}"; then
            vm_network_args+=",filterref=${n}"
        fi

        # Propagate MTU to the domain interface (see --network_mtu doc above).
        if [ -n "${network_mtu}" ]; then
            vm_network_args+=",mtu.size=${network_mtu}"
        fi

        vm_network_args+=" "
    done
    if [ -z "${vm_network_args}" ] ; then
        vm_network_args="--network none"
    fi

    # Inject the kickstart file and all its includes into the image
    local -r kickstart_file=$(mktemp /tmp/kickstart.XXXXXXXX.ks)
    local -r kickstart_idir=$(mktemp -d /tmp/kickstart-includes.XXXXXXXX)
    # Download and inject the kickstart main file
    local -r http_code=$(curl -o "${kickstart_file}" -s -w "%{http_code}" "${kickstart_url}")
    if [ "${http_code}" -ne 200 ] ; then
        error "Failed to load kickstart file from ${kickstart_url}"
        exit 1
    fi
    vm_extra_args+=" inst.ks=file:/$(basename "${kickstart_file}")"
    vm_initrd_inject+=" --initrd-inject ${kickstart_file}"
    # Download and inject all the kickstart include files
    wget -r -q -nd -A "*.cfg" -P "${kickstart_idir}" "$(dirname "${kickstart_url}")/"
    for cfg_file in "${kickstart_idir}"/*.cfg ; do
        vm_initrd_inject+=" --initrd-inject ${cfg_file}"
    done
    # Implement retries on VM creation that can time out when pulling
    # ostree commits or any other installation error
    local vm_created=false
    local attempt=1
    local max_attempts=2
    while true ; do
        # Make sure the virt-install command times out after a predefined period.
        # The 'timeout' command sends the HUP signal and, if the process does not
        # exit after 1m, it sends the KILL signal to terminate the process.
        # Note: Using the '--wait <time>' virt-install options may not work for
        # failed installations when 'unbuffer' command is used.
        local timeout_install="timeout -v --kill-after=1m ${VM_BOOT_TIMEOUT}s"
        # When bash creates a background job (using `&`),
        # the bg job does not get its own TTY.
        # If the TTY is not provided, virt-install refuses
        # to attach to the console. `unbuffer` provides the TTY.
        if (
            credential_disk=()
            if "${rpm_kickstart}"; then
                # The stage-2 installer cannot see arbitrary initramfs files.
                # Keep credentials on a separate read-only disc, outside artifacts.
                credential_iso=$(mktemp "${vm_pool_dir}/rpm-credentials.XXXXXXXX") || exit 1
                trap 'sudo rm -f -- "${credential_iso}"' EXIT
                genisoimage -quiet -r -V USHIFT_RHSM -o "${credential_iso}" -graft-points \
                    org=/tmp/subscription-manager-org \
                    activation-key=/tmp/subscription-manager-act-key || exit 1
                sudo chgrp qemu "${credential_iso}" || exit 1
                chmod 0640 "${credential_iso}" || exit 1
                credential_disk=(--disk "path=${credential_iso},device=cdrom,bus=scsi,target.dev=sdc,readonly=on")
            fi

            # shellcheck disable=SC2086
            ${timeout_install} unbuffer sudo virt-install \
                --autoconsole text \
                --graphics "${graphics_args}" \
                --name "${full_vmname}" \
                --vcpus "${vm_vcpus}" \
                --memory "${vm_memory}" \
                --disk "pool=${vm_pool_name},size=${vm_disksize}" \
                "${credential_disk[@]}" \
                ${vm_network_args} \
                --events on_reboot=restart \
                --noreboot \
                ${vm_loc_args} \
                --extra-args "${vm_extra_args}" \
                ${vm_initrd_inject} \
                --wait || exit 1

            if "${rpm_kickstart}"; then
                sudo virsh detach-disk "${full_vmname}" sdc --config || exit 1
                sudo rm -f -- "${credential_iso}" || exit 1
                trap - EXIT
            fi
        ); then

            # Stop retrying when VM is created successfully
            vm_created=true
            break
        fi

        # Check if VM creation should be retried
        ((attempt++)) || true
        if [ ${attempt} -gt ${max_attempts} ] ; then
            echo "Error running virt-install: giving up on attempt ${attempt}"
            break
        fi

        # Retry the operation on error
        local backoff=$(( attempt * 5 ))
        echo "Error running virt-install: retrying in ${backoff}s on attempt ${attempt}"
        sleep "${backoff}"

        # Cleanup the failed VM before trying to recreate it
        # Keep the storage pool for the subsequent VM creation
        remove_vm "${vmname}" true
    done

    if ${vm_created} ; then
        record_junit "${vmname}" "install_vm" "OK"
    else
        # Make sure to stop the VM on error before the control is returned.
        # This is necessary not to leave running qemu child processes so that
        # the caller considers the script fully complete.
        # Note: this option is disabled automatically in interactive sessions
        # for easier troubleshooting of failed installations.
        if [ ! -t 0 ] ; then
            sudo virsh destroy "${full_vmname}" || true
        fi
        record_junit "${vmname}" "install_vm" "FAILED"
        return 1
    fi
    sudo virsh start "${full_vmname}"

    # If there is at least 1 NIC attached, wait for an IP to be assigned and poll for SSH access
    if  [ -n "${network}" ]; then
        # Wait for an IP to be assigned
        echo "Waiting for VM ${full_vmname} to have an IP"
        local -r ip=$(get_vm_ip "${full_vmname}")
        if [ -z "${ip}" ]; then
            echo "VM ${full_vmname} has no IP"
            record_junit "${vmname}" "ip-assignment" "FAILED"
            return 1
        fi

        echo "VM ${full_vmname} has IP ${ip}"
        record_junit "${vmname}" "ip-assignment" "OK"

        # Remove any previous key info for the host
        if [ -f "${HOME}/.ssh/known_hosts" ]; then
            echo "Clearing known_hosts entry for ${ip}"
            ssh-keygen -R "${ip}"
        fi

        # Record the IP of this VM so our caller can use it to configure
        # port forwarding and the firewall.
        set_vm_property "${vmname}" "ip" "${ip}"

        # Set the defaults for the various ports so that connections
        # from the hypervisor to the VM work.
        set_vm_property "${vmname}" "ssh_port" "22"
        set_vm_property "${vmname}" "api_port" "6443"
        set_vm_property "${vmname}" "lb_port" "5678"

        if wait_for_ssh "${ip}"; then
            record_junit "${vmname}" "ssh-access" "OK"
            if "${rpm_kickstart}"; then
                set_vm_property "${vmname}" rpm_kickstart installed
            fi
        else
            record_junit "${vmname}" "ssh-access" "FAILED"
            return 1
        fi
    else
        # Record no-IP for offline VMs to signal special sos report collection technique
        mkdir -p "${SCENARIO_INFO_DIR}/${SCENARIO}/vms/${vmname}"
        touch "${SCENARIO_INFO_DIR}/${SCENARIO}/vms/${vmname}/ip"

        echo "VM ${full_vmname} has no NICs, skipping IP assignment and ssh polling"
        # Anything other than "OK" status is reported as an error
        record_junit "${vmname}" "ip-assignment" "OK"
        record_junit "${vmname}" "ssh-access" "OK"
    fi

    echo "${full_vmname} is up and ready"
}

# Clean up the resources for one VM, optionally skipping storage pool removal
remove_vm() {
    local -r vmname="${1}"
    local -r keep_pool="${2:-false}"
    local -r full_vmname="$(full_vm_name "${vmname}")"

    # Remove the actual VM
    if sudo virsh dumpxml "${full_vmname}" >/dev/null; then
        if ! sudo virsh dominfo "${full_vmname}" | grep '^State' | grep -q 'shut off'; then
            sudo virsh destroy --graceful "${full_vmname}" || true
        fi
        if ! sudo virsh dominfo "${full_vmname}" | grep '^State' | grep -q 'shut off'; then
            sudo virsh destroy "${full_vmname}" || true
        fi
        sudo virsh undefine --nvram "${full_vmname}"
    fi

    # Remove the VM storage pool
    if ! ${keep_pool} ; then
        local -r vm_pool_name="${VM_POOL_BASENAME}-${full_vmname}"
        if sudo virsh pool-info "${vm_pool_name}" &>/dev/null; then
            sudo virsh pool-destroy "${vm_pool_name}"
            sudo virsh pool-undefine "${vm_pool_name}"
        fi

        # Remove the pool directory
        # ShellCheck: Using "${var:?}" to ensure this never expands to '/*'
        rm -rf "${VM_DISK_BASEDIR:?}/${vm_pool_name}"

        # Remove the info file so something processing the VMs does not
        # assume the file exists. This is most useful in a local setting.
        rm -rf "${SCENARIO_INFO_DIR}/${SCENARIO}/vms/${vmname}"
    else
        # Remove VM disk files
        rm -f "${VM_DISK_BASEDIR}/${vm_pool_name}/*"
    fi
}

# Power off all the VMs of the scenario without undefining them or
# removing their storage. Frees the vCPUs and memory on the hypervisor
# while keeping the domains and disks available for inspection.
shutdown_scenario_vms() {
    local vmdir
    local vmname
    local full_vmname
    for vmdir in "${SCENARIO_INFO_DIR}/${SCENARIO}"/vms/*; do
        if [ ! -d "${vmdir}" ]; then
            # skip log files, etc.
            continue
        fi
        vmname="$(basename "${vmdir}")"
        full_vmname="$(full_vm_name "${vmname}")"
        if sudo virsh dumpxml "${full_vmname}" >/dev/null; then
            if ! sudo virsh dominfo "${full_vmname}" | grep '^State' | grep -q 'shut off'; then
                sudo virsh destroy --graceful "${full_vmname}" || true
            fi
            if ! sudo virsh dominfo "${full_vmname}" | grep '^State' | grep -q 'shut off'; then
                sudo virsh destroy "${full_vmname}" || true
            fi
        fi
    done
}


# Configure the firewall in the VM based on the instructions in the documentation.
configure_vm_firewall() {
    local -r vmname="$1"

    local -r api_port=$(get_vm_property "${vmname}" api_port)

    # ssh, just to be sure
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=public --add-port=22/tcp"

    # Installation instructions
    # - On-host pod communication
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=trusted --add-source=10.42.0.0/16"
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=trusted --add-source=169.254.169.1"
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=trusted --add-source=fd01::/48"

    # Networking / firewall configuration instructions
    # - Incoming for the router
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=public --add-port=80/tcp"
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=public --add-port=443/tcp"
    # - mdns
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=public --add-port=5353/udp"
    # - Incoming for the API server
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=public --add-port=${api_port}/tcp"
    # - Incoming for NodePort services
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=public --add-port=30000-32767/tcp"
    run_command_on_vm "${vmname}" "sudo firewall-cmd --permanent --zone=public --add-port=30000-32767/udp"

    # Reload the firewall configuration
    run_command_on_vm "${vmname}" "sudo firewall-cmd --reload"
}

# Configure ephemeral per-VM sigstore signing for the local loopback test
# registries (127.0.0.1:5000 and 127.0.0.1:5001, used by
# kubelet-mock-credential-provider-test) when sigstore verification is enabled.
configure_local_registry_sigstore() {
    local -r vmname="$1"

    run_command_on_vm "${vmname}" "sudo bash -se" <<'EOF'
rm -f /etc/containers/microshift-test-sigstore.private /etc/containers/microshift-test-sigstore.pub
skopeo generate-sigstore-key \
    --output-prefix /etc/containers/microshift-test-sigstore \
    --passphrase-file /dev/null

cat > /etc/containers/registries.d/microshift-test-registries.yaml <<'REGEOF'
docker:
    "127.0.0.1:5000":
        use-sigstore-attachments: true
    "127.0.0.1:5001":
        use-sigstore-attachments: true
REGEOF

jq '
    .transports.docker["127.0.0.1:5000"] = [{
        "type": "sigstoreSigned",
        "keyPath": "/etc/containers/microshift-test-sigstore.pub",
        "signedIdentity": {"type": "matchRepoDigestOrExact"}
    }]
    | .transports.docker["127.0.0.1:5001"] = [{
        "type": "sigstoreSigned",
        "keyPath": "/etc/containers/microshift-test-sigstore.pub",
        "signedIdentity": {"type": "matchRepoDigestOrExact"}
    }]
' /etc/containers/policy.json > /etc/containers/policy.json.tmp
cp /etc/containers/policy.json.tmp /etc/containers/policy.json
rm -f /etc/containers/policy.json.tmp

if systemctl is-active --quiet crio ; then
    systemctl restart crio
fi
EOF
}

#
# RPM repository configuration helpers.
# Used by RPM-based scenario scripts to configure yum/dnf repos on VMs.
#

# Configure a yum repository on host1 using CDN entitlement certificates
# for authentication. Discovers the entitlement cert and key from
# /etc/pki/entitlement/ on the VM and writes a .repo file with GPG
# and SSL verification enabled.
#
# Arguments:
#   repo_id  -- Repository identifier used as the .repo filename and
#               section name (e.g. "rhocp-4.18").
#   repo_name -- Human-readable repository name.
#   baseurl   -- CDN URL for the repository content.
configure_cdn_repo() {
    local -r repo_id=$1
    local -r repo_name=$2
    local -r baseurl=$3

    local -r cert=$(run_command_on_vm host1 "ls /etc/pki/entitlement/[0-9]*.pem | grep -v '\-key.pem' | head -n1")
    local -r key=$(run_command_on_vm host1 "ls /etc/pki/entitlement/[0-9]*-key.pem | head -n1")
    local -r tmp_file=$(mktemp)

    tee "${tmp_file}" >/dev/null <<EOF
[${repo_id}]
name=${repo_name}
baseurl=${baseurl}
enabled=1
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-redhat-release
sslverify=1
sslcacert=/etc/rhsm/ca/redhat-uep.pem
sslclientcert=${cert}
sslclientkey=${key}
EOF
    copy_file_to_vm host1 "${tmp_file}" "${tmp_file}"
    run_command_on_vm host1 "sudo cp '${tmp_file}' '/etc/yum.repos.d/${repo_id}.repo'"
    rm -f "${tmp_file}"
}

# Enable the Red Hat OpenShift Container Platform (rhocp) RPM repository
# on host1. The first argument selects the method:
#   - A 1-2 digit number (minor version): on RHEL 9, enables the repo via
#     subscription-manager; on other RHEL versions, creates a CDN-backed
#     repo file via configure_cdn_repo.
#   - An HTTP URL: writes a .repo file pointing at a beta mirror with
#     GPG checking disabled.
#   - Empty string: no-op (the repo may not exist yet).
#
# Arguments:
#   rhocp -- Minor version number (e.g. "18") or beta mirror URL.
#   major -- OCP major version (e.g. "4").
#   minor -- OCP minor version, used in the .repo filename for beta mirrors.
configure_rhocp_repo() {
    local -r rhocp=$1
    local -r major=$2
    local -r minor=$3

    # The repository may be empty if the beta mirror is not up yet
    if [[ -z "${rhocp}" ]] ; then
        return
    fi

    if [[ "${rhocp}" =~ ^[0-9]{1,2}$ ]]; then
        local -r rhel_ver=$(run_command_on_vm host1 "rpm -E %{rhel}")
        if [[ "${rhel_ver}" == "9" ]]; then
            run_command_on_vm host1 \
                "sudo subscription-manager repos --enable rhocp-${major}.${rhocp}-for-rhel-9-\$(uname -m)-rpms"
        else
            local -r arch=$(uname -m)
            configure_cdn_repo \
                "rhocp-${major}.${rhocp}" \
                "Red Hat OpenShift ${major}.${rhocp} for RHEL 9" \
                "https://cdn.redhat.com/content/dist/layered/rhel9/${arch}/rhocp/${major}.${rhocp}/os"
        fi
    elif [[ "${rhocp}" =~ ^http ]]; then
        local -r ocp_repo_name="rhocp-${major}.${minor}-for-rhel-9-mirrorbeta-rpms"
        local -r tmp_file=$(mktemp)

        tee "${tmp_file}" >/dev/null <<EOF
[${ocp_repo_name}]
name=Beta rhocp RPMs for RHEL 9
baseurl=${rhocp}
enabled=1
gpgcheck=0
skip_if_unavailable=0
EOF
        copy_file_to_vm host1 "${tmp_file}" "${tmp_file}"
        run_command_on_vm host1 "sudo cp '${tmp_file}' '/etc/yum.repos.d/${ocp_repo_name}.repo'"
        rm -f "${tmp_file}"
    fi
}

# Enable the fast-datapath RPM repository on host1. On RHEL 9 the repo
# is enabled via subscription-manager; on other RHEL versions a CDN-backed
# repo file is created via configure_cdn_repo.
configure_fast_datapath_repo() {
    local -r rhel_ver=$(run_command_on_vm host1 "rpm -E %{rhel}")
    if [[ "${rhel_ver}" == "9" ]]; then
        run_command_on_vm host1 \
            "sudo subscription-manager repos --enable fast-datapath-for-rhel-9-\$(uname -m)-rpms"
    else
        local -r arch=$(uname -m)
        configure_cdn_repo \
            "fast-datapath" \
            "Red Hat Fast Datapath for RHEL 9" \
            "https://cdn.redhat.com/content/dist/layered/rhel9/${arch}/fast-datapath/os"
    fi
}

# Prepare an RPM installation, falling back to post-boot setup for developers
# who register interactively. Additional arguments name optional MicroShift RPMs.
prepare_rpm_kickstart() {
    local -r vmname="$1"
    local -r rhel_version="$2"
    shift 2
    local ipv6_only=false
    if [[ "${1:-}" == "--ipv6-only" ]]; then
        ipv6_only=true
        shift
    fi

    if [[ ! -e /tmp/subscription-manager-org && ! -e /tmp/subscription-manager-act-key ]]; then
        prepare_kickstart "${vmname}" kickstart-liveimg.ks.template "" false "${ipv6_only}"
        set_vm_property "${vmname}" rpm_kickstart false
        return
    fi
    if [[ ! -s /tmp/subscription-manager-org || ! -s /tmp/subscription-manager-act-key ]]; then
        error "Incomplete subscription-manager credentials for RPM Kickstart"
        return 1
    fi
    if [[ -z "${LOCAL_REPO}" ]]; then
        error "LOCAL_REPO is not set"
        return 1
    fi

    local target_version
    target_version=$(local_rpm_version) || return
    local -a packages=("microshift-${target_version}")
    local pkg
    for pkg in "$@"; do
        packages+=("${pkg}-${target_version}")
    done
    if ! "${SKIP_PCP}"; then
        packages+=(pcp-zeroconf)
    fi

    prepare_kickstart "${vmname}" kickstart-rpm.ks.template "" false "${ipv6_only}"
    {
        printf 'rhel_version=%q\n' "${rhel_version}"
        printf 'major_version=%q\n' "${MAJOR_VERSION}"
        printf 'minor_version=%q\n' "${MINOR_VERSION}"
        printf 'rhocp=%q\n' "${RHOCP_MINOR_Y}"
        printf 'rhocp_beta=%q\n' "${RHOCP_MINOR_Y_BETA}"
        printf 'local_repo_url=%q\n' "${WEB_SERVER_URL}/rpm-repos/$(basename "${LOCAL_REPO}")"
        printf 'skip_pcp=%q\n' "${SKIP_PCP}"
        printf 'packages=('
        printf ' %q' "${packages[@]}"
        printf ' )\n'
    } > "$(vm_property_filename "${vmname}" rpm-install-settings.cfg)"
    set_vm_property "${vmname}" rpm_kickstart requested
}

# Configure a bare or reused RHEL VM for RPM-based MicroShift testing.
# Sets up firewall, RHSM, PCP, RPM repos, installs MicroShift from source-built
# RPMs, and waits for all pods to be ready.
#
# Arguments:
#   vmname       -- VM name (e.g. "host1")
#   rhel_version -- e.g. "9.8" or "10.2"
#   [extra...]   -- optional MicroShift subpackages to install alongside the
#                   base microshift RPM (e.g. "microshift-ai-model-serving").
#                   Each is pinned to the same locally-built version.
configure_rpm_scenario() {
    local -r vmname="$1"
    local -r rhel_version="$2"
    shift 2
    local -a optional_packages=("$@")

    if [[ "$(get_vm_property "${vmname}" rpm_kickstart 2>/dev/null)" == "installed" ]]; then
        return 0
    fi

    if [[ -z "${LOCAL_REPO}" ]]; then
        echo "ERROR: LOCAL_REPO is not set" >&2
        return 1
    fi

    local reponame
    reponame=$(basename "${LOCAL_REPO}")
    local -r reponame
    local -r repo_url="${WEB_SERVER_URL}/rpm-repos/${reponame}"
    local target_version
    target_version=$(local_rpm_version)
    local -r target_version

    configure_vm_firewall "${vmname}"
    subscription_manager_register "${vmname}"
    run_command_on_vm "${vmname}" "sudo subscription-manager release --set ${rhel_version}"
    configure_vm_pcp "${vmname}"

    configure_rhocp_repo "${RHOCP_MINOR_Y}"       "${MAJOR_VERSION}" "${MINOR_VERSION}"
    configure_rhocp_repo "${RHOCP_MINOR_Y_BETA}"  "${MAJOR_VERSION}" "${MINOR_VERSION}"
    configure_fast_datapath_repo
    configure_microshift_mirror "${repo_url}"

    local -a packages=("microshift-${target_version}")
    local pkg
    for pkg in "${optional_packages[@]}"; do
        packages+=("${pkg}-${target_version}")
    done
    run_command_on_vm "${vmname}" "sudo dnf install -y --allowerasing ${packages[*]}"
    run_command_on_vm "${vmname}" "sudo systemctl enable --now microshift.service"
    run_command_on_vm "${vmname}" "sudo /usr/bin/microshift healthcheck --timeout 300s"
}

# Configure a MicroShift RPM mirror repository on host1. Used in upgrade
# and presubmit scenarios to make a previous MicroShift release available
# for installation before testing an upgrade to the current version.
# No-op when repo is empty or is a non-URL repo name (i.e. an already
# enabled subscription-manager repo).
#
# Arguments:
#   repo -- Mirror URL, subscription-manager repo name, or empty string.
configure_microshift_mirror() {
    local -r repo=$1

    # `repo` might be empty if we install microshift from rhocp
    if [[ -z "${repo}" ]] ; then
        return
    fi

    # `repo` might be an enabled repo from a released version instead
    # of a mirror.
    if [[ ! "${repo}" =~ ^http ]]; then
        return
    fi

    local -r tmp_file=$(mktemp)
    tee "${tmp_file}" >/dev/null <<EOF
[microshift-mirror-rpms]
name=MicroShift Mirror
baseurl=${repo}
enabled=1
gpgcheck=0
skip_if_unavailable=0
EOF
    copy_file_to_vm host1 "${tmp_file}" "${tmp_file}"
    run_command_on_vm host1 "sudo cp '${tmp_file}' /etc/yum.repos.d/microshift-mirror-rpms.repo"
    rm -f "${tmp_file}"
}

# Function to report the full version of locally built RPMs, e.g. "4.17.0"
local_rpm_version() {
    if [ ! -d "${LOCAL_REPO}" ]; then
        "${TESTDIR}/bin/build_rpms.sh"
    fi

    local -r release_info_rpm=$(find "${LOCAL_REPO}" -name 'microshift-release-info-*.rpm' | sort | tail -n 1)
    if [ -z "${release_info_rpm}" ]; then
        error "Failed to find microshift-release-info RPM in ${LOCAL_REPO}"
        exit 1
    fi
    rpm -q --queryformat '%{version}-%{release}' "${release_info_rpm}" 2>/dev/null
}

# Public function to enable or disable a Stress Condition
#
# Enables or disables a Condition to limit a resource
# at OS level limiting resources (latency, bandwidth, packet loss, memory, disk...)
# to a given value for development and testing purposes.
#
# Arguments
#  vmname -- The short name of the VM in the scenario (e.g., "host1")
#  action -- "enable" or "disable"
#  condition -- The name of the resource to be be limited
#  value  -- The target value for the Stress Condition
stress_testing() {
    local -r vmname="${1}"
    local -r action="${2}"
    local -r condition="${3}"
    local -r value="${4}"

    local -r ssh_host="$(get_vm_property "${vmname}" ip)"
    local -r ssh_user=redhat
    local -r ssh_port="$(get_vm_property "${vmname}" ssh_port)"
    local -r ssh_pkey="${SSH_PRIVATE_KEY:-}"

    if [ "${action}" == "enable" ]; then
        echo "${action}d stress condition: ${condition} ${value}"
        "${SCRIPTDIR}/stress_testing.sh" -e "${condition}" -v "${value}" -h "${ssh_host}" -u "${ssh_user}" -p "${ssh_port}" -k "${ssh_pkey}"
    elif [ "${action}" == "disable" ]; then
        echo "${action}d stress condition: ${condition}"
        "${SCRIPTDIR}/stress_testing.sh" -d "${condition}" -h "${ssh_host}" -u "${ssh_user}" -p "${ssh_port}" -k "${ssh_pkey}"
    else
        error "Invalid Stress Testing action"
        exit 1
    fi
}

# Apply RUN_HOST_OVERRIDE logic if needed
apply_host_override() {
    local vmname="$1"

    if [[ -n "${RUN_HOST_OVERRIDE}" ]]; then
        vmname="${RUN_HOST_OVERRIDE}"
        local -r full_vmname="$(full_vm_name "${vmname}")"
        local -r ip=$(get_vm_ip "${full_vmname}")

        if [ -z "${ip}" ]; then
            echo "VM ${full_vmname} has no IP" >&2
            return 1
        fi
        set_vm_property "${vmname}" "ip" "${ip}"
        set_vm_property "${vmname}" "ssh_port" "22"
        set_vm_property "${vmname}" "api_port" "6443"
        set_vm_property "${vmname}" "lb_port" "5678"
    fi

    echo "${vmname}"
}

# Run the tests for the current scenario
run_tests() {
    local vmname="${1}"
    # Handle RUN_HOST_OVERRIDE
    vmname=$(apply_host_override "${vmname}")
    if [ -z "${vmname}" ]; then
        record_junit "${vmname}" "apply_host_override" "FAILED"
        exit 1
    fi

    shift
    echo "Running tests with $# args" "$@"

    if [ ! -d "${RF_VENV}" ]; then
        "${ROOTDIR}/scripts/fetch_tools.sh" "robotframework" || {
            record_junit "${vmname}" "robot_framework_environment" "FAILED"
            exit 1
        }
    fi
    record_junit "${vmname}" "robot_framework_environment" "OK"

    local rf_binary="${RF_VENV}/bin/robot"
    if [ ! -f "${rf_binary}" ]; then
        error "robot is not installed to ${rf_binary}"
        record_junit "${vmname}" "robot_framework_installed" "FAILED"
        exit 1
    fi
    record_junit "${vmname}" "robot_framework_installed" "OK"

    local -r rf_version_installed=$("${RF_VENV}/bin/pip" list --format json | jq -r '.[] | select(.name == "robotframework") | .version')
    local -r rf_version_expected=$(grep 'robotframework==' "${ROOTDIR}/test/requirements.txt" | cut -d'=' -f3)
    if [ "${rf_version_installed}" != "${rf_version_expected}" ]; then
        echo "RF version mismatch: installed ${rf_version_installed}, expected ${rf_version_expected} - reinstalling"
        rm -r "${RF_VENV}"
        "${ROOTDIR}/scripts/fetch_tools.sh" "robotframework" || {
            record_junit "${vmname}" "robot_framework_upgrade" "FAILED"
            exit 1
        }
    fi

    # Make sure oc command is available
    if ! command -v oc &> /dev/null ; then
        "${ROOTDIR}/scripts/fetch_tools.sh" "oc" || {
            record_junit "${vmname}" "oc_installed" "FAILED"
            exit 1
        }
    fi
    record_junit "${vmname}" "oc_installed" "OK"

    # The IP file is created empty during the launch VM phase if the VM is has no NICs. This is the queue to skip
    # the variable file creation and greenboot check.
    local test_is_online="true"
    if  [ -z "$(cat "$(vm_property_filename "${vmname}" "ip")")" ]; then
        test_is_online="false"
    fi

    local variable_file
    if [ "${test_is_online}" == "true" ]; then
        for p in "ssh_port" "api_port" "lb_port" "ip"; do
            f="$(vm_property_filename "${vmname}" "${p}")"
            if [ ! -f "${f}" ]; then
                error "Cannot read ${f}"
                record_junit "${vmname}" "access_vm_property ${p}" "FAILED"
                exit 1
            fi
            record_junit "${vmname}" "access_vm_property ${p}" "OK"
        done
        local -r ssh_port=$(get_vm_property "${vmname}" "ssh_port")
        local -r api_port=$(get_vm_property "${vmname}" "api_port")
        local -r lb_port=$(get_vm_property "${vmname}" "lb_port")
        local -r vm_ip=$(get_vm_property "${vmname}" "ip")
        local -r full_vmname="$(full_vm_name "${vmname}")"

        local variable_file="${SCENARIO_INFO_DIR}/${SCENARIO}/variables.yaml"
        echo "Writing variables to ${variable_file}"
        mkdir -p "$(dirname "${variable_file}")"
        cat - <<EOF | tee "${variable_file}"
VM_IP: ${vm_ip}
API_PORT: ${api_port}
LB_PORT: ${lb_port}
USHIFT_HOST: ${vm_ip}
USHIFT_USER: "${USHIFT_USER:-redhat}"
SSH_PRIV_KEY: "${SSH_PRIVATE_KEY:-}"
SSH_PORT: ${ssh_port}
EOF
        # Populate variables for additional VMs in this scenario
        local vms_dir="${SCENARIO_INFO_DIR}/${SCENARIO}/vms"
        for vm_dir in "${vms_dir}"/*/; do
            [ -d "${vm_dir}" ] || continue
            local other_vm
            other_vm=$(basename "${vm_dir}")
            [ "${other_vm}" = "${vmname}" ] && continue

            local var_prefix
            var_prefix=$(echo "${other_vm}" | tr '[:lower:]-' '[:upper:]_')
            for prop in ip ssh_port api_port lb_port; do
                local prop_file="${vm_dir}/${prop}"
                [ -f "${prop_file}" ] || continue
                local val
                val=$(cat "${prop_file}")
                local var_name
                var_name="${var_prefix}_$(echo "${prop}" | tr '[:lower:]' '[:upper:]')"
                echo "${var_name}: ${val}" | tee -a "${variable_file}"
            done
        done

        wait_for_microshift_to_be_ready "${vmname}"
    fi

    # Make sure the test execution times out after a predefined period.
    # The 'timeout' command sends the HUP signal and, if the test does not
    # exit after 5m, it sends the KILL signal to terminate the process.
    local var_arg=${variable_file:+-V "${variable_file}"}
    local timeout_robot="timeout -v --kill-after=5m ${TEST_EXECUTION_TIMEOUT} ${rf_binary}"
    if [ -t 0 ]; then
        # Disable timeout for interactive mode when stdin is a terminal.
        # This is necessary for proper handling of test interruption by user.
        timeout_robot="${rf_binary}"
    fi

    export SKIP_SOS # For sos-on-failure-listener.py

    # shellcheck disable=SC2086
    if ! ${timeout_robot} \
        --name "${SCENARIO}" \
        --randomize "${TEST_RANDOMIZATION}" \
        --exclude "${TEST_EXCLUDES}" \
        --loglevel TRACE \
        --listener "${TESTDIR}/resources/sos-on-failure-listener.py" \
        --pythonpath "${TESTDIR}/resources" \
        --outputdir "${SCENARIO_INFO_DIR}/${SCENARIO}" \
        --debugfile "${SCENARIO_INFO_DIR}/${SCENARIO}/rf-debug.log" \
        -x junit.xml \
        ${var_arg} \
        "$@" ; then
        # Log junit message on the command timeout
        if [ $? -ge 124 ] ; then
            record_junit "${vmname}" "run_test_timed_out_${TEST_EXECUTION_TIMEOUT}" "FAILED"
        fi
        return 1
    fi
}

load_global_settings() {
    local filename="${TESTDIR}/scenario_settings.sh"
    if [ ! -f "${filename}" ]; then
        error "No ${filename}"
        exit 1
    fi

    # shellcheck source=/dev/null
    source "${filename}"

    if [ -z "${SSH_PUBLIC_KEY}" ]; then
        error "Set SSH_PUBLIC_KEY in ${filename}"
        exit 1
    fi

    REDHAT_AUTHORIZED_KEYS="$(cat "${SSH_PUBLIC_KEY}")"
}

## High-level action functions from command line arguments

load_scenario_script() {
    if [ ! -f "${SCENARIO_SCRIPT}" ]; then
        error "No scenario at ${SCENARIO_SCRIPT}"
        exit 1
    fi

    # shellcheck source=/dev/null
    source "${SCENARIO_SCRIPT}"
}

# Load the plugin for registering with subscription
# manager. SUBSCRIPTION_MANAGER_PLUGIN should point to a bash script
# that can be sourced to provide a function called
# `subscription_manager_register`. The function must take 1 argument,
# the name of the VM within the current scenario. It should update
# that VM so that it is registered with a Red Hat software
# subscription to allow packages to be installed. The default
# implementation handles the automated workflow used in CI and a
# manual workflow useful for developers running a single scenario
# interactively.
load_subscription_manager_plugin() {
    if [ ! -f "${SUBSCRIPTION_MANAGER_PLUGIN}" ]; then
        error "No subscription manager plugin at ${SUBSCRIPTION_MANAGER_PLUGIN}"
        exit 1
    fi

    # shellcheck source=/dev/null
    source "${SUBSCRIPTION_MANAGER_PLUGIN}"
}

# Check if dependencies are running, and if not, start them
#   - nginx server
#   - registry mirror
check_dependencies() {
    if [ $(pgrep -cx -U "$(id -u)" nginx) -eq 0 ] ; then
        "${TESTDIR}/bin/manage_webserver.sh" "start"
    fi

    if ! sudo podman ps --format '{{.Names}}' | grep -q ^microshift-quay  ; then
        "${TESTDIR}/bin/mirror_registry.sh"
    fi
}

action_create() {
    start_junit
    trap "close_junit" EXIT

    if ! load_global_settings; then
        record_junit "setup" "load_global_settings" "FAILED"
        return 1
    fi
    record_junit "setup" "load_global_settings" "OK"

    if ! load_subscription_manager_plugin; then
        record_junit "setup" "load_subscription_manager_plugin" "FAILED"
        return 1
    fi
    record_junit "setup" "load_subscription_manager_plugin" "OK"

    if ! load_scenario_script; then
        record_junit "setup" "load_scenario_script" "FAILED"
        return 1
    fi
    record_junit "setup" "load_scenario_script" "OK"

    # Set the exit handler to attempt PCP and SOS report collection and error logging
    # - Preserve the original exit code
    # - Log junit message on failure
    # - Override the exit code if sos report collection fails
    # shellcheck disable=SC2154
    trap 'rc=$? ; \
        [ "${rc}" -ne 0 ] && record_junit "setup" "scenario_create_vms" "FAILED" ; \
        collect_pcp_reports || true ; \
        sos_report true || rc=1 ; \
        close_junit ; exit "${rc}"' EXIT

    check_dependencies

    scenario_create_vms
    record_junit "setup" "scenario_create_vms" "OK"
}

action_cleanup() {
    load_global_settings
    load_scenario_script
    scenario_remove_vms
}

action_login() {
    load_global_settings
    local vmname
    if [ $# -eq 0 ]; then
        vmname="host1"
    else
        vmname="$1"
    fi

    ssh_port=$(get_vm_property "${vmname}" "ssh_port" || true)
    ip=$(get_vm_property "${vmname}" "ip")

    if [ -z "${ssh_port}" ] ; then
        local -r full_vmname="$(full_vm_name "${vmname}")"
        sudo virsh console "${full_vmname}"
    else
        ssh "redhat@${ip}" -p "${ssh_port}"
    fi
}

action_run() {
    start_junit
    trap "close_junit" EXIT

    if ! load_global_settings; then
        record_junit "run" "load_global_settings" "FAILED"
        return 1
    fi
    record_junit "run" "load_global_settings" "OK"

    if ! load_scenario_script; then
        record_junit "run" "load_scenario_script" "FAILED"
        return 1
    fi
    record_junit "run" "load_scenario_script" "OK"

    # Set the exit handler to attempt PCP and SOS report collection and error logging
    # - Preserve the original exit code
    # - Log junit message on failure
    # - Override the exit code if sos report collection fails
    # shellcheck disable=SC2154
    trap 'rc=$? ; \
        [ "${rc}" -ne 0 ] && record_junit "run" "scenario_run_tests" "FAILED" ; \
        collect_pcp_reports || true ; \
        sos_report true || rc=1 ; \
        close_junit ; exit "${rc}"' EXIT

    if [ $# -eq 0 ]; then
        RUN_HOST_OVERRIDE=""
        check_dependencies
    else
        RUN_HOST_OVERRIDE="$1"
    fi
    scenario_run_tests
    record_junit "run" "scenario_run_tests" "OK"
}

usage() {
    cat - <<EOF
scenario.sh (create|boot|run|cleanup|rerun|recreate|login) scenario-script [args]

  create|boot -- Set up the infrastructure for the test, such as VMs.

  run -- Run the scenario.

  rerun -- cleanup, create, run for the same scenario.

  recreate -- cleanup and create for the same scenario.

  create-and-run -- create and run for the same scenario.

  create-run-shutdown -- Like create-and-run, but power off the VMs
    when the tests pass. Failed scenarios keep their VMs running.

  cleanup -- Remove the VMs created for the scenario.

  login -- Login to a host for a scenario.

Settings

  The script looks for ${TESTDIR}/scenario_settings.sh for some global settings.

Login

  scenario.sh login <scenario-script> [<host>]
Run

  scenario.sh run <scenario-script> [<host | ip>]
EOF
}

if [ $# -lt 2 ]; then
    usage
    exit 1
fi

action="$1"
shift
SCENARIO_SCRIPT="$(realpath "$1")"
shift
SCENARIO=$(basename "${SCENARIO_SCRIPT}" .sh)
JUNIT_OUTPUT_FILE="${SCENARIO_INFO_DIR}/${SCENARIO}/phase_${action}/junit.xml"

# Change directory to the test root
cd "${SCRIPTDIR}/.."

case "${action}" in
    create|run|cleanup|login)
        "action_${action}" "$@"
        ;;
    boot)
        action_create "$@"
        ;;
    recreate)
        action_cleanup "$@"
        action_create "$@"
        ;;
    rerun)
        action_cleanup "$@"
        action_create "$@"
        action_run "$@"
        ;;
    create-and-run)
        action_create "$@"
        action_run "$@"
        ;;
    create-run-shutdown)
        action_create "$@"
        action_run "$@"
        # Tests passed. Collect the artifacts while the VMs are still
        # running - the EXIT trap set by action_run only fires at process
        # exit, when the VMs are already off - then power the VMs down to
        # return their CPU and memory to the hypervisor. Failed scenarios
        # exit through the action traps above and keep their VMs running.
        rc=0
        collect_pcp_reports || true
        sos_report true || rc=1
        trap "close_junit" EXIT
        shutdown_scenario_vms || echo "WARNING: failed to shut down the VMs for ${SCENARIO}"
        exit "${rc}"
        ;;
    *)
        error "Unknown instruction ${action}"
        usage
        exit 1
esac
