*** Settings ***
Documentation       Verify that MicroShift only introduces expected CIS Level 2
...                 changes on a hardened RHEL system. Runs an OpenSCAP scan
...                 before and after installing MicroShift and asserts that
...                 every new failure belongs to a known set of rules inherent
...                 to Kubernetes container networking.

Library             Collections
Resource            ../../resources/common.resource
Resource            ../../resources/oc.resource
Resource            ../../resources/ostree-health.resource
Resource            ../../resources/microshift-host.resource
Resource            ../../resources/microshift-process.resource
Resource            ../../resources/microshift-network.resource
Resource            ../../resources/microshift-rpm.resource

Suite Setup         Setup
Suite Teardown      Teardown

Test Tags           slow


*** Variables ***
${USHIFT_HOST}                  ${EMPTY}
${USHIFT_USER}                  ${EMPTY}
${SOURCE_REPO_URL}              ${EMPTY}
${TARGET_VERSION}               ${EMPTY}
${API_PORT}                     6443
${OSCAP_BASELINE_FILE}          /tmp/cis-baseline-results.xml
${OSCAP_POST_FILE}              /tmp/cis-post-results.xml
${OSCAP_REPORT_FILE}            /tmp/cis-post-report.html
${OSCAP_PROFILE}                xccdf_org.ssgproject.content_profile_cis
${SCAP_DS_FILE}                 ${EMPTY}
${CIS_REQUIREMENTS_FILE}        ${EMPTY}
${CIS_HARDEN_FILE}              ${EMPTY}

# Bounds for installing the Ansible dependencies listed in the requirements
# file: attempts per install step, delay between attempts, and the per-attempt
# timeout and grace period before the attempt is killed (both in seconds).
${CIS_DEPS_ATTEMPTS}            3x
${CIS_DEPS_RETRY_INTERVAL}      30s
${CIS_DEPS_ATTEMPT_TIMEOUT}     300
${CIS_DEPS_KILL_AFTER}          10

# Rules that MicroShift is known to cause. Any new failure outside this
# set means MicroShift introduced an unexpected CIS regression.
@{KNOWN_MICROSHIFT_RULES}
...                             sysctl_net_ipv4_ip_forward
...                             sysctl_net_ipv6_conf_all_forwarding
...                             sysctl_net_ipv4_conf_all_forwarding
...                             sysctl_net_ipv4_conf_default_forwarding
...                             sysctl_net_ipv6_conf_default_forwarding
...                             file_permissions_ungroupowned
...                             no_files_unowned_by_user
...                             no_files_or_dirs_ungroupowned
...                             no_files_or_dirs_unowned_by_user
...                             dir_perms_world_writable_sticky_bits
...                             file_permissions_unauthorized_world_writable
...                             audit_rules_privileged_commands


*** Test Cases ***
MicroShift Only Introduces Expected CIS Changes
    [Documentation]    Compare pre- and post-MicroShift OpenSCAP scans.
    ...    Every new failure must be in the known set of MicroShift-caused rules.
    ${baseline}=    Get Failing Rule IDs    ${OSCAP_BASELINE_FILE}
    ${post}=    Get Failing Rule IDs    ${OSCAP_POST_FILE}
    ${delta}=    Get New Failures    ${baseline}    ${post}
    Log    Baseline failures: ${baseline}
    Log    Post-install failures: ${post}
    Log    New failures introduced by MicroShift: ${delta}
    Should Only Contain Expected Rules    ${delta}

All Pods Are Running After CIS Hardening
    [Documentation]    Verify all MicroShift pods are running on the hardened system
    All Pods Should Be Running

Smoke Test With Route
    [Documentation]    Deploy hello-microshift and expose via route to verify networking on hardened system
    [Setup]    Setup Smoke Test
    Wait Until Keyword Succeeds    10x    6s
    ...    Access Hello MicroShift Success    ${HTTP_PORT}
    [Teardown]    Teardown Smoke Test


*** Keywords ***
Setup
    [Documentation]    Harden the system, run a baseline scan, install MicroShift,
    ...    run a post-install scan, and prepare for functional tests.
    Validate Required Variables
    Login MicroShift Host
    Harden And Scan Baseline
    Install And Enable MicroShift
    Reboot And Reconnect
    Configure Firewall After Hardening
    Wait Until Greenboot Health Check Exited
    Run CIS Scan    ${OSCAP_POST_FILE}    oscap_report=${OSCAP_REPORT_FILE}
    Setup Kubeconfig

Validate Required Variables
    [Documentation]    Fail fast if any required variable is missing.
    Check Required Env Variables
    Should Not Be Empty    ${SOURCE_REPO_URL}    SOURCE_REPO_URL variable is required
    Should Not Be Empty    ${TARGET_VERSION}    TARGET_VERSION variable is required
    Should Not Be Empty    ${SCAP_DS_FILE}    SCAP_DS_FILE variable is required
    Should Not Be Empty    ${CIS_REQUIREMENTS_FILE}    CIS_REQUIREMENTS_FILE variable is required
    Should Not Be Empty    ${CIS_HARDEN_FILE}    CIS_HARDEN_FILE variable is required

Teardown
    [Documentation]    Archive scan artifacts and close SSH
    Run Keyword And Ignore Error
    ...    Command Should Work    chmod 644 ${OSCAP_BASELINE_FILE} ${OSCAP_POST_FILE} ${OSCAP_REPORT_FILE}
    Run Keyword And Ignore Error
    ...    SSHLibrary.Get File    ${OSCAP_BASELINE_FILE}    ${OUTPUTDIR}/cis-baseline-results.xml
    Run Keyword And Ignore Error
    ...    SSHLibrary.Get File    ${OSCAP_POST_FILE}    ${OUTPUTDIR}/cis-post-results.xml
    Run Keyword And Ignore Error
    ...    SSHLibrary.Get File    ${OSCAP_REPORT_FILE}    ${OUTPUTDIR}/cis-post-report.html
    Run Keyword And Ignore Error
    ...    Logout MicroShift Host

Harden And Scan Baseline
    [Documentation]    Apply CIS hardening, reboot, and run the baseline scan.
    Apply CIS Hardening
    Reboot And Reconnect
    Run CIS Scan    ${OSCAP_BASELINE_FILE}

Apply CIS Hardening
    [Documentation]    Install prerequisites, upload assets, install the Ansible dependencies
    ...    listed in the requirements file, and run the CIS hardening playbook
    Command Should Work    dnf install -y openscap-scanner scap-security-guide ansible-core git-core
    SSHLibrary.Put File    ${CURDIR}/../../assets/cis/${CIS_REQUIREMENTS_FILE}    /tmp/cis-requirements.yml
    SSHLibrary.Put File    ${CURDIR}/../../assets/cis/${CIS_HARDEN_FILE}    /tmp/cis-harden.yml
    Install CIS Ansible Dependencies    /tmp/cis-requirements.yml
    Run Hardening Playbook

Install CIS Ansible Dependencies
    [Documentation]    Install the collections and roles pinned in the requirements file
    ...    from their Git sources, retrying each step a bounded number of times.
    ...    A failure is reported as a CIS setup error, not as a CIS result.
    [Arguments]    ${requirements_file}
    TRY
        Wait Until Keyword Succeeds    ${CIS_DEPS_ATTEMPTS}    ${CIS_DEPS_RETRY_INTERVAL}
        ...    Ansible Galaxy Install Should Succeed    collection    --offline -r ${requirements_file}
        Wait Until Keyword Succeeds    ${CIS_DEPS_ATTEMPTS}    ${CIS_DEPS_RETRY_INTERVAL}
        ...    Ansible Galaxy Install Should Succeed    role    --no-deps --force -r ${requirements_file}
    EXCEPT    AS    ${error}
        Fail    CIS setup: failed to install Ansible dependencies: ${error}
    END

Ansible Galaxy Install Should Succeed
    [Documentation]    Run one time-limited ansible-galaxy install attempt on the host.
    ...    Fail with the install step, its exit code or a timeout diagnostic, and the last
    ...    lines of its error output (stdout when stderr is empty). Full output is logged.
    [Arguments]    ${content_type}    ${install_args}
    VAR    ${step}=    ansible-galaxy ${content_type} install
    ${ssh_timeout}=    Evaluate    int($CIS_DEPS_ATTEMPT_TIMEOUT) + int($CIS_DEPS_KILL_AFTER) + 30
    TRY
        ${stdout}    ${stderr}    ${rc}=    SSHLibrary.Execute Command
        ...    timeout --kill-after=${CIS_DEPS_KILL_AFTER} ${CIS_DEPS_ATTEMPT_TIMEOUT} ${step} ${install_args}
        ...    sudo=True    return_rc=True    return_stdout=True    return_stderr=True    timeout=${ssh_timeout}
    EXCEPT    AS    ${ssh_error}
        Fail    ${step} SSH execution failed or exceeded ${ssh_timeout}s: ${ssh_error}
    END
    Log    ${stdout}
    Log    ${stderr}
    ${output}=    Evaluate    "\\n".join(($stderr.strip() or $stdout.strip() or "(no output)").splitlines()[-20:])
    IF    ${rc} == 124
        Fail    ${step} timed out after ${CIS_DEPS_ATTEMPT_TIMEOUT}s (rc=124): ${output}
    ELSE IF    ${rc} == 137 or ${rc} < 0
        Fail    ${step} was killed (rc=${rc}), likely after the ${CIS_DEPS_ATTEMPT_TIMEOUT}s timeout: ${output}
    ELSE IF    ${rc} != 0
        Fail    ${step} failed (rc=${rc}): ${output}
    END

Reboot And Reconnect
    [Documentation]    Reboot the host and wait for SSH to come back.
    ...    Uses boot ID change detection only, without asserting the
    ...    exact reboot count, because CIS hardening can trigger
    ...    additional automatic reboots (crypto-policy changes, etc).
    ${old_bootid}=    Get Current Boot Id
    SSHLibrary.Start Command    reboot    sudo=True
    Wait Until Keyword Succeeds    5m    10s
    ...    System Should Be Rebooted    ${old_bootid}

Install And Enable MicroShift
    [Documentation]    Install MicroShift after CIS hardening so the scan
    ...    reveals what MicroShift changes to CIS compliance.
    ...    Uses --nogpgcheck because CIS hardening forces gpgcheck=1
    ...    on dependency repos that contain unsigned beta RPMs.
    Install Third Party Packages With Warnings
    Install MicroShift RPM Packages From Repo    ${SOURCE_REPO_URL}    ${TARGET_VERSION}    extra_args=--nogpgcheck
    Command Should Work    systemctl enable microshift

Run Hardening Playbook
    [Documentation]    Run the CIS hardening playbook in the foreground over SSH.
    ...    The playbook runs update-crypto-policies which restarts sshd,
    ...    but existing SSH connections survive the service restart.
    ${stdout}    ${stderr}    ${rc}=    Execute Command
    ...    ansible-playbook -c local /tmp/cis-harden.yml
    ...    sudo=True    return_rc=True    return_stdout=True    return_stderr=True    timeout=1800
    Log    ${stdout}
    Should Be Equal As Integers    ${rc}    0    msg=Hardening playbook failed (rc=${rc}): ${stderr}

Configure Firewall After Hardening
    [Documentation]    Open firewall ports required by MicroShift and the test suite (via SSH)
    Command Should Work    firewall-cmd --permanent --zone=public --add-port=22/tcp
    Configure Firewall Trusted Sources
    Command Should Work    firewall-cmd --permanent --zone=public --add-port=80/tcp
    Command Should Work    firewall-cmd --permanent --zone=public --add-port=443/tcp
    Command Should Work    firewall-cmd --permanent --zone=public --add-port=5353/udp
    Command Should Work    firewall-cmd --permanent --zone=public --add-port=${API_PORT}/tcp
    Command Should Work    firewall-cmd --permanent --zone=public --add-port=30000-32767/tcp
    Command Should Work    firewall-cmd --permanent --zone=public --add-port=30000-32767/udp
    Command Should Work    firewall-cmd --reload

Configure Firewall Trusted Sources
    [Documentation]    Allow pod and service network traffic through the firewall
    Command Should Work    firewall-cmd --permanent --zone=trusted --add-source=10.42.0.0/16
    Command Should Work    firewall-cmd --permanent --zone=trusted --add-source=169.254.169.1
    Command Should Work    firewall-cmd --permanent --zone=trusted --add-source=fd01::/48

Run CIS Scan
    [Documentation]    Execute the OpenSCAP CIS Level 2 scan and save results.
    [Arguments]    ${results_file}    ${oscap_report}=${EMPTY}
    ${report_arg}=    Set Variable If    "${oscap_report}" != "${EMPTY}"
    ...    --report ${oscap_report}    ${EMPTY}
    ${stdout}    ${stderr}    ${rc}=    Execute Command
    ...    oscap xccdf eval --profile ${OSCAP_PROFILE} --results ${results_file} ${report_arg} ${SCAP_DS_FILE}
    ...    sudo=True
    ...    return_rc=True
    ...    return_stdout=True
    ...    return_stderr=True
    Should Be True    ${rc} == 0 or ${rc} == 2
    ...    OpenSCAP scan failed with unexpected return code ${rc}: ${stderr}

Get Failing Rule IDs
    [Documentation]    Parse an OSCAP results XML file and return the list of
    ...    failing rule IDs (short names without the SSG prefix).
    [Arguments]    ${results_file}
    Verify Remote File Exists With Sudo    ${results_file}
    ${stdout}    ${stderr}    ${rc}=    Execute Command
    ...    python3 -c "import xml.etree.ElementTree as ET; ns={'x':'http://checklists.nist.gov/xccdf/1.2'}; tree=ET.parse('${results_file}'); rules=[rr.get('idref').replace('xccdf_org.ssgproject.content_rule_','') for rr in tree.findall('.//x:rule-result',ns) if rr.find('x:result',ns).text=='fail']; print('\\n'.join(sorted(rules)))"
    ...    sudo=True
    ...    return_rc=True
    ...    return_stdout=True
    ...    return_stderr=True
    Should Be Equal As Integers    ${rc}    0    msg=Failed to parse results: ${stderr}
    @{rules}=    Split String    ${stdout.strip()}    \n
    RETURN    ${rules}

Get New Failures
    [Documentation]    Return rule IDs that failed in post but not in baseline.
    [Arguments]    ${baseline}    ${post}
    ${delta}=    Evaluate    sorted(set($post) - set($baseline))
    RETURN    ${delta}

Should Only Contain Expected Rules
    [Documentation]    Assert every rule in the delta is in the known MicroShift set.
    ...    Logs each unexpected rule and fails if any exist.
    [Arguments]    ${delta}
    VAR    @{unexpected}=    @{EMPTY}
    FOR    ${rule}    IN    @{delta}
        ${is_known}=    Evaluate    $rule in $KNOWN_MICROSHIFT_RULES
        IF    not ${is_known}    Append To List    ${unexpected}    ${rule}
    END
    Log    Known MicroShift rules in delta: ${delta}
    IF    len($unexpected) > 0
        Fail    MicroShift introduced unexpected CIS failures: ${unexpected}
    END

Setup Smoke Test
    [Documentation]    Create hello-microshift pod and expose via route
    ${ns}=    Create Unique Namespace
    VAR    ${NAMESPACE}=    ${ns}    scope=TEST
    Create Hello MicroShift Pod
    Expose Hello MicroShift
    Oc Expose    svc hello-microshift --hostname hello-microshift.cluster.local -n ${NAMESPACE}

Teardown Smoke Test
    [Documentation]    Clean up smoke test resources
    Run Keyword And Ignore Error    Oc Delete    route/hello-microshift -n ${NAMESPACE}
    Run Keyword And Ignore Error    Delete Hello MicroShift Pod And Service
    Run Keyword And Ignore Error    Remove Namespace    ${NAMESPACE}
