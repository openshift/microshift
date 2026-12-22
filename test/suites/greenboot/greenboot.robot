*** Settings ***
Documentation       Tests related to greenboot

Resource            ../../resources/systemd.resource
Resource            ../../resources/ostree-health.resource
Resource            ../../resources/microshift-config.resource
Library             ../../resources/journalctl.py

Suite Setup         Setup Suite
Suite Teardown      Teardown Suite

Test Tags           restart    slow


*** Variables ***
${LOCAL_WORKLOAD_FILE}          ../docs/config/busybox_running_check.sh
${GREENBOOT_WORKLOAD_FILE}      /etc/greenboot/check/required.d/50_busybox_running_check.sh
${GREENBOOT_CONFIG_FILE}        /etc/greenboot/greenboot.conf
${WAIT_TIMEOUT}                 180
${GREENBOOT_CONFIG_CONTENT}     MICROSHIFT_WAIT_TIMEOUT_SEC=${WAIT_TIMEOUT}
${MANIFEST_SOURCE_DIR}          ./assets/kustomizations/greenboot/
${MANIFEST_DIR}                 /etc/microshift/manifests
${INVALID_NODE_IP_DROPIN}       99-greenboot-invalid-node-ip


*** Test Cases ***
Run with User Workload
    [Documentation]    Add a user workload, verify that it starts and greenboot is successful
    Wait For MicroShift Healthcheck Success
    Add User Workload
    Cleanup And Start

    [Teardown]    Run Keywords
    ...    Cleanup User Workload
    ...    Cleanup And Start

Simulate Service Failure
    [Documentation]    Verify that an invalid node IP prevents startup and fails the Greenboot healthcheck.
    Wait Until Greenboot Health Check Exited
    Wait For MicroShift Healthcheck Success
    Stop MicroShift
    Drop In MicroShift Config    node: {nodeIP: not-an-ip}    ${INVALID_NODE_IP_DROPIN}
    ${cursor}=    Get Journal Cursor
    Command Should Fail    systemctl start microshift.service
    Pattern Should Appear In Log Output
    ...    ${cursor}
    ...    error validating node[.]nodeIP.*not-an-ip
    ...    retries=5
    ...    wait=1
    Command Should Fail    microshift healthcheck -v=2 --timeout=15s

    [Teardown]    Run Keywords
    ...    Remove Drop In MicroShift Config    ${INVALID_NODE_IP_DROPIN}
    ...    AND    Reboot MicroShift Host
    ...    AND    Wait Until Greenboot Health Check Exited

Simulate Pod Failure
    [Documentation]    Simulate pod network failure
    Wait Until Greenboot Health Check Exited
    Wait For MicroShift Healthcheck Success
    Disrupt Pod Network
    Restart MicroShift
    # Lower the default wait timeout to fail-fast tests
    Run Keyword And Expect Error    0 != 1
    ...    Wait For MicroShift Healthcheck Success    ${WAIT_TIMEOUT}s

    [Teardown]    Run Keywords
    ...    Remove Drop In MicroShift Config    10-svcNetwork
    ...    AND
    ...    Cleanup And Start


*** Keywords ***
Setup Suite
    [Documentation]    Set up all of the tests in this suite
    Check Required Env Variables
    Login MicroShift Host
    Setup Kubeconfig
    # Change the default timeout to fail-fast tests
    Upload String To File    ${GREENBOOT_CONFIG_CONTENT}    ${GREENBOOT_CONFIG_FILE}

Add User Workload
    [Documentation]    Upload User workload files to the MicroShift host
    Put File    ${LOCAL_WORKLOAD_FILE}    /tmp/busybox_running_check.sh
    ${stdout}    ${rc}=    Execute Command
    ...    [ -f ${GREENBOOT_WORKLOAD_FILE} ] || sudo mv /tmp/busybox_running_check.sh ${GREENBOOT_WORKLOAD_FILE}
    ...    sudo=True    return_rc=True
    Should Be Equal As Integers    0    ${rc}

    Put Directory    ${MANIFEST_SOURCE_DIR}    /tmp/manifests
    ${stdout}    ${rc}=    Execute Command
    ...    cp -f /tmp/manifests/* ${MANIFEST_DIR} && sudo rm -rf /tmp/manifests
    ...    sudo=True    return_rc=True
    Should Be Equal As Integers    0    ${rc}

Cleanup User Workload
    [Documentation]    Remove User workload files from the MicroShift host
    ${stdout}    ${rc}=    Execute Command
    ...    rm -rf ${GREENBOOT_WORKLOAD_FILE} ${MANIFEST_DIR}/*
    ...    sudo=True    return_rc=True
    Should Be Equal As Integers    0    ${rc}

Disrupt Pod Network
    [Documentation]    Prevent MicroShift pods from starting correctly
    ${configuration}=    Catenate    SEPARATOR=\n
    ...    network:
    ...    \ clusterNetwork:
    ...    \ - 10.42.0.0/16
    ...    \ serviceNetwork:
    ...    \ - 10.66.0.0/16
    ...
    Drop In MicroShift Config    ${configuration}    10-svcNetwork

Cleanup And Start
    [Documentation]    Wipe MicroShift data and restart the system
    Cleanup MicroShift    --all    --keep-images
    Enable MicroShift
    Reboot MicroShift Host
    Wait Until Greenboot Health Check Exited
