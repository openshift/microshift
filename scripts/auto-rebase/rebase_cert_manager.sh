#!/usr/bin/env bash
# shellcheck disable=all
#   Copyright 2022 The MicroShift authors
#
#   Licensed under the Apache License, Version 2.0 (the "License");
#   you may not use this file except in compliance with the License.
#   You may obtain a copy of the License at
#
#       http://www.apache.org/licenses/LICENSE-2.0
#
#   Unless required by applicable law or agreed to in writing, software
#   distributed under the License is distributed on an "AS IS" BASIS,
#   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#   See the License for the specific language governing permissions and
#   limitations under the License.
#

set -o errexit
set -o errtrace
set -o nounset
set -o pipefail

shopt -s expand_aliases
shopt -s extglob

#debugging options
#trap 'echo "#L$LINENO: $BASH_COMMAND" >&2' DEBUG
#set -xo functrace
#PS4='+ $LINENO  '
REPOROOT="$(readlink -f "$(dirname "${BASH_SOURCE[0]}")/../..")"
STAGING_DIR="$REPOROOT/_output/staging"
BIN_DIR="$REPOROOT/_output/bin"
export REGISTRY_AUTH_FILE="${HOME}/.pull-secret.json"
OPERATOR_INDEX="${STAGING_DIR}/redhat-operator-index.yaml"
OPERATOR_CERT_MANAGER_INDEX="${STAGING_DIR}/redhat-operator-cert-manager-index.yaml"
GO_MOD_DIRS=("$REPOROOT/" "$REPOROOT/etcd")

PULL_SECRET_FILE="${HOME}/.pull-secret.json"

OPERATOR_COMPONENTS="cert-manager-controller cert-manager-ca-injector cert-manager-webhook cert-manager-acmesolver cert-manager-istiocsr cert-manager-trust-manager"

declare -a ARCHS=("amd64" "arm64")
declare -A GOARCH_TO_UNAME_MAP=( ["amd64"]="x86_64" ["arm64"]="aarch64" )

title() {
    echo -e "\E[34m$1\E[00m";
}

check_preconditions() {
    if ! hash yq; then
        title "Installing yq"
        sudo DEST_DIR=/usr/bin/ "${REPOROOT}/scripts/fetch_tools.sh" yq
    fi

    if ! hash opm; then
        title "Installing opm"
        DEST_DIR="${BIN_DIR}" "${REPOROOT}/scripts/fetch_tools.sh" opm
    fi

    if [[ ! -f "${HOME}/.config/containers/policy.json" && ! -f /etc/containers/policy.json ]]; then
        echo "Could not find ${HOME}/.config/containers/policy.json or /etc/containers/policy.json - creating"
        # If these two files do not exist, we assume the script is running within the CI container.
        # These are required for the `opm` command to work correctly.
        #
        mkdir -p "${HOME}/.config/containers/"
        cat << EOF > "${HOME}/.config/containers/policy.json"
{
    "default": [
        {
            "type": "insecureAcceptAnything"
        }
    ],
    "transports":
        {
            "docker-daemon":
                {
                    "": [{"type":"insecureAcceptAnything"}]
                }
        }
}
EOF
    fi

    if ! hash python3; then
        echo "ERROR: python3 is not present on the system - please install"
        exit 1
    fi

    if ! python3 -c "import yaml"; then
        echo "ERROR: missing python's yaml library - please install"
        exit 1
    fi
}

# Return the head of the cert-manager stable-v1 channel from a rendered OPM
# index. Entry order carries no meaning, so follow the Operator Registry rule:
# the head is the entry that no other channel entry replaces or skips.
get_latest_bundle() {
    local operator_index="$1"
    local heads

    heads=$(yq -r 'select(.schema == "olm.channel" and .package == "openshift-cert-manager-operator" and .name == "stable-v1")
        | [.entries[] | .replaces, (.skips // [])[]] as $replaced
        | .entries[] | select(.name as $n | $replaced | any_c(. == $n) | not) | .name' "${operator_index}")
    if [[ -z "${heads}" || $(wc -l <<< "${heads}") -ne 1 ]]; then
        echo "ERROR: expected one stable-v1 channel head, found: ${heads//$'\n'/ }" >&2
        return 1
    fi
    echo "${heads}"
}

# Return the version of the newest cert-manager bundle in a rendered OPM index.
get_latest_version() {
    local operator_index="$1"
    local operator_bundle

    operator_bundle=$(get_latest_bundle "${operator_index}")
    if [[ -z "${operator_bundle}" || "${operator_bundle}" == "null" ]]; then
        echo "ERROR: no stable-v1 cert-manager operator bundle found in ${operator_index}" >&2
        return 1
    fi

    yq -r "select(.name == \"${operator_bundle}\") | .properties[] | select(.type == \"olm.package\") | .value.version" "${operator_index}"
}

# Read the version currently recorded in the checked-in release metadata.
get_current_version() {
    local release_file="$1"
    jq -er '.release.base | select(type == "string" and length > 0)' "${release_file}"
}

# Render an OPM index, temporarily exposing the pull secret in Docker's config
# location when opm requires it. The caller owns the output file.
render_operator_index() {
    local operator_manifest="$1"
    local output_file="$2"
    local docker_config="${HOME}/.docker/config.json"
    local clear_docker_config=false
    local opm="${BIN_DIR}/opm"

    if [[ ! -x "${opm}" ]]; then
        opm="$(command -v opm)"
    fi

    if [[ -f "${PULL_SECRET_FILE}" && ! -f "${docker_config}" ]]; then
        # Bail out without cleanup if the link cannot be created (e.g. a
        # dangling symlink already exists), so we never remove a file we
        # did not create. errexit does not apply when called under `if !`.
        if ! mkdir -p "${HOME}/.docker/" || ! ln -s "${PULL_SECRET_FILE}" "${docker_config}"; then
            echo "ERROR: failed to link ${PULL_SECRET_FILE} to ${docker_config}" >&2
            return 1
        fi
        clear_docker_config=true
    fi

    if ! "${opm}" render "${operator_manifest}" -o yaml > "${output_file}"; then
        if "${clear_docker_config}"; then
            rm "${docker_config}"
        fi
        return 1
    fi

    if "${clear_docker_config}"; then
        rm "${docker_config}"
    fi
}

# Detect current/latest version drift without changing the checkout.
detect_cert_manager_version() {
    local operator_manifest="$1"
    local release_file="${REPOROOT}/assets/optional/cert-manager/release-cert-manager-x86_64.json"
    local temporary_dir operator_index current_version latest_version

    temporary_dir=$(mktemp -d)
    operator_index="${temporary_dir}/operator-index.yaml"
    if ! render_operator_index "${operator_manifest}" "${operator_index}"; then
        rm -rf "${temporary_dir}"
        return 1
    fi

    if ! current_version=$(get_current_version "${release_file}") || \
        ! latest_version=$(get_latest_version "${operator_index}") || \
        [[ -z "${current_version}" || -z "${latest_version}" || "${latest_version}" == "null" ]]; then
        echo "ERROR: failed to determine current and latest cert-manager versions" >&2
        rm -rf "${temporary_dir}"
        return 1
    fi
    rm -rf "${temporary_dir}"

    echo "current: ${current_version}"
    echo "latest:  ${latest_version}"
    if [[ "${current_version}" == "${latest_version}" ]]; then
        echo "action:  none"
    else
        echo "action:  rebase"
    fi
}

# Clone a repo at a commit
clone_repo() {
    local repo="$1"
    local commit="$2"
    local destdir="$3"

    local repodir="${destdir}/${repo##*/}"

    if [[ -d "${repodir}" ]]
    then
        return
    fi

    git init "${repodir}"
    pushd "${repodir}" >/dev/null
    git remote add origin "${repo}"
    git fetch origin --quiet  --filter=tree:0 --tags "${commit}"
    git checkout "${commit}"
    popd >/dev/null
}

download_cert_manager(){
    rm -rf "${STAGING_DIR}"
    mkdir -p "${STAGING_DIR}"
    pushd "${STAGING_DIR}" >/dev/null

    operator_manifest="$1"

    # get the whole operator yaml
    render_operator_index "${operator_manifest}" "${OPERATOR_INDEX}" || return 1

    # find the latest published cert-manager-operator ie: cert-manager-operator.v1.16.0
    operator="$(get_latest_bundle "${OPERATOR_INDEX}")"
    export operator
    yq 'select (.name==env(operator))' ${OPERATOR_INDEX} >"${OPERATOR_CERT_MANAGER_INDEX}"

    echo  "found operator version ${operator}"

    # convert from cert-manager-operator.v1.16.0 to cert-manager-x.y
    branch_name=$(echo ${operator} | awk -F'[^0-9]*' '{print "cert-manager-"$2"."$3}')
    clone_repo "https://github.com/openshift/cert-manager-operator" "$branch_name" "."
    popd

}

# helper to update ConfigMap with image references in images.yaml
update_configmap_image() {
    local component_name="$1"
    local full_image_ref="$2"
    local configmap_file="$3"
    yq -i ".data.\"${component_name}\" = \"${full_image_ref}\"" "${configmap_file}"
}

# Print an image reference pinned to a digest. Any digest and tag in the
# reference are dropped first. A colon separates a tag only in the last path
# component, so a registry port is kept.
pin_image_digest() {
    local image_ref="$1"
    local digest="$2"
    local name="${image_ref%%@*}"

    if [[ "${name##*/}" == *:* ]]; then
        name="${name%:*}"
    fi
    echo "${name}@${digest}"
}

write_cert_manager_images_for_arch() {
    local arch="$1"
    local arch_digest

    title "Updating images for ${arch}"
    local cert_manager_release_json="${REPOROOT}/assets/optional/cert-manager/release-cert-manager-${GOARCH_TO_UNAME_MAP[${arch}]}.json"
    local cert_manager_images_yaml="${REPOROOT}/assets/optional/cert-manager/manager/images-${GOARCH_TO_UNAME_MAP[${arch}]}.yaml"

    local operatorVersion
    operatorVersion=$(get_latest_version "${OPERATOR_INDEX}")

    jq -n "{\"release\": {\"base\": \"${operatorVersion}\"}, \"images\": {}}" > "${cert_manager_release_json}"

    # controllerImage
    local operatorImageFull
    operatorImageFull=$(yq '.properties[] | select(.type == "olm.csv.metadata").value.annotations.containerImage' "${OPERATOR_CERT_MANAGER_INDEX}")
    arch_digest=$(oc -a "${PULL_SECRET_FILE}" image info -o json --filter-by-os "linux/${arch}" "${operatorImageFull}" | jq -r '.digest')
    operatorImageFull=$(pin_image_digest "${operatorImageFull}" "${arch_digest}")

    yq -i -o json ".images += {\"cert-manager-operator\": \"${operatorImageFull}\"}" "${cert_manager_release_json}"

    # update controller image in ConfigMap
    update_configmap_image "controller" "${operatorImageFull}" "${cert_manager_images_yaml}"

    # relatedImages
    for index in $(yq '.relatedImages.[] | path | .[-1] ' "${OPERATOR_CERT_MANAGER_INDEX}"); do
        local image
        image=$(yq ".relatedImages.${index}.image" "${OPERATOR_CERT_MANAGER_INDEX}" )
        arch_digest=$(oc -a "${PULL_SECRET_FILE}" image info -o json --filter-by-os "linux/${arch}" "${image}" | jq -r '.digest')
        image=$(pin_image_digest "${image}" "${arch_digest}")

        local component
        component=$(yq ".relatedImages.${index}.name" "${OPERATOR_CERT_MANAGER_INDEX}")
        if [[  -n "${component}" && "${OPERATOR_COMPONENTS}" == *"${component}"* ]]; then
            yq -i -o json ".images += {\"${component}\": \"${image}\"}" "${cert_manager_release_json}"

            # update component image in images.yaml
            update_configmap_image "${component}" "${image}" "${cert_manager_images_yaml}"
        fi
    done
}

update_cert_manager_images() {
    title "Updating cert_manager images"
    local workdir="${STAGING_DIR}/cert-manager-operator"
    [ -d "${workdir}" ] || {
        >&2 echo 'cert_manager staging dir not found, aborting image update'
        return 1
    }
    for arch in "${ARCHS[@]}"; do
        write_cert_manager_images_for_arch "${arch}"
    done
}

copy_manifests() {
    title "Copying manifests"
    "$REPOROOT/scripts/auto-rebase/handle_assets.py" "./scripts/auto-rebase/assets_cert_manager.yaml"
}

update_last_cert_manager_rebase() {
    local cert_manager_operator_bundle="$1"

    title "## Updating last_rebase_cert_manager.sh"

    local last_rebase_script="${REPOROOT}/scripts/auto-rebase/last_rebase_cert_manager.sh"

    rm -f "${last_rebase_script}"
    cat - >"${last_rebase_script}" <<EOF
#!/bin/bash -x
./scripts/auto-rebase/rebase_cert_manager.sh to "${cert_manager_operator_bundle}"
EOF
    chmod +x "${last_rebase_script}"

    (cd "${REPOROOT}" && \
         if test -n "$(git status -s scripts/auto-rebase/last_rebase_cert_manager.sh)"; then \
             title "## Committing changes to last_rebase_cert_manager.sh" && \
             git add scripts/auto-rebase/last_rebase_cert_manager.sh && \
             git commit -m "update last_rebase_cert_manager.sh"; \
         fi)
}

commit_cert_manager_changes() {
    if [[ -n "$(git status -s assets/optional/cert-manager)" ]]; then
        title "## Committing changes to cert-manager"
        git add assets/optional/cert-manager
        git commit -m "Update cert-manager assets"
    else
        echo "No changes to cert-manager assets."
    fi
}

rebase_cert_manager_to(){
    local -r operator_bundle="${1}"
    download_cert_manager "${operator_bundle}"
    copy_manifests
    update_cert_manager_images
    commit_cert_manager_changes
    update_last_cert_manager_rebase "${operator_bundle}"
}

usage() {
    echo "Usage:"
    echo "$(basename "$0") to OPM_RELEASE_IMAGE                             Performs all the steps to rebase to a release image."
    echo "$(basename "$0") detect OPM_RELEASE_IMAGE                        Prints current and latest cert-manager versions."
    echo "$(basename "$0") download OPM_RELEASE_IMAGE                       Downloads the content of a release image to disk in preparation for rebasing."
    echo "$(basename "$0") images                                           Rebases the component images to the downloaded release"
    echo "$(basename "$0") manifests                                        Rebases the component manifests to the downloaded release"
    exit 1
}

command=${1:-help}
# detect is read-only: it must not install tools or write a container policy.
if [[ "${command}" != "detect" ]]; then
    check_preconditions
fi

case "$command" in
    to)
        [[ $# -lt 2 ]] && usage
        rebase_cert_manager_to "$2"
        ;;
    detect)
        [[ $# -lt 2 ]] && usage
        detect_cert_manager_version "$2"
        ;;
    download)
        #[[ $# -lt 3 ]] && usage
        # download_release "$2" "$3"
        download_cert_manager "$2"
        ;;
    images)
        update_cert_manager_images
        ;;

    manifests)
        copy_manifests
        ;;
    *) usage;;
esac
