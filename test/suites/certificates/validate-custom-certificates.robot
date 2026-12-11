*** Settings ***
Documentation       Tests custom certificates functionality

Resource            ../../resources/microshift-config.resource
Resource            ../../resources/microshift-process.resource
Resource            ../../resources/openssl.resource
Resource            ../../resources/hosts.resource
Library             ../../resources/journalctl.py

Suite Setup         Setup
Suite Teardown      Teardown

Test Tags           restart    slow


*** Variables ***
${CSR_CONFIG}           ./assets/custom-certs/csr.conf.template
${CSR_NOSAN_CONFIG}     ./assets/custom-certs/csr-no-san.conf.template
${MASTER_IP}            1.1.1.1
${TMPDIR}               ${EMPTY}
${RHL_CA_PATH}          ${EMPTY}


*** Test Cases ***
Test Missing File
    [Documentation]    Missing certificate files should be ignored with a warning
    [Setup]    Setup Test
    ${cursor}=    Get Journal Cursor
    VAR    ${CURSOR}=    ${cursor}    scope=SUITE
    Configure Named Certificates    ${TMPDIR}/server.crt    ${TMPDIR}/server.key
    Restart MicroShift
    Pattern Should Appear In Log Output    ${CURSOR}    unparsable certificates are ignored
    Setup Kubeconfig
    MicroShift Is Live

Test Expired Cert
    [Documentation]    Expired certificate files should be accepted but fail secure connection
    [Setup]    Setup Test
    # Generate CSR Config
    Create Keys
    ${hostname}=    Generate Random HostName
    Create Cert    TestCN    ${hostname}    5.5.5.5    0
    Upload Certificates
    Configure Named Certificates    ${TMPDIR}/server.crt    ${TMPDIR}/server.key
    Restart MicroShift
    Add Entry To Local Hosts    ${USHIFT_HOST}    ${hostname}
    Setup Custom Kubeconfig    ${hostname}
    OC Should Fail To Connect With Expired Cert
    [Teardown]    Remove Entry From Local Hosts    ${hostname}

Test Local Cert
    [Documentation]    localhost certs should be ignored with a warning
    [Setup]    Setup Test
    ${cursor}=    Get Journal Cursor
    VAR    ${CURSOR}=    ${cursor}    scope=SUITE
    Create Keys
    Create Cert    TestCN    localhost
    Upload Certificates
    Configure Named Certificates    ${TMPDIR}/server.crt    ${TMPDIR}/server.key
    Restart MicroShift
    Pattern Should Appear In Log Output    ${CURSOR}    is not allowed - ignoring
    Setup Kubeconfig
    MicroShift Is Live

Test SAN Cert
    [Documentation]    Create regular SNI certificate
    [Setup]    Setup Test
    Create Keys
    ${hostname}=    Generate Random HostName
    Create Cert    TestCN    ${hostname}
    Upload Certificates
    Configure Named Certificates    ${TMPDIR}/server.crt    ${TMPDIR}/server.key    test
    Restart MicroShift
    Add Entry To Local Hosts    ${USHIFT_HOST}    ${hostname}
    Setup Custom Kubeconfig    ${hostname}
    OC Should Fail To Connect With Unknown CA
    MicroShift Is Live With Custom CA    ${TMPDIR}/ca.crt
    [Teardown]    Remove Entry From Local Hosts    ${hostname}

Test Wildcard Only Cert
    [Documentation]    Create WildCard only certificate
    [Setup]    Setup Test
    Create Keys
    ${hostname}=    Generate Random HostName
    Create Cert    TestCN    *.api.com
    Upload Certificates
    Configure Named Certificates    ${TMPDIR}/server.crt    ${TMPDIR}/server.key
    Restart MicroShift
    Add Entry To Local Hosts    ${USHIFT_HOST}    ${hostname}
    Setup Custom Kubeconfig    TestCN
    Replace Server In Kubeconfig    ${hostname}
    OC Should Fail To Connect With Unknown CA
    MicroShift Is Live With Custom CA    ${TMPDIR}/ca.crt
    [Teardown]    Remove Entry From Local Hosts    ${hostname}

Test Wildcard With Names Cert
    [Documentation]    Create WildCard certificate with additional config name
    [Setup]    Setup Test
    Create Keys
    ${hostname}=    Generate Random HostName
    Create Cert    TestCN    *.api.com
    Upload Certificates
    Configure Named Certificates    ${TMPDIR}/server.crt    ${TMPDIR}/server.key    ${hostname}
    Restart MicroShift
    Add Entry To Local Hosts    ${USHIFT_HOST}    ${hostname}
    Setup Custom Kubeconfig    ${hostname}
    OC Should Fail To Connect With Unknown CA
    MicroShift Is Live With Custom CA    ${TMPDIR}/ca.crt
    [Teardown]    Remove Entry From Local Hosts    ${hostname}

Internal Renewal Leaves Named Certificates Alone
    [Documentation]    Verify that when serving and CA certificates are renewed, a user-supplied
    ...    namedCertificate is not changed on disk (same SHA-256 and modification time) and is
    ...    still served to clients. A second CA renewal right after the first must not cause an
    ...    extra automatic restart: preparing a renewal does not reset the running service's
    ...    rotation deadline, so the only restart must be the one that activates the renewal.
    ...    OCPSTRAT-2899 TC-18
    ...    Fulfills OCPSTRAT-2899 AC #6 (SHOULD, preparation half): renewal does
    ...    not disturb namedCertificates.
    [Tags]    qe    ocpstrat-2899
    [Setup]    Setup Test
    Create Keys
    ${hostname}=    Generate Random HostName
    Create Cert    TestCN    ${hostname}
    Upload Certificates
    Configure Named Certificates    ${TMPDIR}/server.crt    ${TMPDIR}/server.key
    Restart MicroShift
    Add Entry To Local Hosts    ${USHIFT_HOST}    ${hostname}
    Setup Custom Kubeconfig    ${hostname}
    MicroShift Is Live With Custom CA    ${TMPDIR}/ca.crt
    ${before}=    Named Certificate Files State
    # Capture the cursor before the renewals: the assertion must cover stop
    # messages emitted while they run, not only afterwards.
    ${cursor}=    Get Journal Cursor

    FOR    ${mode}    IN    serving    ca
        Renewal Should Not Disturb Named Certificates    ${mode}    ${before}    ${hostname}
    END

    Back To Back CA Renewals Do Not Restart Themselves    ${before}    ${hostname}

    No Rotation Restart During Observation Window    ${cursor}
    [Teardown]    Run Keywords
    ...    Remove Entry From Local Hosts    ${hostname}
    ...    AND    Remove Drop In MicroShift Config    10-subjectAltNames
    ...    AND    Restart MicroShift


*** Keywords ***
Back To Back CA Renewals Do Not Restart Themselves
    [Documentation]    The documented back-to-back case: prepare two CA renewals with no
    ...    activation restart between them, so the second is prepared while the
    ...    first is still pending. Preparing a renewal must not reset the running
    ...    service's rotation deadline, so one activation restart at the end must
    ...    be the only one.
    [Arguments]    ${before}    ${hostname}
    ${restarts_before}=    Get Systemd Setting    microshift.service    NRestarts
    Command Should Work    microshift certs renew --ca -o json
    Command Should Work    microshift certs renew --ca -o json
    ${restarts}=    Get Systemd Setting    microshift.service    NRestarts
    Should Be Equal As Integers    ${restarts}    ${restarts_before}
    ...    msg=Preparing a pending renewal restarted MicroShift
    Restart MicroShift
    ${after}=    Named Certificate Files State
    Should Be Equal    ${before}    ${after}
    ...    msg=namedCertificate files changed after back-to-back CA renewals
    Setup Custom Kubeconfig    ${hostname}
    MicroShift Is Live With Custom CA    ${TMPDIR}/ca.crt

No Rotation Restart During Observation Window
    [Documentation]    Wait out an explicit observation window and verify that neither the
    ...    rotation message nor an automatic restart appeared in it. The journal
    ...    keyword returns immediately when no match is found, so the window must
    ...    be an explicit wait; and a crash-and-systemd-restart during it would
    ...    never emit the rotation message, so the restart counter is checked
    ...    once more after the wait (the in-loop reads predate it).
    [Arguments]    ${cursor}
    Sleep    60s
    Pattern Should Not Appear In Log Output
    ...    ${cursor}    Stopping services for certificate rotation    retries=6    wait=10
    ${restarts}=    Get Systemd Setting    microshift.service    NRestarts
    Should Be Equal As Integers    ${restarts}    0
    ...    msg=MicroShift restarted during the observation window

Renewal Should Not Disturb Named Certificates
    [Documentation]    Run one renewal in the given mode and verify it neither changes the
    ...    namedCertificate files nor restarts MicroShift by itself. The restart counter
    ...    must be read before the manual restart: Restart MicroShift runs
    ...    `systemctl reset-failed`, which would erase an automatic restart that
    ...    happened during the renewal.
    [Arguments]    ${mode}    ${before}    ${hostname}
    Command Should Work    microshift certs renew --${mode} -o json
    ${restarts}=    Get Systemd Setting    microshift.service    NRestarts
    Should Be Equal As Integers    ${restarts}    0
    ...    msg=MicroShift restarted by itself after ${mode} renewal
    Restart MicroShift
    ${after}=    Named Certificate Files State
    Should Be Equal    ${before}    ${after}    msg=namedCertificate files changed after ${mode} renewal
    Setup Custom Kubeconfig    ${hostname}
    MicroShift Is Live With Custom CA    ${TMPDIR}/ca.crt

Setup
    [Documentation]    Set up all of the tests in this suite
    Check Required Env Variables
    Login MicroShift Host
    Setup Kubeconfig

Setup Test
    [Documentation]    Test suite setup
    ${tmp}=    Create Random Temp Directory
    VAR    ${TMPDIR}=    ${tmp}    scope=GLOBAL

Teardown
    [Documentation]    Test suite teardown
    Remove Drop In MicroShift Config    10-subjectAltNames
    Remove Kubeconfig
    Logout MicroShift Host

Create Keys
    [Documentation]    Create a certificate CA
    Openssl    genrsa -out ${TMPDIR}/ca.key 2048
    Openssl    genrsa -out ${TMPDIR}/server.key 2048
    Openssl    req -x509 -new -nodes -key ${TMPDIR}/ca.key -subj "/CN\=${MASTER_IP}"
    ...    -days 10000 -out ${TMPDIR}/ca.crt

Create Cert
    [Documentation]    Create a certificate
    [Arguments]    ${cert_cn}    ${cert_san_dns}=${EMPTY}    ${cert_san_ip}=${EMPTY}    ${expiry_days}=1000
    VAR    ${CERT_CN}=    ${cert_cn}    scope=GLOBAL
    IF    "${cert_san_dns}"!="${EMPTY}"
        VAR    ${CERT_SAN_DNS}=    DNS.1 = ${cert_san_dns}    scope=GLOBAL
    ELSE
        VAR    ${CERT_SAN_DNS}=    ${EMPTY}    scope=GLOBAL
    END

    IF    "${cert_san_ip}"!="${EMPTY}"
        VAR    ${CERT_SAN_IP}=    IP.1 = ${cert_san_ip}    scope=GLOBAL
    ELSE
        VAR    ${CERT_SAN_IP}=    ${EMPTY}    scope=GLOBAL
    END
    Generate CSR Config    ${CSR_CONFIG}    ${TMPDIR}/csr.conf
    Openssl    req -new -key ${TMPDIR}/server.key -out ${TMPDIR}/server.csr -config ${TMPDIR}/csr.conf
    Openssl    x509 -req -in ${TMPDIR}/server.csr -CA ${TMPDIR}/ca.crt -CAkey ${TMPDIR}/ca.key -CAcreateserial
    ...    -out ${TMPDIR}/server.crt -days ${expiry_days} -extensions v3_ext -extfile ${TMPDIR}/csr.conf -sha256

Upload Certificates
    [Documentation]    Upload certificates to remote host
    Put Directory    ${TMPDIR}    ${TMPDIR}

Configure Named Certificates
    [Documentation]    Replace namedCertificates entries in the configuration file.
    [Arguments]    ${cert_path}    ${key_path}    ${sni}=${EMPTY}

    ${subject_alt_names}=    CATENATE    SEPARATOR=\n
    ...    apiServer:
    ...    \ \ subjectAltNames:
    ...    \ \ -\ ${USHIFT_HOST}
    ...    \ \ namedCertificates:
    ...    \ \ - certPath:\ ${cert_path}
    ...    \ \ \ \ keyPath:\ ${key_path}

    IF    "${sni}"!="${EMPTY}"
        ${subject_alt_names}=    CATENATE    SEPARATOR=\n    ${subject_alt_names}
        ...    \ \ \ \ names:
        ...    \ \ \ \ - ${sni}
    END
    Drop In MicroShift Config    ${subject_alt_names}    10-subjectAltNames

Replace Server In Kubeconfig
    [Documentation]    replace the server part of kubeconfig
    [Arguments]    ${fqdn}
    ${result}=    Run Process    sudo sed -i "s|server:.*|server: https:\/\/${fqdn}:6443|" ${KUBECONFIG}    shell=True
    Should Be Equal As Integers    ${result.rc}    0

OC Should Fail To Connect With Unknown CA
    [Documentation]    Check the /livez endpoint
    ${stdout}=    Run With Kubeconfig    oc get --raw='/livez'    allow_fail=True
    Should Contain    ${stdout}    certificate signed by unknown authority    strip_spaces=True

OC Should Fail To Connect With Expired Cert
    [Documentation]    Check the /livez endpoint
    ${stdout}=    Run With Kubeconfig    oc get --raw='/livez'    allow_fail=True
    Should Contain    ${stdout}    certificate has expired or is not yet valid    strip_spaces=True

MicroShift Is Live With Custom CA
    [Documentation]    Check the /livez endpoint with Custom CA
    [Arguments]    ${ca_path}
    MicroShift Is Live    --certificate-authority ${ca_path}

Named Certificate Files State
    [Documentation]    Return the SHA-256 and modification time of the namedCertificate files on the host.
    ${hashes}=    Command Should Work    sha256sum ${TMPDIR}/server.crt ${TMPDIR}/server.key
    ${mtimes}=    Command Should Work    stat -c '%Y %n' ${TMPDIR}/server.crt ${TMPDIR}/server.key
    RETURN    ${hashes}\n${mtimes}
