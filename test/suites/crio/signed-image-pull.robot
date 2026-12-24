*** Settings ***
Documentation       Verification of a signed Red Hat image pull through CRI-O
...                 using the packaged signature policy and registry-discovery
...                 configuration.

Resource            ../../resources/microshift-host.resource
Library             String

Suite Setup         Setup
Suite Teardown      Teardown


*** Variables ***
${POLICY_PATH}                  /etc/containers/policy.json
${POLICY_BACKUP_PATH}           /tmp/signed-image-pull-policy-backup.json
${TEST_POLICY_PATH}             /tmp/signed-image-pull-test-policy.json
${SIGNED_IMAGE}                 registry.access.redhat.com/ubi9/ubi-minimal:9.6
${SIGNED_IMAGE_REPOSITORY}      registry.access.redhat.com/ubi9/ubi-minimal
${SIGNED_IMAGE_REGISTRY}        registry.access.redhat.com
@{PACKAGED_POLICY_PATHS}        /usr/share/containers/policy.json
...                             /etc/containers/policy.json.orig


*** Test Cases ***
Pull Signed Red Hat Image
    [Documentation]    Verify that CRI-O pulls a signed Red Hat image from an
    ...    empty image cache while the packaged signature requirements are
    ...    enforced, without changing registry-discovery configuration in the test.
    Log Container Configuration
    Backup Container Policy
    TRY
        Enable Signature Verification For Test Image
        Remove Cached Test Image
        Command Should Work    crictl pull ${SIGNED_IMAGE}
    FINALLY
        Restore Container Policy
    END


*** Keywords ***
Setup
    [Documentation]    Test suite setup
    Login MicroShift Host

Teardown
    [Documentation]    Test suite teardown
    Logout MicroShift Host

Log Container Configuration
    [Documentation]    Record package versions and registry-discovery
    ...    configuration locations to make a failed signed pull actionable.
    ${packages}    ${packages_error}    ${packages_rc}=    Command Execution
    ...    rpm -q cri-o containers-common
    Log    Installed package versions (rc=${packages_rc}):\n${packages}\n${packages_error}
    ${crio_version}    ${crio_error}    ${crio_rc}=    Command Execution    crio --version
    Log    CRI-O version (rc=${crio_rc}):\n${crio_version}\n${crio_error}
    ${registries_d}    ${registries_d_error}    ${registries_d_rc}=    Command Execution
    ...    ls -la /etc/containers/registries.d/ /usr/share/containers/registries.d/
    Log    Registry discovery configuration (rc=${registries_d_rc}):\n${registries_d}\n${registries_d_error}

Backup Container Policy
    [Documentation]    Back up the active container policy for restoration in teardown
    Command Should Work    cp --archive ${POLICY_PATH} ${POLICY_BACKUP_PATH}

Enable Signature Verification For Test Image
    [Documentation]    Enforce the packaged signature requirements for the
    ...    test image repository in the active container policy, without
    ...    changing any other policy entry.
    ${packaged_policy}=    Get Packaged Policy Path
    ${policy_update}=    Catenate    SEPARATOR=${SPACE}
    ...    jq -c --slurpfile vendor ${packaged_policy}
    ...    '.transports.docker["${SIGNED_IMAGE_REPOSITORY}"]
    ...    = ($vendor[0].transports.docker["${SIGNED_IMAGE_REGISTRY}"] | if (type == "array"
    ...    and length > 0 and (.[0].type == "signedBy" or .[0].type == "sigstoreSigned"))
    ...    then . else error("the packaged policy must require a signature for ${SIGNED_IMAGE_REGISTRY}") end)'
    ...    ${POLICY_PATH} > ${TEST_POLICY_PATH}
    Command Should Work    ${policy_update}
    Command Should Work    install -m 0644 ${TEST_POLICY_PATH} ${POLICY_PATH}

Remove Cached Test Image
    [Documentation]    Remove the test image from the CRI-O image cache and
    ...    verify that no cached copy remains, so that the pull cannot be
    ...    served from the cache.
    ${stdout}    ${stderr}    ${rc}=    Command Execution    crictl rmi ${SIGNED_IMAGE}
    Log    crictl rmi ${SIGNED_IMAGE} (rc=${rc}):\n${stdout}\n${stderr}
    ${cached_images}=    Command Should Work    crictl images --quiet ${SIGNED_IMAGE}
    ${trimmed_images}=    Strip String    ${cached_images}
    Should Be Empty    ${trimmed_images}

Restore Container Policy
    [Documentation]    Restore the container policy backed up before the test
    Command Should Work    mv ${POLICY_BACKUP_PATH} ${POLICY_PATH}

Get Packaged Policy Path
    [Documentation]    Return the path of the packaged container policy,
    ...    preferring the vendor location used by containers-common on
    ...    CentOS Stream 10 and falling back to the original policy
    ...    preserved by the kickstart on CentOS Stream 9.
    FOR    ${path}    IN    @{PACKAGED_POLICY_PATHS}
        ${stdout}    ${stderr}    ${rc}=    Command Execution    test -f ${path}
        Log    Checking for packaged policy at ${path} (rc=${rc}) ${stderr}
        IF    ${rc} == 0    RETURN    ${path}
    END
    Fail    No packaged container policy found in ${PACKAGED_POLICY_PATHS}
