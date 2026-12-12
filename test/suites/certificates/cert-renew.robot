*** Settings ***
Documentation       Online certificate preparation, startup activation, and structured output.

Resource            ../../resources/common.resource
Resource            ../../resources/dns.resource
Resource            ../../resources/microshift-config.resource
Resource            ../../resources/microshift-host.resource
Resource            ../../resources/microshift-process.resource
Library             Collections
Library             ../../resources/DataFormats.py
Library             ../../resources/CertRenew.py

Suite Setup         Setup
Suite Teardown      Teardown

Test Tags           restart


*** Variables ***
${CERTIFICATE_LOCK}             /var/lib/microshift-backups/certs.lock
${RUNTIME_LOCK}                 /var/lib/microshift-backups/certs-runtime.lock
${KUBELET_SIGNER_DIR}           /var/lib/microshift/certs/kubelet-csr-signer-signer
${HOST_KUBECONFIG}              /var/lib/microshift/resources/kubeadmin/kubeconfig
${SAVED_KUBECONFIG}             /tmp/cert-renew-saved-kubeconfig
${OLD_CA_PATTERNS}              /tmp/cert-renew-old-ca-lines
${TC19_SNAPSHOT_DIR}            /tmp/cert-renew-identity-check
${REDISTRIBUTION_WARNING}       Kubeconfigs stored outside the MicroShift data directory must be copied again after activation at the next MicroShift start.


*** Test Cases ***
Running Service Allows Pending Renewal
    [Documentation]    Runtime and operation locks use existing SELinux policy and separate activation from preparation.
    ${metadata}=    Command Should Work    stat -c '%a %C' ${CERTIFICATE_LOCK}
    Should Match Regexp    ${metadata}    ^600 .*:container_var_lib_t:
    ${rc}=    Execute Command
    ...    flock -n -x ${CERTIFICATE_LOCK} true    sudo=True    return_stdout=False    return_rc=True
    Should Be Equal As Integers    ${rc}    0
    ${metadata}=    Command Should Work    stat -c '%a %C' ${RUNTIME_LOCK}
    Should Match Regexp    ${metadata}    ^600 .*:container_var_lib_t:
    ${rc}=    Execute Command
    ...    flock -n -x ${RUNTIME_LOCK} true    sudo=True    return_stdout=False    return_rc=True
    Should Be Equal As Integers    ${rc}    1
    Certificate Status Document

Dry Run Validates Both Modes Without Changing Material
    [Documentation]    JSON and YAML planning work while running and preserve certificates, keys, and kubeconfigs.
    ${before}=    Certificate Material Digest
    ${status}=    Certificate Status Document
    FOR    ${mode}    IN    serving    ca
        FOR    ${format}    IN    json    yaml
            ${result}=    Renewal Document    ${mode}    ${format}    --dry-run
            Validate Renewal Document    ${result}    ${mode}    ${True}    ${status}
        END
    END
    ${after}=    Certificate Material Digest
    Should Be Equal    ${before}    ${after}
    MicroShift Service Is Active

CA Renewal Rejects An Empty Serial Counter
    [Documentation]    Dry-run and apply reject an empty intermediate CA counter before publishing a renewal.
    VAR    ${counter}=    ${KUBELET_SIGNER_DIR}/csr-signer/serial.txt
    Command Should Work    cp -a ${counter} ${counter}.saved
    TRY
        Command Should Work    truncate -s 0 ${counter}
        FOR    ${flags}    IN    --ca --dry-run    --ca
            Renewal Error Should Be Reported    microshift certs renew ${flags} -o json    json    RenewalFailed
            ${size}=    Command Should Work    stat -c %s ${counter}
            Should Be Equal As Integers    ${size}    0
        END
        Command Should Work    test ! -e /var/lib/microshift/.cert-renewal/pending.json
    FINALLY
        Command Should Work    mv ${counter}.saved ${counter}
    END

Startup Waits For An Existing Certificate Operation
    [Documentation]    A busy operation lock delays startup without causing a process restart.
    Stop MicroShift
    Command Should Work
    ...    systemd-run --quiet --collect --unit=microshift-cert-lock-test flock -x ${CERTIFICATE_LOCK} sleep 120
    Wait Until Keyword Succeeds    10x    500ms    Certificate Lock Is Held    ${CERTIFICATE_LOCK}
    Command Should Work    systemctl start --no-block microshift
    Wait Until Keyword Succeeds    10x    500ms    Certificate Lock Is Held    ${RUNTIME_LOCK}
    ${pid}=    Get Systemd Setting    microshift.service    MainPID
    Should Not Be Equal As Integers    ${pid}    0
    Command Should Work    systemctl stop microshift-cert-lock-test
    Wait For MicroShift
    ${current_pid}=    Get Systemd Setting    microshift.service    MainPID
    Should Be Equal    ${pid}    ${current_pid}
    Certificate Lock Is Stable
    Command Should Work    flock -n -x ${CERTIFICATE_LOCK} true
    [Teardown]    Run Keywords
    ...    Execute Command    systemctl stop microshift-cert-lock-test    sudo=True
    ...    AND    Restart MicroShift

Renewal Can Replace Pending Material While Running
    [Documentation]    Both modes prepare successfully without touching active files or restarting the service.
    ${before}=    Certificate Material Digest
    ${pid}=    MicroShift Process ID
    ${status}=    Certificate Status Document
    FOR    ${mode}    IN    serving    ca
        ${result}=    Renewal Document    ${mode}    json
        Validate Renewal Document    ${result}    ${mode}    ${False}    ${status}
        Pending Renewal Matches Result    ${result}
    END
    ${after}=    Certificate Material Digest
    Should Be Equal    ${before}    ${after}
    ${current_pid}=    MicroShift Process ID
    Should Be Equal    ${pid}    ${current_pid}
    MicroShift Service Is Active
    Wait For MicroShift
    [Teardown]    Restart MicroShift

Exactly One Renewal Mode Is Required
    [Documentation]    Missing and conflicting mode selections are rejected before staging.
    FOR    ${format}    IN    json    yaml
        Renewal Error Should Be Reported
        ...    microshift certs renew --dry-run -o ${format}    ${format}    InvalidArguments
        Renewal Error Should Be Reported
        ...    microshift certs renew --serving --ca --dry-run -o ${format}    ${format}    InvalidArguments
    END

Unprivileged Renewal Is Refused
    [Documentation]    Both renewal modes and read-only planning require root privileges.
    FOR    ${format}    IN    json    yaml
        Renewal Error Should Be Reported
        ...    runuser -u nobody -- microshift certs renew --serving --dry-run -o ${format}
        ...    ${format}    InsufficientPrivileges
        Renewal Error Should Be Reported
        ...    runuser -u nobody -- microshift certs renew --serving -o ${format}
        ...    ${format}    InsufficientPrivileges
        Renewal Error Should Be Reported
        ...    runuser -u nobody -- microshift certs renew --ca -o ${format}
        ...    ${format}    InsufficientPrivileges
    END

Invalid Configuration Is Rejected Before Lock Acquisition
    [Documentation]    Invalid configuration fails before preparing or recovering a transaction, even with a busy lock.
    ${before}=    Certificate Material Digest
    Drop In MicroShift Config    debugging: [\n    99-cert-renew-test
    FOR    ${format}    IN    json    yaml
        Renewal Error Should Be Reported
        ...    flock -x ${CERTIFICATE_LOCK} microshift certs renew --serving --dry-run -o ${format}
        ...    ${format}    InvalidConfiguration
    END
    ${after}=    Certificate Material Digest
    Should Be Equal    ${before}    ${after}
    [Teardown]    Remove Drop In MicroShift Config    99-cert-renew-test

Busy Certificate Lock Reports Appropriate Errors
    [Documentation]    Status and dry-run lock failures must not claim that renewal failed.
    FOR    ${format}    IN    json    yaml
        Renewal Error Should Be Reported
        ...    flock -x ${CERTIFICATE_LOCK} microshift certs status -o ${format}
        ...    ${format}    InternalError
        Renewal Error Should Be Reported
        ...    flock -x ${CERTIFICATE_LOCK} microshift certs renew --serving --dry-run -o ${format}
        ...    ${format}    InternalError
        Renewal Error Should Be Reported
        ...    flock -x ${CERTIFICATE_LOCK} microshift certs renew --serving -o ${format}
        ...    ${format}    RenewalFailed
    END

Leaf Renewal Keeps CAs Unchanged
    [Documentation]    Prepare leaves online, preserve active TLS and CA bytes, and activate only on restart.
    ${pods_before}=    Certificate Consumer Pod UIDs
    ${before}=    Certificate Status Document
    ${files_before}=    Certificate Material Digest
    ${served_before}=    Served Certificate Fingerprints
    ${ca_before}=    CA Material Digest
    ${result}=    Renewal Document    serving    json
    Validate Renewal Document    ${result}    serving    ${False}    ${before}
    ${ca_after}=    CA Material Digest
    Should Be Equal    ${ca_before}    ${ca_after}
    Renewal Has Not Changed Active Material    ${files_before}    ${served_before}
    Pending Renewal Matches Result    ${result}
    Certificate Consumers Have Not Restarted    ${pods_before}
    Restart MicroShift
    Renewal Matches Current Status    ${result}
    ${ca_after}=    CA Material Digest
    Should Be Equal    ${ca_before}    ${ca_after}
    ${served_after}=    Served Certificate Fingerprints
    Should Not Be Equal    ${served_before}    ${served_after}
    Renewal Activation Has Finished
    Certificate Consumers Use Renewed Material    ${pods_before}    ${False}

CA Renewal Updates The Whole Chain
    [Documentation]    Prepare all CAs online with old credentials still usable; activate the new chain on restart.
    ${serial_before}=    Command Should Work    cat ${KUBELET_SIGNER_DIR}/serial.txt
    ${pods_before}=    Certificate Consumer Pod UIDs
    ${before}=    Certificate Status Document
    ${files_before}=    Certificate Material Digest
    ${served_before}=    Served Certificate Fingerprints
    ${ca_before}=    CA Material Digest
    ${result}=    Renewal Document    ca    yaml
    Validate Renewal Document    ${result}    ca    ${False}    ${before}
    Renewal Has Not Changed Active Material    ${files_before}    ${served_before}
    Pending Renewal Matches Result    ${result}
    Certificate Consumers Have Not Restarted    ${pods_before}
    Restart MicroShift
    ${restarts}=    Get Systemd Setting    microshift.service    NRestarts
    Should Be Equal As Integers    ${restarts}    0    msg=CA activation must not require an automatic startup retry
    ${ca_after}=    CA Material Digest
    Should Not Be Equal    ${ca_before}    ${ca_after}
    CSR Signer Serial Has Advanced    ${serial_before}
    Renewal Matches Current Status    ${result}
    Renewal Activation Has Finished
    Certificate Consumers Use Renewed Material    ${pods_before}    ${True}

Startup Repairs Interrupted CA Writes Without Resetting Counters
    [Documentation]    Recover incomplete root and intermediate key writes, reissue descendants and retain issuance history.
    FOR    ${signer_dir}    IN    ${KUBELET_SIGNER_DIR}    ${KUBELET_SIGNER_DIR}/csr-signer
        Stop MicroShift
        ${root_serial}=    Command Should Work    cat ${KUBELET_SIGNER_DIR}/serial.txt
        ${child_serial}=    Command Should Work    cat ${KUBELET_SIGNER_DIR}/csr-signer/serial.txt
        ${counter_inode}=    Command Should Work    stat -c '%d:%i' ${KUBELET_SIGNER_DIR}/serial.txt
        Command Should Work    truncate -s 0 ${signer_dir}/ca.key
        Start And Wait For MicroShift
        ${new_counter_inode}=    Command Should Work    stat -c '%d:%i' ${KUBELET_SIGNER_DIR}/serial.txt
        Should Not Be Equal    ${counter_inode}    ${new_counter_inode}
        ...    msg=The parent counter must be replaced when reissuing its intermediate
        CSR Signer Serial Has Advanced    ${root_serial}
        ${client_serial}=    Command Should Work
        ...    openssl x509 -in ${KUBELET_SIGNER_DIR}/csr-signer/kubelet-client/client.crt -noout -serial
        Should Be True    int($client_serial.split('=')[1], 16) > int($child_serial, 16)
        ${verify}=    Catenate
        ...    SEPARATOR=${SPACE}
        ...    openssl verify -CAfile ${KUBELET_SIGNER_DIR}/ca.crt -untrusted ${KUBELET_SIGNER_DIR}/csr-signer/ca.crt
        ...    ${KUBELET_SIGNER_DIR}/csr-signer/kubelet-client/client.crt ${KUBELET_SIGNER_DIR}/csr-signer/kubelet-server/server.crt
        Command Should Work    ${verify}
    END
    [Teardown]    Start And Wait For MicroShift

Unchanged Certificates Do Not Restart Managed Pods
    [Documentation]    Ordinary starts preserve certificate generations and do not wait for a certificate rollout.
    ${before}=    Certificate Consumer Pod UIDs
    Restart MicroShift
    ${logs}=    Command Should Work
    ...    journalctl -u microshift --no-pager _SYSTEMD_INVOCATION_ID="$(systemctl show -p InvocationID --value microshift)"
    Should Not Contain    ${logs}    Waiting for OVN pod rollout
    Certificate Consumers Have Not Restarted    ${before}
    Certificate Consumers Can Reach The API

Stopped Renewal Waits For Startup Too
    [Documentation]    Preparation while stopped has the same pending contract and does not start the service.
    Stop MicroShift
    ${before}=    Certificate Status Document
    ${files_before}=    Certificate Material Digest
    ${result}=    Renewal Document    serving    yaml
    Validate Renewal Document    ${result}    serving    ${False}    ${before}
    ${files_after}=    Certificate Material Digest
    Should Be Equal    ${files_before}    ${files_after}
    Pending Renewal Matches Result    ${result}
    ${state}=    Get Systemd Setting    microshift.service    ActiveState
    Should Be Equal    ${state}    inactive
    Start And Wait For MicroShift
    ${files_after}=    Certificate Material Digest
    Should Not Be Equal    ${files_before}    ${files_after}
    Renewal Matches Current Status    ${result}
    Renewal Activation Has Finished
    [Teardown]    Start And Wait For MicroShift

Unrelated Configuration Change Still Activates Renewal
    [Documentation]    Logging configuration does not invalidate prepared certificates.
    ${files_before}=    Certificate Material Digest
    ${result}=    Renewal Document    serving    json
    Drop In MicroShift Config    debugging:\n\ \ logLevel: Debug\n    99-cert-renew-test
    Restart MicroShift
    ${files_after}=    Certificate Material Digest
    Should Not Be Equal    ${files_before}    ${files_after}
    Renewal Matches Current Status    ${result}
    Renewal Activation Has Finished
    [Teardown]    Run Keywords
    ...    Remove Drop In MicroShift Config    99-cert-renew-test
    ...    AND    Restart MicroShift

Configured Lifetimes Can Be Prepared While Running
    [Documentation]    CLI reads new validity settings without a restart; activation still waits for startup.
    ${before}=    Certificate Status Document
    ${digest}=    Certificate Material Digest
    ${pid}=    MicroShift Process ID
    Drop In Certificate Policy
    Certificate Policy Changed Without Reissuing    ${before}
    ${ca_before}=    CA Material Digest
    ${plan}=    Renewal Document    serving    yaml    --dry-run
    Validate Renewal Document    ${plan}    serving    ${True}    ${before}
    ${result}=    Renewal Document    serving    json
    Validate Renewal Document    ${result}    serving    ${False}    ${before}
    ${after}=    Certificate Material Digest
    Should Be Equal    ${digest}    ${after}
    ${current_pid}=    MicroShift Process ID
    Should Be Equal    ${pid}    ${current_pid}
    Restart MicroShift
    Renewal Matches Current Status    ${result}
    Renewal Activation Has Finished
    Configured Certificate Lifetimes Are Applied    ${False}    ${result}    1008    17520
    ${ca_after}=    CA Material Digest
    Should Be Equal    ${ca_before}    ${ca_after}
    [Teardown]    Restore Certificate Policy

Configured CA Renewal Bounds Descendant Lifetimes
    [Documentation]    All renewed CAs use the configured lifetime and no descendant outlives its parent.
    Drop In Certificate Policy
    ${digest}=    Certificate Material Digest
    ${result}=    Renewal Document    ca    yaml
    ${after}=    Certificate Material Digest
    Should Be Equal    ${digest}    ${after}
    # Changing restart policy must not invalidate the prepared six-week certificates.
    Drop In Certificate Policy    true
    Restart MicroShift
    Renewal Matches Current Status    ${result}
    Renewal Activation Has Finished
    Configured Certificate Lifetimes Are Applied    ${True}    ${result}    1008    17520
    [Teardown]    Restore Certificate Policy

Invalid Certificate Lifetimes Are Rejected
    [Documentation]    Invalid policy fails status and renewal without mutating active certificates or pending renewal.
    ${before}=    Certificate Material Digest
    FOR    ${policy}    IN
    ...    {servingValidity: 0s}
    ...    {caValidity: -1h}
    ...    {servingValidity: 1008h, caValidity: 1008h}
    ...    {servingValidity: six-weeks}
        Drop In MicroShift Config    certificates: ${policy}\n    99-cert-renew-policy
        FOR    ${format}    IN    json    yaml
            Renewal Error Should Be Reported
            ...    microshift certs renew --serving -o ${format}    ${format}    InvalidConfiguration
            Renewal Error Should Be Reported
            ...    microshift certs status -o ${format}    ${format}    InvalidConfiguration
        END
    END
    ${after}=    Certificate Material Digest
    Should Be Equal    ${before}    ${after}
    MicroShift Service Is Active
    [Teardown]    Remove Drop In MicroShift Config    99-cert-renew-policy

Certificate Configuration Change Discards Pending Renewal
    [Documentation]    Stale renewal must not block startup or skip normal generation for new SANs.
    ${ca_before}=    CA Material Digest
    ${result}=    Renewal Document    ca    json
    Pending Renewal Matches Result    ${result}
    # Preserve the host SAN so Restart MicroShift can retrieve its kubeconfig.
    Drop In MicroShift Config
    ...    apiServer:\n\ \ subjectAltNames:\n\ \ \ \ - ${USHIFT_HOST}\n\ \ \ \ - renewal-config.example.test\n
    ...    99-cert-renew-test
    Restart MicroShift
    Renewal Activation Has Finished
    ${ca_after}=    CA Material Digest
    Should Be Equal    ${ca_before}    ${ca_after}
    ${certificate}=    Command Should Work
    ...    bash -c 'timeout 10 openssl s_client -connect 127.0.0.1:6443 -servername renewal-config.example.test </dev/null 2>/dev/null | openssl x509 -noout -checkhost renewal-config.example.test'
    Should Contain    ${certificate}    does match certificate
    [Teardown]    Run Keywords
    ...    Remove Drop In MicroShift Config    99-cert-renew-test
    ...    AND    Restart MicroShift

Corrupt Pending Metadata Does Not Block Startup
    [Documentation]    Reject corrupt metadata, retain a visible warning, and clear it only after replacement activation.
    ${ca_before}=    CA Material Digest
    Corrupt Pending Certificate Metadata
    Certificate Renewal Warning Is Reported    Pending certificate renewal metadata is invalid
    Restart MicroShift
    Certificate Renewal Warning Is Reported    A pending certificate renewal was rejected
    ${ca_after}=    CA Material Digest
    Should Be Equal    ${ca_before}    ${ca_after}
    ${message}=    Command Should Work
    ...    journalctl -u microshift -b --no-pager | grep -F 'A pending certificate renewal was rejected' | tail -n 1
    Should Contain    ${message}    continuing normal certificate initialization
    Command Should Work    test -d /var/lib/microshift/.cert-renewal-rejected
    Restart MicroShift
    Certificate Renewal Warning Is Reported    A pending certificate renewal was rejected
    ${result}=    Renewal Document    serving    json
    Pending Renewal Matches Result    ${result}
    Certificate Renewal Warning Is Reported    A pending certificate renewal was rejected
    Restart MicroShift
    Renewal Matches Current Status    ${result}
    Renewal Activation Has Finished
    Rejected Renewal Warning Has Cleared
    [Teardown]    Run Keyword If Test Failed    Replace Rejected Renewal

Missing Pending Generation Does Not Block Startup
    [Documentation]    A pending record pointing to a missing generation is rejected without replacing active CAs.
    ${ca_before}=    CA Material Digest
    ${result}=    Renewal Document    ca    json
    Pending Renewal Matches Result    ${result}
    ${stage}=    Command Should Work    jq -r '.directory' /var/lib/microshift/.cert-renewal/pending.json
    Should Match Regexp    ${stage}    ^stage-[0-9]+$
    Command Should Work
    ...    mv /var/lib/microshift/.cert-renewal/${stage} /var/lib/microshift/.cert-renewal/${stage}.saved
    Certificate Renewal Warning Is Reported    Pending certificate renewal metadata is invalid
    Restart MicroShift
    Certificate Renewal Warning Is Reported    A pending certificate renewal was rejected
    ${ca_after}=    CA Material Digest
    Should Be Equal    ${ca_before}    ${ca_after}
    [Teardown]    Replace Rejected Renewal

Renewal Warnings Are True And Renewed Certificates Meet ProdSec Rules
    [Documentation]    Verify both halves of one renewal cycle: the impact messages
    ...    tell the truth about externally stored kubeconfig copies, and the re-issued
    ...    certificates obey the ProdSec rules. A copy saved before serving activation
    ...    still connects afterwards and serving renewal warns about nothing; CA
    ...    renewal warns that stored kubeconfig copies must be taken again, and the
    ...    saved copy is indeed rejected after CA activation. Across both activations
    ...    every changed certificate gets a new private key and serial number with
    ...    unchanged subject and SANs, every private key stays mode 0600 and
    ...    root-owned, and after CA activation no certificate file, ConfigMap, or
    ...    Secret still trusts an old CA. A new certificate on an old key leaves a
    ...    stolen key valid, and a still-trusted old CA keeps accepting what it signed.
    ...    OCPSTRAT-2899 TC-09, TC-19
    ...    Fulfills OCPSTRAT-2899 AC #3 (MUST): clear impact messaging, and the
    ...    ProdSec guidance: key permissions, no key reuse, old CA untrusted.
    [Tags]    qe    ocpstrat-2899
    # install forces mode 600 even if the destination was pre-created by
    # another local user with permissive permissions; cp would preserve them.
    Command Should Work    install -m 600 ${HOST_KUBECONFIG} ${SAVED_KUBECONFIG}
    # The snapshots and their comparison stay on the host: certificate
    # subjects and SANs must not end up in the Robot log.
    Command Should Work    install -d -m 700 ${TC19_SNAPSHOT_DIR}
    Save Certificate Identity Snapshot    ${TC19_SNAPSHOT_DIR}/before
    Serving Renewal Keeps Identity And The Saved Kubeconfig
    ${old_ca_lines}=    CA Renewal Warns And Retires The Old CA
    Wait Until Keyword Succeeds    12x    10s
    ...    Old CA Certificates Should Not Be Trusted    ${old_ca_lines}
    [Teardown]    Cleanup Renewal Test Fixtures


*** Keywords ***
Drop In Certificate Policy
    [Documentation]    Set six-week serving and two-year CA lifetimes without changing the running service.
    [Arguments]    ${force_restart}=false
    Drop In MicroShift Config
    ...    certificates:\n\ \ servingValidity: 1008h\n\ \ caValidity: 17520h\n\ \ forceRestartOnExpirationImminent: ${force_restart}\n
    ...    99-cert-renew-policy

Restore Certificate Policy
    [Documentation]    Restore both config and issued lifetimes so randomized later suites see default
    ...    certificates. The restored default validity (1y serving / 10y CA) is asserted
    ...    so a failed restore surfaces in the test that caused it.
    Remove Drop In MicroShift Config    99-cert-renew-policy
    ${result}=    Renewal Document    ca    json
    Restart MicroShift
    Renewal Matches Current Status    ${result}
    Configured Certificate Lifetimes Are Applied    ${True}    ${result}    8760    87600

Certificate Policy Changed Without Reissuing
    [Documentation]    The CLI reads the updated policy but existing certificate validity stays unchanged.
    [Arguments]    ${before}
    ${configured}=    Certificate Status Document
    ${before_dates}=    Evaluate
    ...    [(i['service'], i['name'], i['notBefore'], i['notAfter']) for i in $before['items']]
    ${configured_dates}=    Evaluate
    ...    [(i['service'], i['name'], i['notBefore'], i['notAfter']) for i in $configured['items']]
    Should Be Equal    ${before_dates}    ${configured_dates}
    Should Be Equal    ${configured}[config][servingValidity]    1008h
    Should Be Equal    ${configured}[config][caValidity]    17520h
    Should Be Equal    ${configured}[config][forceRestartOnExpirationImminent]    ${False}

Configured Certificate Lifetimes Are Applied
    [Documentation]    Check encoded lifetimes, status and parent expiry after activation, allowing midnight alignment.
    ...    Client and peer certificates are skipped: they are issued with hardcoded
    ...    lifetimes (1y, 10y for admin-kubeconfig-client) instead of the configured
    ...    servingValidity (observed 2026-11-05 host run).
    [Arguments]    ${renewed_cas}    ${result}    ${serving_hours}    ${ca_hours}
    ${status}=    Certificate Status Document
    ${ca_expiries}=    Evaluate    {i['name']: i['notAfter'] for i in $status['items'] if i['role'] == 'ca'}
    FOR    ${item}    IN    @{status}[items]
        Should Be Equal    ${item}[status]    Healthy
        IF    $item['role'] == 'serving' or ($renewed_cas and $item['role'] == 'ca')
            # int(): the duration arguments arrive from call sites as strings,
            # and a string would turn the comparison below into a TypeError.
            ${hours}=    Evaluate    int($ca_hours if $item['role'] == 'ca' else $serving_hours)
            ${lifetime}=    Evaluate
            ...    (datetime.datetime.fromisoformat($item['notAfter'].replace('Z', '+00:00')) - datetime.datetime.fromisoformat($item['notBefore'].replace('Z', '+00:00'))).total_seconds()
            ...    modules=datetime
            Should Be True    $hours * 3600 <= $lifetime <= ($hours + 24) * 3600 + 60
        END
    END
    FOR    ${item}    IN    @{result}[items]
        IF    $item['parentCA'] is not None
            Should Be True    $item['newNotAfter'] <= $ca_expiries[$item['parentCA']]
        END
    END

Setup
    [Documentation]    Connect and wait only for MicroShift and its PKI.
    Setup Suite
    Wait For MicroShift
    ${lock_id}=    Command Should Work    stat -c '%d:%i' ${CERTIFICATE_LOCK}
    VAR    ${CERTIFICATE_LOCK_ID}=    ${lock_id}    scope=SUITE

Teardown
    [Documentation]    Remove the local kubeconfig and close the connection.
    Remove Kubeconfig
    Logout MicroShift Host

Start And Wait For MicroShift
    [Documentation]    Recover an interrupted renewal if needed, refresh kubeconfig, and check readiness.
    Command Should Work    microshift certs status -o json
    Start MicroShift
    Wait For MicroShift
    Certificate Lock Is Stable

Certificate Lock Is Stable
    [Documentation]    Renewal and service restarts must reuse the same lock inode outside the certificate tree.
    ${lock_id}=    Command Should Work    stat -c '%d:%i' ${CERTIFICATE_LOCK}
    Should Be Equal    ${lock_id}    ${CERTIFICATE_LOCK_ID}

Certificate Lock Is Held
    [Documentation]    Check contention without waiting for or changing the existing lock holder.
    [Arguments]    ${path}
    ${rc}=    Execute Command
    ...    flock -n -x ${path} true    sudo=True    return_stdout=False    return_rc=True
    Should Be Equal As Integers    ${rc}    1

Certificate Status Document
    [Documentation]    Read the current inventory for comparison with renewal selection and results.
    ${stdout}=    Command Should Work    microshift certs status -o json
    ${document}=    Json Parse    ${stdout}
    RETURN    ${document}

Certificate Material Digest
    [Documentation]    Hash the active PKI and resources without logging any certificate or key material.
    ${digest}=    Command Should Work
    ...    bash -o pipefail -c 'find /var/lib/microshift/certs /var/lib/microshift/resources -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum'
    RETURN    ${digest}

CA Material Digest
    [Documentation]    Hash CA certificates and private keys without exposing their contents.
    ${digest}=    Command Should Work
    ...    bash -o pipefail -c 'find /var/lib/microshift/certs -type f "(" -name ca.crt -o -name ca.key ")" -print0 | sort -z | xargs -0 sha256sum | sha256sum'
    RETURN    ${digest}

Renewal Document
    [Documentation]    Require a single machine-readable success document with no stderr diagnostics.
    [Arguments]    ${mode}    ${format}    ${extra}=${EMPTY}
    ${stdout}    ${stderr}    ${rc}=    Execute Command
    ...    microshift certs renew --${mode} -o ${format} ${extra}
    ...    sudo=True    return_stdout=True    return_stderr=True    return_rc=True
    Should Be Equal As Integers    ${rc}    0    msg=${stderr}
    Should Be Empty    ${stderr}
    ${document}=    Yaml Parse    ${stdout}
    RETURN    ${document}

Corrupt Pending Certificate Metadata
    [Documentation]    Corrupt only published test metadata, never active certificate files.
    ${result}=    Renewal Document    ca    json
    Pending Renewal Matches Result    ${result}
    Command Should Work    truncate -s 0 /var/lib/microshift/.cert-renewal/pending.json

Certificate Renewal Warning Is Reported
    [Documentation]    Table warnings go to stderr; JSON and YAML keep warnings inside the status document.
    [Arguments]    ${message}
    FOR    ${format}    IN    json    yaml
        ${stdout}    ${stderr}    ${rc}=    Execute Command
        ...    microshift certs status -o ${format}
        ...    sudo=True    return_stdout=True    return_stderr=True    return_rc=True
        Should Be Equal As Integers    ${rc}    0
        Should Be Empty    ${stderr}
        ${document}=    Yaml Parse    ${stdout}
        Should Not Be Empty    ${document}[items]
        Should Be True    $message in str($document['warnings'])
    END
    ${stdout}    ${stderr}    ${rc}=    Execute Command
    ...    microshift certs status
    ...    sudo=True    return_stdout=True    return_stderr=True    return_rc=True
    Should Be Equal As Integers    ${rc}    0
    Should Contain    ${stdout}    CERTIFICATE
    Should Contain    ${stderr}    ${message}

Rejected Renewal Warning Has Cleared
    [Documentation]    Successful activation removes rejected files and their persistent warning.
    ${status}=    Certificate Status Document
    FOR    ${warning}    IN    @{status}[warnings]
        Should Not Contain    ${warning}    A pending certificate renewal was rejected
    END
    Command Should Work    test ! -e /var/lib/microshift/.cert-renewal-rejected

Replace Rejected Renewal
    [Documentation]    Leave a failed corruption test with a usable service and no rejected-renewal warning.
    Restart MicroShift
    Renewal Document    serving    json
    Restart MicroShift

Validate Renewal Document
    [Documentation]    Check the versioned contract and inventory-derived selection, without assuming certificate counts.
    [Arguments]    ${result}    ${mode}    ${dry_run}    ${before}
    Should Be Equal    ${result}[apiVersion]    microshift.openshift.io/v1alpha1
    Should Be Equal    ${result}[kind]    CertificateRenewalResult
    Should Be Equal    ${result}[mode]    ${mode}
    Should Be Equal    ${result}[dryRun]    ${dry_run}
    Should Be True    $result['status'] == ('validated' if $dry_run else 'pending')
    Validate Renewal Items    ${result}    ${mode}    ${dry_run}    ${before}
    Should Be Equal    ${result}[impact][serviceRestartRequired]    ${True}
    Should Be True    $result['impact']['kubeconfigRedistributionRequired'] == ($mode == 'ca')
    Should Be Equal    ${result}[impact][applicationReloadMayBeRequired]    ${True}
    Should Not Be Empty    ${result}[warnings]

Validate Renewal Items
    [Documentation]    Check exact inventory selection, deterministic ordering, and per-certificate state.
    [Arguments]    ${result}    ${mode}    ${dry_run}    ${before}
    ${identities}=    Evaluate    [(i['service'], i['name'], i['role']) for i in $result['items']]
    VAR    &{namespace}=    mode=${mode}
    ${expected}=    Evaluate
    ...    sorted((i['service'], i['name'], i['role']) for i in $before['items'] if mode == 'ca' or i['role'] != 'ca')
    ...    namespace=${namespace}
    Should Be Equal    ${identities}    ${expected}
    Should Not Be Empty    ${result}[items]
    FOR    ${item}    IN    @{result}[items]
        Should Be True    $item['changed'] is not $dry_run
        Should Match Regexp    ${item}[newNotAfter]    ^[0-9]{4}-[0-9]{2}-[0-9]{2}T
        Dictionary Should Contain Key    ${item}    parentCA
    END

Renewal Matches Current Status
    [Documentation]    Committed dates must match the certificates subsequently read by status.
    [Arguments]    ${result}
    ${status}=    Certificate Status Document
    ${expiries}=    Evaluate    {(i['service'], i['name']): i['notAfter'] for i in $status['items']}
    FOR    ${item}    IN    @{result}[items]
        Should Be True    $expiries[($item['service'], $item['name'])] == $item['newNotAfter']
    END

CSR Signer Serial Has Advanced
    [Documentation]    CA renewal must continue the parent's issuance counter instead of resetting it.
    [Arguments]    ${serial_before}
    ${serial_after}=    Command Should Work    openssl x509 -in ${KUBELET_SIGNER_DIR}/csr-signer/ca.crt -noout -serial
    Should Be True    int($serial_after.split('=')[1], 16) > int($serial_before, 16)

Renewal Activation Has Finished
    [Documentation]    Activation removes the pending generation and releases the operation lock.
    MicroShift Service Is Active
    ${status}=    Certificate Status Document
    Dictionary Should Not Contain Key    ${status}    pendingRenewal
    Command Should Work    test ! -e /var/lib/microshift/.cert-renewal
    Certificate Lock Is Stable
    Command Should Work    flock -n -x ${CERTIFICATE_LOCK} true

Wait For Certificate Consumers
    [Documentation]    Wait for updated pods, not the stale Ready status of the old generation.
    Run With Kubeconfig    oc rollout status daemonset/ovnkube-master -n openshift-ovn-kubernetes --timeout=180s
    Run With Kubeconfig    oc rollout status daemonset/dns-default -n openshift-dns --timeout=180s
    Run With Kubeconfig    oc rollout status deployment/router-default -n openshift-ingress --timeout=180s

Certificate Consumer Pod UIDs
    [Documentation]    Identify current managed pods without including terminating pods from a rollout.
    Wait For Certificate Consumers
    ${ovn}=    Current Pod UIDs    openshift-ovn-kubernetes    app=ovnkube-master
    ${dns}=    Current Pod UIDs    openshift-dns    dns.operator.openshift.io/daemonset-dns=default
    ${router}=    Current Pod UIDs
    ...    openshift-ingress    ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default
    VAR    &{uids}=    ovn=${ovn}    dns=${dns}    router=${router}
    RETURN    ${uids}

Certificate Consumers Have Not Restarted
    [Documentation]    Preparation and ordinary starts must not request certificate-driven pod replacements.
    [Arguments]    ${before}
    ${after}=    Certificate Consumer Pod UIDs
    Should Be Equal    ${before}    ${after}

Certificate Consumers Use Renewed Material
    [Documentation]    Leaf renewal replaces OVN; CA renewal also replaces service-account consumers.
    [Arguments]    ${before}    ${renew_ca}
    ${after}=    Certificate Consumer Pod UIDs
    Should Not Be Equal    ${before}[ovn]    ${after}[ovn]
    IF    ${renew_ca}
        Should Not Be Equal    ${before}[dns]    ${after}[dns]
        Should Not Be Equal    ${before}[router]    ${after}[router]
    ELSE
        Should Be Equal    ${before}[dns]    ${after}[dns]
    END
    Certificate Consumers Can Reach The API

Current Pod UIDs
    [Documentation]    Require at least one non-terminating pod matching the controller selector.
    [Arguments]    ${namespace}    ${selector}
    ${output}=    Run With Kubeconfig    oc get pods -n ${namespace} -l ${selector} -o json
    ${pods}=    Json Parse    ${output}
    ${uids}=    Evaluate
    ...    sorted(p['metadata']['uid'] for p in $pods['items'] if not p['metadata'].get('deletionTimestamp'))
    Should Not Be Empty    ${uids}
    RETURN    ${uids}

Certificate Consumers Can Reach The API
    [Documentation]    Verify DNS and authenticated API Service TLS from a pod after activation.
    Resolve Host From Pod    kubernetes.default.svc.cluster.local
    Wait Until Keyword Succeeds    60s    5s    Router Can Reach The API Service

Router Can Reach The API Service
    [Documentation]    Use the pod's mounted CA and token, never disable TLS verification.
    ${command}=    Catenate    SEPARATOR=${SPACE}
    ...    curl --fail --silent --show-error --max-time 10
    ...    --cacert /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
    ...    --header "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)"
    ...    https://kubernetes.default.svc/api
    ${output}=    Run With Kubeconfig
    ...    oc exec -n openshift-ingress deployment/router-default -c router -- /bin/sh -c '${command}'
    ${document}=    Json Parse    ${output}
    Should Be Equal    ${document}[kind]    APIVersions

Pending Renewal Matches Result
    [Documentation]    Status distinguishes active expiry dates from the prepared replacement dates.
    [Arguments]    ${result}
    ${status}=    Certificate Status Document
    Should Be Equal    ${status}[pendingRenewal][items]    ${result}[items]
    ${active}=    Evaluate    {(i['service'], i['name']): i['notAfter'] for i in $status['items']}
    FOR    ${item}    IN    @{result}[items]
        Should Be True    $active[($item['service'], $item['name'])] == $item['currentNotAfter']
    END

Served Certificate Fingerprints
    [Documentation]    Observe fresh API server, etcd and kubelet TLS handshakes without exposing private keys.
    # s_client may fail without client authentication; x509 must still parse a valid server certificate.
    ${command}=    Catenate    SEPARATOR=${SPACE}
    ...    bash -c 'for port in 6443 2379 10250; do
    ...    timeout 10 openssl s_client -connect 127.0.0.1:$port -servername localhost </dev/null 2>/dev/null
    ...    | openssl x509 -noout -fingerprint -sha256 || exit 1; done'
    ${fingerprints}=    Command Should Work    ${command}
    RETURN    ${fingerprints}

Renewal Has Not Changed Active Material
    [Documentation]    Active files, served TLS identities and API health remain unchanged before restart.
    [Arguments]    ${files_before}    ${served_before}
    ${files_after}=    Certificate Material Digest
    Should Be Equal    ${files_before}    ${files_after}
    FOR    ${attempt}    IN RANGE    3
        ${served_after}=    Served Certificate Fingerprints
        Should Be Equal    ${served_before}    ${served_after}
        Wait For MicroShift
    END

Renewal Error Should Be Reported
    [Documentation]    Failed invocations emit only an Error document on stderr.
    [Arguments]    ${command}    ${format}    ${code}
    ${stdout}    ${stderr}    ${rc}=    Execute Command
    ...    ${command}    sudo=True    return_stdout=True    return_stderr=True    return_rc=True
    Should Not Be Equal As Integers    ${rc}    0
    Should Be Empty    ${stdout}
    IF    $format == 'json'
        ${error}=    Json Parse    ${stderr}
    ELSE
        ${error}=    Yaml Parse    ${stderr}
    END
    Should Be Equal    ${error}[apiVersion]    microshift.openshift.io/v1alpha1
    Should Be Equal    ${error}[kind]    Error
    Should Be Equal    ${error}[code]    ${code}
    Should Not Be Empty    ${error}[message]

Serving Renewal Keeps Identity And The Saved Kubeconfig
    [Documentation]    Serving renewal warns about nothing and the warning is honest:
    ...    a kubeconfig copy saved before activation still connects afterwards, and
    ...    every certificate changed by the activation gets a new private key and
    ...    serial number with unchanged subject and SANs, on keys that remain
    ...    mode 0600 and root-owned.
    ${serving}=    Renewal Document    serving    json
    Should Not Be True    $serving['impact']['kubeconfigRedistributionRequired']
    Should Not Contain    ${serving}[warnings]    ${REDISTRIBUTION_WARNING}
    Restart MicroShift
    Save Certificate Identity Snapshot    ${TC19_SNAPSHOT_DIR}/after-serving
    Snapshots Meet ProdSec Rules
    ...    ${TC19_SNAPSHOT_DIR}/before    ${TC19_SNAPSHOT_DIR}/after-serving    ${False}
    Private Keys Should Be Restricted
    Kubeconfig Should Connect    ${SAVED_KUBECONFIG}

CA Renewal Warns And Retires The Old CA
    [Documentation]    CA renewal demands kubeconfig redistribution in the renewal
    ...    document, in the plain-text warning, and in reality: the saved copy is
    ...    rejected once the new CA is active. Certificates renew with new keys
    ...    and serials while keeping their subject and SANs. Returns the lines
    ...    identifying the pre-renewal CAs for the trust scan that follows.
    ${old_ca_lines}=    CA Certificate Lines
    CA Renewal Must Demand Kubeconfig Redistribution
    Restart MicroShift
    Save Certificate Identity Snapshot    ${TC19_SNAPSHOT_DIR}/after-ca
    Snapshots Meet ProdSec Rules
    ...    ${TC19_SNAPSHOT_DIR}/after-serving    ${TC19_SNAPSHOT_DIR}/after-ca    ${True}
    Private Keys Should Be Restricted
    Kubeconfig Should Connect    ${HOST_KUBECONFIG}
    Kubeconfig Should Not Connect    ${SAVED_KUBECONFIG}
    RETURN    ${old_ca_lines}

CA Renewal Must Demand Kubeconfig Redistribution
    [Documentation]    CA renewal states the kubeconfig impact everywhere it is
    ...    reported: the JSON renewal document sets both impact flags and carries
    ...    the redistribution warning, and the plain-text run prints the same
    ...    warning to stderr with the activation advice on stdout.
    ${ca}=    Renewal Document    ca    json
    Should Be True    $ca['impact']['kubeconfigRedistributionRequired']
    Should Be True    $ca['impact']['serviceRestartRequired']
    Should Contain    ${ca}[warnings]    ${REDISTRIBUTION_WARNING}
    ${stdout}    ${stderr}    ${rc}=    Command Execution    microshift certs renew --ca
    Should Be Equal As Integers    ${rc}    0
    Should Contain    ${stderr}    WARNING: ${REDISTRIBUTION_WARNING}
    Should Contain    ${stdout}    Start or restart microshift.service to activate a pending renewal.

Cleanup Renewal Test Fixtures
    [Documentation]    Remove the saved kubeconfig copy, the identity snapshots,
    ...    the old-CA pattern file, and the uploaded CLI helper. Each removal
    ...    is best effort so a broken teardown cannot mask the test result.
    ...    On failure the service is also restarted: an unconsumed pending
    ...    renewal would activate inside a later randomized test and corrupt
    ...    its certificate-digest assertions.
    Run Keyword And Ignore Error    Command Should Work    rm -f ${SAVED_KUBECONFIG} ${OLD_CA_PATTERNS}
    Run Keyword And Ignore Error    Command Should Work    rm -rf ${TC19_SNAPSHOT_DIR}
    Run Keyword And Ignore Error    Delete Remote Script
    Run Keyword If Test Failed    Restart MicroShift

Kubeconfig Should Connect
    [Documentation]    The kubeconfig file at the given host path can reach the API server.
    [Arguments]    ${path}
    Wait Until Keyword Succeeds    10x    6s
    ...    Command Should Work    oc --kubeconfig ${path} get --raw /livez

Kubeconfig Should Not Connect
    [Documentation]    The kubeconfig file at the given host path is rejected during TLS verification.
    [Arguments]    ${path}
    ${stdout}    ${stderr}    ${rc}=    Command Execution    oc --kubeconfig ${path} get --raw /livez
    Should Not Be Equal As Integers    ${rc}    0
    Should Contain    ${stderr}    certificate signed by unknown authority

Save Certificate Identity Snapshot
    [Documentation]    Write each certificate file's fingerprint, public key hash, serial number,
    ...    subject, and SANs to a file on the host, for later comparison by
    ...    Snapshots Meet ProdSec Rules. The data never returns
    ...    to Robot: certificate subjects and SANs must not end up in test logs.
    ...    CA bundle files are skipped because they hold several certificates.
    ...    The producer runs as root on the host via the CertRenew library.
    [Arguments]    ${path}
    Save Identity Snapshot    ${path}

Snapshots Meet ProdSec Rules
    [Documentation]    Compare two snapshots taken by Save Certificate Identity Snapshot:
    ...    every certificate that changed has a new key and serial number and keeps
    ...    its subject and SANs, CA renewal changes at least one CA certificate, and
    ...    serving renewal changes none. The comparison runs on the host (the
    ...    snapshots are root-owned) so that identity data stays out of Robot
    ...    logs; on failure only the violating certificate paths are printed.
    [Arguments]    ${before}    ${after}    ${ca_renewal}
    ${violations}=    Compare Identity Snapshots    ${before}    ${after}    ${ca_renewal}
    Should Be Empty    ${violations}    msg=${violations}

Private Keys Should Be Restricted
    [Documentation]    Every private key under the certificate directory is mode 0600 or stricter
    ...    and owned by root.
    ${loose}=    Command Should Work
    ...    find /var/lib/microshift/certs -type f -name '*.key' \\( -perm /177 -o ! -user root \\) -print
    Should Be Empty    ${loose}    msg=Private keys with a weak mode or owner: ${loose}

CA Certificate Lines
    [Documentation]    Return one line from the middle of each CA certificate file. That line comes
    ...    from the key or signature data, so it identifies the certificate in any other PEM file.
    ${output}=    Command Should Work
    ...    bash -c 'for f in $(find /var/lib/microshift/certs -type f -name ca.crt | sort); do n=$(grep -c . "$f"); sed -n "$((n / 2))p" "$f"; done'
    ${lines}=    Evaluate    [line for line in $output.splitlines() if line]
    Should Not Be Empty    ${lines}
    RETURN    ${lines}

Old CA Certificates Should Not Be Trusted
    [Documentation]    No certificate file or Secret still contains an old CA certificate.
    ...    Excluded because they retain a still-unexpired old CA by design: the
    ...    service-ca controller's openshift-service-ca.crt bundles, kube-system's
    ...    extension-apiserver-authentication (both verified 2026-11-24), and
    ...    service-ca managed serving-cert Secrets — the upstream controller
    ...    reissues those on its own rotation schedule, not at CA activation
    ...    (observed 2026-12-11 in CI: the dns-default metrics and lvms
    ...    metrics/webhook Secrets kept the pre-renewal CA after activation).
    [Arguments]    ${old_ca_lines}
    ${joined}=    Catenate    @{old_ca_lines}
    Command Should Work    bash -c 'printf "%s\\n" ${joined} > ${OLD_CA_PATTERNS}'
    ${stdout}    ${stderr}    ${rc}=    Command Execution
    ...    grep -rlF -f ${OLD_CA_PATTERNS} /var/lib/microshift/certs
    Should Be Equal As Integers    ${rc}    1    msg=Old CA certificate still present in: ${stdout} ${stderr}
    # Scan the objects on the host and return only the names that contain an
    # old CA: piping the full `oc get` output back would put every Secret's
    # contents into the Robot log. The scan lives in
    # test/resources/CertRenew.py; the grace-ConfigMap exclusions are
    # documented there.
    ${hits}=    Scan Old CA Trust    ${OLD_CA_PATTERNS}    ${HOST_KUBECONFIG}
    Should Be Empty    ${hits}    msg=Old CA certificate still present in: ${hits}
