#!/usr/bin/env python
"""
The generate_common_versions.py generates all variables for the common_versions.sh script and prints them to stdout.
"""

import requests
import subprocess
import os
import sys
import argparse
import logging
import pathlib
import time

sys.path.append(str(pathlib.Path(__file__).resolve().parent / '../../../scripts/pyutils'))
import gitutils  # noqa: E402
import ghutils   # noqa: E402

ARCH = os.uname().machine

# Version map defining the last minor version for each major version.
# Used for cross-major Y-1/Y-2 calculations (e.g., 5.0's Y-1 is 4.22).
# Authoritative source: lastMinorForMajor in pkg/admin/prerun/version.go
VERSION_MAP = {
    4: {'last_minor': 22}
}

# The version of Sonobuoy package used in CNCF tests.
# See https://github.com/vmware-tanzu/sonobuoy/releases.
CNCF_SONOBUOY_VERSION = "v0.57.5"

# The version of systemd-logs image included in the sonobuoy release.
CNCF_SYSTEMD_LOGS_VERSION = "v0.4"


logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s %(levelname)-8s [%(filename)s:%(lineno)d] %(message)s',
    stream=sys.stderr
)


def get_previous_version(major, minor):
    """
    Calculate the previous version (Y-1) handling cross-major boundaries.

    When minor > 0, the previous version is simply (major, minor-1).
    When minor == 0, the previous version crosses to the prior major,
    using VERSION_MAP to determine the last minor of that major.

    Args:
        major (int): The major version number.
        minor (int): The minor version number.

    Returns:
        tuple: (previous_major, previous_minor) version numbers.

    Raises:
        KeyError: If the previous major version is not defined in VERSION_MAP.
    """
    if minor > 0:
        return (major, minor - 1)
    prev_major = major - 1
    if prev_major not in VERSION_MAP:
        raise KeyError(f"Major version {prev_major} not found in VERSION_MAP. "
                       f"Please add it with the last minor version.")
    return (prev_major, VERSION_MAP[prev_major]['last_minor'])


def get_candidate_repo_url(major, minor, dev_preview=False):
    """
    Get the URL of the engineering or release candidate repository.

    Args:
        major (int): The major version, e.g., 4 or 5.
        minor (int): The minor version, e.g., 19 for version 4.19.
        dev_preview (bool): If True, return the engineering candidate repo URL;
            otherwise, return the release candidate repo URL.

    Returns:
        str: The URL of the candidate repository.
    """
    return f"https://mirror.openshift.com/pub/openshift-v{major}/{ARCH}/microshift/ocp{'-dev-preview' if dev_preview else ''}/latest-{major}.{minor}/el9/os"


def get_dependencies_repo_url(major, minor, steps_back=0):
    """
    Get the URL of the beta repository for the specified version.

    This function constructs and checks the beta repository URL for the given
    version (e.g., 4.19 or 5.0). If the repository does not exist or does not
    provide the required packages, it searches previous minor versions—up to
    `steps_back` times—until a valid repository is found. When crossing major
    version boundaries (e.g., from 5.0 to 4.18), it uses VERSION_MAP.

    Args:
        major (int): The major version, e.g., 4 or 5.
        minor (int): The minor version, e.g., 19 for version 4.19.
        steps_back (int, optional): How many previous versions to try
            if the current version is unavailable. Defaults to 0.

    Returns:
        str or None: The URL of a valid beta repository, or None if none are found.
    """
    logging.info(f"Getting beta dependencies repository for {major}.{minor}, max. {steps_back} previous versions")

    current_major, current_minor = major, minor
    for _ in range(steps_back + 1):
        url = f"https://mirror.openshift.com/pub/openshift-v{current_major}/{ARCH}/dependencies/rpms/{current_major}.{current_minor}-el9-beta"
        if mirror_exists(url) and repo_provides_pkg(url, "cri-o"):
            logging.info(f"Beta dependencies repository found for {current_major}.{current_minor}")
            return url
        logging.info(f"Beta dependencies repository for {current_major}.{current_minor} not found, trying older version")
        try:
            current_major, current_minor = get_previous_version(current_major, current_minor)
        except KeyError:
            break
    return None


def repo_provides_pkg(repo, pkg):
    """
    Check if the repository provides the specified package.

    Args:
        repo (str): The repository URL or name to check.
        pkg (str): The name of the package to look for.

    Returns:
        bool: True if the package is available in the repository, False otherwise.
    """
    args = ['dnf', 'repoquery', pkg, '--queryformat', '%{version}-%{release}']

    if repo.startswith("https"):
        args += ['--disablerepo', '*', '--repofrompath', f"this,{repo}"]
    else:
        args += ['--repo', repo]

    try:
        logging.info(f"Running command: {' '.join(args)}")
        result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=True)
        output = result.stdout.strip()
        logging.info(f"Command's output:\n{output}")
        if "Usable URL not found" in output:
            return False
        return True
    except subprocess.CalledProcessError:
        return False


def mirror_exists(repo_url):
    """
    Check if a URL points to a valid repository.

    Args:
        repo_url (str): The URL of the repository to check.

    Returns:
        bool: True if the repository exists and is accessible, False otherwise.
    """
    url = repo_url + "/repodata/repomd.xml"
    r = requests.get(url)
    if r.status_code == 404:
        return False
    else:
        return True


def get_subscription_repo_name_if_exists(major, minor):
    """
    Get the name of the subscription repository for the specified version.

    If the repository provides the microshift package, return the repository name;
    otherwise, return None.

    Args:
        major (int): The major version, e.g., 4 or 5.
        minor (int): The minor version, e.g., 19 for 4.19.

    Returns:
        str or None: The name of the subscription repository, or None if not available.
    """
    repo = f"rhocp-{major}.{minor}-for-rhel-9-{ARCH}-rpms"

    if repo_provides_pkg(repo, "microshift"):
        return repo
    else:
        return None


def get_microshift_repo(major, minor):
    """
    Get the repository for the specified version.

    This function searches for a repository that provides the microshift package
    for the given version. It checks the 'rhocp' stream, then release
    candidate (RC), and finally engineering candidate (EC) repositories—in that
    order. If none are available, it returns empty string.

    Args:
        major (int): The major version, e.g., 4 or 5.
        minor (int): The minor version, e.g., 19 for 4.19.

    Returns:
        str: The repository name or URL if found, otherwise None.
    """
    repo = get_subscription_repo_name_if_exists(major, minor)
    if repo is not None:
        logging.info(f"Found subscription repository for {major}.{minor}")
        return repo

    rc = get_candidate_repo_url(major, minor, dev_preview=False)
    if mirror_exists(rc) and repo_provides_pkg(rc, "microshift"):
        logging.info(f"Found release candidate for {major}.{minor}")
        return rc

    ec = get_candidate_repo_url(major, minor, dev_preview=True)
    if mirror_exists(ec) and repo_provides_pkg(ec, "microshift"):
        logging.info(f"Found engineering candidate for {major}.{minor}")
        return ec

    logging.info(f"No repository found for {major}.{minor}")
    return ""


def get_release_version_string(repo, var_name):
    """
    Get a Bash string calling the appropriate `get_vrel_from_*` function.

    This function returns a string suitable for use as a Bash variable assignment,
    calling either `get_vrel_from_rhsm` or `get_vrel_from_beta` depending on whether
    the `repo` parameter is a repository name or a URL. If `repo` is empty,
    it returns an empty string.

    Args:
        repo (str): The name or URL of the repository.
        var_name (str): The name of the Bash variable to use in the command.

    Returns:
        str: A Bash command string using the appropriate `get_vrel_from_*` function,
        or an empty string if the input is invalid.
    """
    if repo.startswith("rhocp"):
        return f'$(get_vrel_from_rhsm "${{{var_name}}}")'
    elif repo.startswith("https"):
        return f'$(get_vrel_from_beta "${{{var_name}}}")'
    elif repo == "":
        return ""
    else:
        logging.warning(f"Received unexpected {repo=}")
        return None


def get_gitops_version(major_version, minor_version):
    """
    Get the version of the microshift-gitops package.
    Versions compatible with MicroShift: https://access.redhat.com/product-life-cycles?product=Red%20Hat%20OpenShift%20GitOps
    """
    url = "https://access.redhat.com/product-life-cycles/api/v1/products"
    params = {"name": "Red Hat OpenShift GitOps"}
    for attempt in range(1, 4):
        try:
            resp = requests.get(url, params=params, timeout=10)
            resp.raise_for_status()
            data = resp.json()
            product_entries = data.get("data") or []
            if not product_entries:
                raise ValueError("Missing GitOps lifecycle data")
            break
        except (requests.RequestException, ValueError, AttributeError) as e:
            if attempt == 3:
                logging.error(f"Failed to fetch GitOps lifecycle data from {url} after 3 attempts: {e}")
                return None
            logging.warning(f"Attempt {attempt} failed with error: {e}. Retrying...")
            time.sleep(2)
            continue

    if resp is None:
        logging.error(f"Failed to fetch data from {url} after 3 attempts")
        return ""
    data = resp.json()
    # Iterate using cross-major version logic
    current_major, current_minor = major_version, minor_version
    for _ in range(4):
        for gitops_version_from_api_docs in data.get("data", [{}])[0].get("versions", []):
            gitops_version_ocp_compatibility = gitops_version_from_api_docs.get("openshift_compatibility") or ""
            gitops_version_number = gitops_version_from_api_docs.get("name")
            if f"{current_major}.{current_minor}" in gitops_version_ocp_compatibility:
                gitops_repo = f"gitops-{gitops_version_number}-for-rhel-9-{ARCH}-rpms"
                if repo_provides_pkg(gitops_repo, "microshift-gitops"):
                    logging.info(f"Found GitOps version: {gitops_version_number} which is compatible with OCP {gitops_version_ocp_compatibility} on {gitops_repo} repository")
                    return gitops_version_number
        current_major, current_minor = get_previous_version(current_major, current_minor)
    return ""


def generate_common_versions(major_version, minor_version):
    # Calculate previous versions using cross-major version logic
    previous_major_version, previous_minor_version = get_previous_version(major_version, minor_version)
    yminus2_major_version, yminus2_minor_version = get_previous_version(previous_major_version, previous_minor_version)

    # The current release repository comes from the 'rhocp' stream for release
    # branches, or the OpenShift mirror if only a RC or EC is available. It can
    # be empty, if no candidate for the current minor has been built yet.
    logging.info("Getting CURRENT_RELEASE_REPO")
    current_release_repo = get_microshift_repo(major_version, minor_version)
    current_release_version = get_release_version_string(current_release_repo, "CURRENT_RELEASE_REPO")

    # The previous release repository value should either point to the OpenShift
    # mirror URL or the 'rhocp' repository name.
    logging.info("Getting PREVIOUS_RELEASE_REPO")
    previous_release_repo = get_microshift_repo(previous_major_version, previous_minor_version)
    previous_release_version = get_release_version_string(previous_release_repo, "PREVIOUS_RELEASE_REPO")

    # The y-2 release repository value should either point to the OpenShift
    # mirror URL or the 'rhocp' repository name. It should always come from
    # the 'rhocp' stream.
    logging.info("Getting YMINUS2_RELEASE_REPO")
    yminus2_release_repo = get_microshift_repo(yminus2_major_version, yminus2_minor_version)
    yminus2_release_version = get_release_version_string(yminus2_release_repo, "YMINUS2_RELEASE_REPO")

    # The 'rhocp_minor_y' variable should be the minor version number, if the
    # current release is available through the 'rhocp' stream, otherwise empty.
    rhocp_minor_y = minor_version if repo_provides_pkg(f"rhocp-{major_version}.{minor_version}-for-rhel-9-{ARCH}-rpms", "cri-o") else '""'
    rhocp_major_y = major_version if rhocp_minor_y != '""' else '""'

    # The beta repository, containing dependencies, should point to the
    # OpenShift mirror URL. If the mirror for current minor is not
    # available yet, it should point to an older release.
    logging.info("Getting RHOCP_MINOR_Y_BETA")
    rhocp_minor_y_beta = get_dependencies_repo_url(major_version, minor_version, 3)

    # The 'rhocp_minor_y1' variable should be the previous minor version number, if
    # the previous release is available through the 'rhocp' stream, otherwise empty.
    rhocp_minor_y1 = previous_minor_version if repo_provides_pkg(f"rhocp-{previous_major_version}.{previous_minor_version}-for-rhel-9-{ARCH}-rpms", "cri-o") else '""'
    rhocp_major_y1 = previous_major_version if rhocp_minor_y1 != '""' else '""'

    # The beta repository, containing dependencies, should point to the
    # OpenShift mirror URL. The mirror for previous release should always
    # be available.
    logging.info("Getting RHOCP_MINOR_Y1_BETA")
    rhocp_minor_y1_beta = get_dependencies_repo_url(previous_major_version, previous_minor_version)

    # The 'rhocp_minor_y2' should always be the y-2 minor version number.
    rhocp_minor_y2 = yminus2_minor_version
    rhocp_major_y2 = yminus2_major_version

    # The current version of the microshift-gitops package.
    # If the API fetch fails, preserve the existing value to avoid
    # creating PRs that clear the version due to transient failures.
    logging.info("Getting GITOPS_VERSION")
    gitops_version = get_gitops_version(major_version, minor_version)
    if not gitops_version:
        target_file = pathlib.Path(__file__).resolve().parent / '../common_versions.sh'
        args = ['grep', '-oP', '(?<=GITOPS_VERSION=).*', str(target_file)]
        gitops_version = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=True).stdout.strip()
        logging.info(f"API fetch failed, preserving existing GITOPS_VERSION={gitops_version}")

    last_minor_for_major_bash = " ".join(
        f"[{major}]={info['last_minor']}" for major, info in VERSION_MAP.items()
    )

    template_path = pathlib.Path(__file__).resolve().parent / '../../assets/common_versions.sh.template'

    with open(template_path, 'r') as f:
        template_string = f.read()

    output = template_string.format(
        major_version=major_version,
        minor_version=minor_version,
        previous_major_version=previous_major_version,
        previous_minor_version=previous_minor_version,
        yminus2_major_version=yminus2_major_version,
        yminus2_minor_version=yminus2_minor_version,
        current_release_repo=current_release_repo,
        current_release_version=current_release_version,
        previous_release_repo=previous_release_repo,
        previous_release_version=previous_release_version,
        yminus2_release_repo=yminus2_release_repo,
        yminus2_release_version=yminus2_release_version,
        rhocp_major_y=rhocp_major_y,
        rhocp_minor_y=rhocp_minor_y,
        rhocp_minor_y_beta=rhocp_minor_y_beta,
        rhocp_major_y1=rhocp_major_y1,
        rhocp_minor_y1=rhocp_minor_y1,
        rhocp_minor_y1_beta=rhocp_minor_y1_beta,
        rhocp_major_y2=rhocp_major_y2,
        rhocp_minor_y2=rhocp_minor_y2,
        CNCF_SONOBUOY_VERSION=CNCF_SONOBUOY_VERSION,
        CNCF_SYSTEMD_LOGS_VERSION=CNCF_SYSTEMD_LOGS_VERSION,
        GITOPS_VERSION=gitops_version,
        ARCH=ARCH,
        last_minor_for_major_bash=last_minor_for_major_bash
    )

    output_noarch = output.replace(ARCH, '${UNAME_M}')

    return output_noarch


def main():
    def parse_major_minor(value: str):
        parts = value.split(".")
        if len(parts) != 2 or not all(p.isdigit() for p in parts):
            raise argparse.ArgumentTypeError("version must be in 'X.Y' format")
        return int(parts[0]), int(parts[1])

    parser = argparse.ArgumentParser(description="Generate common_versions.sh variables.")
    parser.add_argument("version", type=str, help="The major.minor version number.")
    parser.add_argument("--update-file", default=False, action="store_true", help="Update test/bin/common_versions.sh file.")
    parser.add_argument("--create-pr", default=False, action="store_true",
                        help=("Commit the changes to a new branch, push it to the openshift/microshift, and create a pull request." +
                              "Implies --update-file. Expects following env vars to be set: ORG, REPO, GH_TOKEN or APP_ID and KEY"))
    parser.add_argument("--dry-run", default=False, action="store_true", help="Dry run")
    args = parser.parse_args()

    major, minor = parse_major_minor(args.version)
    output = generate_common_versions(major, minor)

    if args.update_file or args.create_pr:
        logging.info("Updating test/bin/common_versions.sh file")
        dest_file = pathlib.Path(__file__).resolve().parent / '../common_versions.sh'
        with open(dest_file, 'w') as f:
            f.write(output)
    else:
        print(output)

    if args.create_pr:
        g = gitutils.GitUtils(dry_run=args.dry_run)
        if not g.file_changed("test/bin/common_versions.sh"):
            logging.info("No changes to test/bin/common_versions.sh")
            exit(0)

        base_branch = g.git_repo.active_branch.name
        if not base_branch.startswith(f"release-{args.version}"):
            logging.error(f"Script is expected to be executed on branch starting with 'release-{args.version}', but it's {base_branch}")
            exit(1)

        gh = ghutils.GithubUtils(dry_run=args.dry_run)
        g.setup_remote_with_token(gh.token, gh.org, gh.repo)
        new_branch_name = f"common-versions-update-{base_branch}"
        g.checkout_branch(new_branch_name)
        g.add_files_to_staging_area(["test/bin/common_versions.sh"])
        g.commit("Update common_versions.sh")
        g.push(new_branch_name, base_branch, gh)

        pull_req = gh.get_existing_pr_for_a_branch(base_branch, new_branch_name)
        if pull_req is None:
            # Assuming the script always runs against `release-X.y` branch for the value in brackets.
            pr_title = f"[{base_branch}] NO-ISSUE: Update common_versions.sh"
            pipeline_command = "/pipeline auto"
            pr_body = (
                "/label tide/merge-method-squash\n"
                "/label backport-risk-assessed\n"
                "/label jira/valid-bug\n"
                f"{pipeline_command}\n"
            )
            pull_req = gh.create_pr(base_branch, new_branch_name, pr_title, pr_body)
            # The pipeline controller only reads issue comments, not the PR body.
            gh.post_comment(pull_req, pipeline_command)


if __name__ == "__main__":
    main()
