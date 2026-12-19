*** Settings ***
Documentation       DNS resource configuration tests

Resource            ../../resources/common.resource
Resource            ../../resources/oc.resource
Resource            ../../resources/microshift-config.resource
Resource            ../../resources/microshift-process.resource

Suite Setup         Setup
Suite Teardown      Teardown

Test Tags           slow    restart


*** Variables ***
${DNS_DROPIN}               10-dns-resources
${DNS_CUSTOM_RESOURCES}     SEPARATOR=\n
...                         ---
...                         dns:
...                         \ \ resources:
...                         \ \ \ requests:
...                         \ \ \ \ cpu: "100m"
...                         \ \ \ \ memory: "150Mi"
...                         \ \ \ limits:
...                         \ \ \ \ cpu: "200m"
...                         \ \ \ \ memory: "256Mi"


*** Test Cases ***
DNS Resolution After Resource Change
    [Documentation]    Verify CoreDNS resolves cluster-local services after resource change
    [Setup]    Apply DNS Resource Config    ${DNS_CUSTOM_RESOURCES}
    DNS Should Resolve    kubernetes.default.svc.cluster.local
    [Teardown]    Remove DNS Resource Config


*** Keywords ***
Setup
    [Documentation]    Test suite setup
    Check Required Env Variables
    Login MicroShift Host
    Setup Kubeconfig

Teardown
    [Documentation]    Restart MicroShift to restore clean state after the last test
    ...    (per-test teardowns skip the restart), then clean up.
    Remove Drop In MicroShift Config    ${DNS_DROPIN}
    Restart MicroShift
    Remove Kubeconfig
    Logout MicroShift Host

Apply DNS Resource Config
    [Documentation]    Remove any existing drop-in, apply a new DNS resource config and restart MicroShift
    [Arguments]    ${config}
    Remove Drop In MicroShift Config    ${DNS_DROPIN}
    Drop In MicroShift Config    ${config}    ${DNS_DROPIN}
    Restart MicroShift

DNS Should Resolve
    [Documentation]    Wait for CoreDNS to resolve the given hostname
    [Arguments]    ${hostname}
    Wait Until Keyword Succeeds    10x    5s
    ...    DNS Lookup Should Succeed    ${hostname}

DNS Lookup Should Succeed
    [Documentation]    Assert that CoreDNS resolves the given hostname
    [Arguments]    ${hostname}
    ${output}=    Oc Exec    router-default    nslookup ${hostname}
    ...    openshift-ingress    deployment
    Should Contain    ${output}    ${hostname}

Remove DNS Resource Config
    [Documentation]    Remove the DNS resource drop-in config without restarting.
    ...    The next test's setup will restart MicroShift.
    Remove Drop In MicroShift Config    ${DNS_DROPIN}
