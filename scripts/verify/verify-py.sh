#!/bin/bash
set -euo pipefail

ROOTDIR=$(git rev-parse --show-toplevel)
VENV_DIR="${ROOTDIR}/_output"
VENV="${VENV_DIR}/venv"
REQ_FILE=${ROOTDIR}/scripts/requirements.txt

create_venv() {
    local vpython="${VENV}/bin/python3"

    [ -f "${REQ_FILE}" ] || { echo "${REQ_FILE} is not present"; exit 1; }
    [ -d "${VENV_DIR}" ] || mkdir -p "${VENV_DIR}"

    echo "Creating venv in '${VENV}' and installing packages..."
    python3 -m venv "${VENV}"
    ${vpython} -m pip install --upgrade pip
    ${vpython} -m pip install -r "${REQ_FILE}"
    echo "Done!"
}

run_flake8() {
    local flake8="${VENV}/bin/flake8"

    # A venv created before unit test discovery may only have the lint dependencies.
    if ! command -v "${flake8}" &>/dev/null || ! "${VENV}/bin/python3" -c 'import psutil' &>/dev/null; then
        echo "Installing tools..."
        create_venv
    fi

    local pyfiles
    pyfiles=$(find . -type d \( -path ./_output -o -path ./vendor -o -path ./assets -o -path ./etcd/vendor -o -path ./origin -o -path ./deps -o -path ./scripts/zstd \) -prune -o -name '*.py' -print)
    echo "Checking: ${pyfiles}"

    # shellcheck disable=SC2086
    ${flake8} ${pyfiles}

}

run_flake8
"${VENV}/bin/python3" -m unittest discover -s test/bin/pyutils -v
