#!/bin/bash
#
# This script runs on the build host to create all test artifacts.

set -xeuo pipefail
export PS4='+ $(date "+%T.%N") ${BASH_SOURCE#$HOME/}:$LINENO \011'
build_start="${SECONDS}"

# Cannot use common.sh yet because some dependencies may be missing,
# but we only need ROOTDIR at this time.
SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
ROOTDIR="$(cd "${SCRIPTDIR}/../.." && pwd)"

# Log output automatically
LOGDIR="${ROOTDIR}/_output/ci-logs"
LOGFILE="${LOGDIR}/$(basename "$0" .sh).log"
if [ ! -d "${LOGDIR}" ]; then
    mkdir -p "${LOGDIR}"
fi
echo "Logging to ${LOGFILE}"
# Set fd 1 and 2 to write to the log file
exec &> >(tee >(awk '{ print strftime("%Y-%m-%d %H:%M:%S"), $0; fflush() }' >"${LOGFILE}"))

PULL_SECRET=${PULL_SECRET:-${HOME}/.pull-secret.json}

# Detect a bootc build mode based on the job name
COMPOSER_CLI_BUILDS=true
if [ -v CI_JOB_NAME ] && [[ "${CI_JOB_NAME}" =~ .*bootc.* ]]; then
    COMPOSER_CLI_BUILDS=false
fi

# Cache updates still build both ostree and bootc artifacts.
UPDATE_CACHE=false
if [[ "${1:-}" == "-update_cache" ]]; then
    UPDATE_CACHE=true
fi

# Allow for a dry-run option to save on testing time
BUILD_DRY_RUN=${BUILD_DRY_RUN:-false}
dry_run() {
    ${BUILD_DRY_RUN} && echo "echo"
}

configure_bootc_host() {
    local rhel_major
    rhel_major=$(source /etc/os-release; echo "${VERSION_ID%%.*}")
    local -r dnf_retry="${ROOTDIR}/scripts/dnf_retry.sh"

    # GNU Parallel is provided by EPEL. The rest are used by the build
    # and test phases without needing osbuild-composer.
    if ! rpm -q epel-release &>/dev/null; then
        $(dry_run) "${dnf_retry}" install "https://dl.fedoraproject.org/pub/epel/epel-release-latest-${rhel_major}.noarch.rpm"
    fi
    $(dry_run) "${dnf_retry}" install \
        "avahi-tools cpio createrepo expect file gettext git jq nginx parallel podman python3-psutil skopeo unzip wget"
    $(dry_run) "${dnf_retry}" upgrade "container-selinux"
    $(dry_run) bash -x ./test/bin/manage_webserver.sh start
}

# Try downloading the 'last' build cache.
# Return 0 on success or 1 otherwise.
download_build_cache() {
    local -r cache_last="$(\
        ./bin/manage_build_cache.sh getlast \
            -b "${SCENARIO_BUILD_BRANCH}" -t "${SCENARIO_BUILD_TAG}" | \
            awk '/LAST:/ {print $NF}' \
        )"

    if ./bin/manage_build_cache.sh verify -b "${SCENARIO_BUILD_BRANCH}" -t "${cache_last}" ; then
        # Download the cached images
        ./bin/manage_build_cache.sh download -b "${SCENARIO_BUILD_BRANCH}" -t "${cache_last}"
        return $?
    fi
    return 1
}

# Run image build for the 'base' and 'release' layers and update the cache:
# - Upload build artifacts
# - Update 'last' to point to the current build tag
# - Clean up older images, preserving the 'last' and the previous build tag
# Note that the build and upload are skipped if valid cached data already exists.
update_build_cache() {
    local pid_ostree pid_bootc9 pid_bootc10
    local failed=false

    if ./bin/manage_build_cache.sh verify -b "${SCENARIO_BUILD_BRANCH}" -t "${SCENARIO_BUILD_TAG}" ; then
        echo "Valid build cache already exists for the '${SCENARIO_BUILD_BRANCH}' branch and '${SCENARIO_BUILD_TAG}' tag"
        echo "WARNING: Skipping cache build, update and cleanup procedures"
        return
    fi

    # Re-build from source before updating the cache because some of the
    # build artifacts may be cached
    $(dry_run) bash -x ./bin/build_rpms.sh

    # Build templates and run registry mirroring to be used by bootc image builds
    $(dry_run) bash -x ./bin/build_bootc_images.sh -g ./image-blueprints-bootc/templates

    # Build the ostree layers in parallel
    $(dry_run) bash -xc './bin/build_images.sh -l ./image-blueprints/layer1-base && ./bin/build_images.sh -l ./image-blueprints/layer4-release' &
    pid_ostree=$!

    # Build the bootc layers in parallel, skipping extraction and mirroring (-E)
    # as they were already done by the templates build above
    $(dry_run) bash -xc './bin/build_bootc_images.sh -E -l ./image-blueprints-bootc/el9/layer1-base  -l ./image-blueprints-bootc/el9/layer4-release' &
    pid_bootc9=$!
    $(dry_run) bash -xc './bin/build_bootc_images.sh -E -l ./image-blueprints-bootc/el10/layer1-base -l ./image-blueprints-bootc/el10/layer4-release' &
    pid_bootc10=$!

    # Wait for all the build processes to complete, exit early and clean up if any command fails
    for pid in "${pid_ostree}" "${pid_bootc9}" "${pid_bootc10}"; do
        if ! wait "${pid}"; then
            failed=true
            break
        fi
    done

    if ${failed}; then
        echo "ERROR: One of the image build commands failed"
        kill "${pid_ostree}" "${pid_bootc9}" "${pid_bootc10}" 2>/dev/null || true
        exit 1
    fi

    # Prepare for the cache upload by stopping composer services and cleaning
    # temporary artifacts
    ./bin/manage_composer_config.sh cleanup

    # Upload the images and update the 'last' setting
    ./bin/manage_build_cache.sh upload  -b "${SCENARIO_BUILD_BRANCH}" -t "${SCENARIO_BUILD_TAG}"
    ./bin/manage_build_cache.sh setlast -b "${SCENARIO_BUILD_BRANCH}" -t "${SCENARIO_BUILD_TAG}"

    # Cleanup older images in the cache, preserving the previous cache if any
    # The 'last' cache is preserved by default
    ./bin/manage_build_cache.sh keep -b "${SCENARIO_BUILD_BRANCH}" -t "${SCENARIO_BUILD_TAG_PREV}"
}

# Run image build, potentially skipping the 'periodic' layer in CI builds.
# Full builds are run if the 'CI_JOB_NAME' environment variable is not set.
#
# When the 'CI_JOB_NAME' environment variable is set:
# - Always build the 'base' and 'presubmit' layers.
# - Only build the 'periodic' layer when 'CI_JOB_NAME' contains 'periodic' token.
run_image_build() {
    if [ -v CI_JOB_NAME ] ; then
        # Skip all image builds for release testing CI jobs because all the images are fetched from the cache.
        if [[ "${CI_JOB_NAME}" =~ .*release(-arm)?$ ]]; then
            $(dry_run) bash -x ./bin/build_images.sh -X
            return
        fi

        # Conditional per-layer builds when running in CI.
        # The build_images.sh script skips any images that have been downloaded from the cache.
        $(dry_run) bash -x ./bin/build_images.sh -l ./image-blueprints/layer1-base
        $(dry_run) bash -x ./bin/build_images.sh -l ./image-blueprints/layer2-presubmit

        if [[ "${CI_JOB_NAME}" =~ .*periodic.* ]]; then
            $(dry_run) bash -x ./bin/build_images.sh -l ./image-blueprints/layer3-periodic
        fi
    else
        # Fall back to full build when not running in CI
        $(dry_run) bash -x ./bin/build_images.sh
    fi
}

# Run container file verification and bootc image build
run_bootc_image_build() {
    # The Makefile checks for Go even when running this shell-only verifier.
    (cd "${ROOTDIR}" && ./scripts/verify/verify-containers.sh)

    # Build templates first
    $(dry_run) bash -x ./bin/build_bootc_images.sh -g ./image-blueprints-bootc/templates

    if [ -v CI_JOB_NAME ] ; then
        # Skip all image builds for release testing CI jobs because all the images are fetched from the cache.
        if [[ "${CI_JOB_NAME}" =~ .*release(-arm)?(-el(9|10))?$ ]]; then
            $(dry_run) bash -x ./bin/build_bootc_images.sh -X
            return
        fi

        # C2CC scenarios require both el9 and el10 presubmit images
        if [[ "${CI_JOB_NAME}" =~ .*c2cc.* ]]; then
            $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/el9/layer1-base -l ./image-blueprints-bootc/el10/layer1-base
            $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/el9/layer2-presubmit -l ./image-blueprints-bootc/el10/layer2-presubmit
            return
        fi

        local -r os="${CI_JOB_NAME##*-}"

        if [[ "${os}" == "el9" || "${os}" == "el10" ]]; then

            $(dry_run) bash -x ./bin/build_bootc_images.sh -l "./image-blueprints-bootc/${os}/layer1-base"
            $(dry_run) bash -x ./bin/build_bootc_images.sh -l "./image-blueprints-bootc/${os}/layer2-presubmit"

            if [[ "${os}" == "el10" ]]; then
                # Build el9 images for upgrade tests
                $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/el10/layer5-upgrade
            fi

            if [[ "${CI_JOB_NAME}" =~ .*periodic.* ]]; then
                $(dry_run) bash -x ./bin/build_bootc_images.sh -l "./image-blueprints-bootc/${os}/layer3-periodic"
            fi
            if [[ "${CI_JOB_NAME}" =~ .*release.* ]]; then
                $(dry_run) bash -x ./bin/build_bootc_images.sh -l "./image-blueprints-bootc/${os}/layer4-release"
            fi
        fi

        # Build upstream images
        if [[ "${CI_JOB_NAME}" =~ .*upstream.* ]]; then
            $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/upstream
        fi
    else
        # Full build for all OS versions
        $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/el9/layer1-base -l ./image-blueprints-bootc/el10/layer1-base
        $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/el9/layer2-presubmit -l ./image-blueprints-bootc/el10/layer2-presubmit
        $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/el9/layer3-periodic -l ./image-blueprints-bootc/el10/layer3-periodic
        $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/el9/layer4-release -l ./image-blueprints-bootc/el10/layer4-release
        $(dry_run) bash -x ./bin/build_bootc_images.sh -l ./image-blueprints-bootc/upstream
    fi
}

cat /etc/os-release

# Show what other dnf commands have been run to try to debug why we
# sometimes see cache collisons.
$(dry_run) sudo dnf history --reverse

cd "${ROOTDIR}"

# Set up branch-specific repos and firewalld on both build paths.
build_deps_flag=--no-build
if ! ${COMPOSER_CLI_BUILDS} && ! ${UPDATE_CACHE}; then
    # Prow presubmits skip conformance even when using the periodic test set.
    # Other periodic jobs can still need host Go to build Sonobuoy.
    if [[ "${CI_JOB_NAME}" != *conformance* ]] &&
       [[ "${CI_JOB_NAME}" == pull-ci-* || "${CI_JOB_NAME}" != *periodic* ]]; then
        build_deps_flag=--no-build-deps
    fi
fi
$(dry_run) bash -x ./scripts/devenv-builder/configure-vm.sh --skip-dnf-update "${build_deps_flag}" --force-firewall "${PULL_SECRET}"
if ${COMPOSER_CLI_BUILDS} || ${UPDATE_CACHE}; then
    $(dry_run) bash -x ./test/bin/manage_composer_config.sh create
else
    configure_bootc_host
fi

cd "${ROOTDIR}/test/"

# Source common.sh only after all dependencies are installed.
# shellcheck source=test/bin/common.sh
source "${SCRIPTDIR}/common.sh"

# shellcheck source=test/bin/manage_common_versions.sh
$(dry_run) bash -x "${SCRIPTDIR}/manage_common_versions.sh" verify

if ${COMPOSER_CLI_BUILDS} ; then
    # Determine and create the ideal number of workers
    $(dry_run) bash -x ./bin/manage_composer_config.sh create-workers
fi

# Check if cache can be used for builds
# This may fail when AWS S3 connection is not configured, or there is no cache bucket
HAS_CACHE_ACCESS=false
if ./bin/manage_build_cache.sh getlast -b "${SCENARIO_BUILD_BRANCH}" -t "${SCENARIO_BUILD_TAG}" ; then
    HAS_CACHE_ACCESS=true
fi

# Check the build mode: "try using cache" (default) or "update cache"
if ${UPDATE_CACHE} ; then
    if ${HAS_CACHE_ACCESS} ; then
        update_build_cache
    else
        echo "ERROR: Access to the build cache is not available"
        exit 1
    fi
else
    GOT_CACHED_DATA=false
    if ${HAS_CACHE_ACCESS} ; then
        if download_build_cache ; then
            GOT_CACHED_DATA=true
        fi
    fi
    if ! ${GOT_CACHED_DATA} ; then
        echo "WARNING: Build cache is not available, rebuilding all the artifacts"
    fi

    # Re-build from source after downloading the cache because
    # the build may depend on some cached artifacts
    if ${COMPOSER_CLI_BUILDS}; then
        $(dry_run) bash -x ./bin/build_rpms.sh
    else
        PULL_SECRET="${PULL_SECRET}" $(dry_run) bash -x ./bin/build_rpms.sh --container
    fi

    # Optionally run bootc image builds
    if ${COMPOSER_CLI_BUILDS} ; then
        run_image_build
    else
        run_bootc_image_build
    fi
fi

echo "Build phase complete in $((SECONDS - build_start))s"
exit 0
