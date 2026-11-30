*** Settings ***
Documentation     MicroShift optional web console tests

Resource          ../../resources/common.resource
Resource          ../../resources/microshift-process.resource
Resource          ../../resources/oc.resource
Resource          ../../resources/optional-config.resource

Suite Setup       Setup
Suite Teardown    Teardown

Test Tags         optional    console


*** Variables ***
${CONSOLE_NS}          openshift-console
${CONSOLE_DEPLOY}      console
${CONSOLE_ROUTE}       console
${CONSOLE_AUTH_SEC}    console-auth
${CONSOLE_TLS_SEC}     console-tls


*** Test Cases ***
Verify Console Workload And Security
    [Documentation]    Verify console deployment, secrets, restricted-v2 SCC, and healthcheck
    Oc Wait    -n ${CONSOLE_NS} deployment/${CONSOLE_DEPLOY}    --for=condition=Available --timeout=300s
    ${ready_replicas}=    Run With Kubeconfig
    ...    oc get deployment ${CONSOLE_DEPLOY} -n ${CONSOLE_NS} -o jsonpath='{.status.readyReplicas}'
    Should Be Equal As Integers    ${ready_replicas}    1

    ${scc}=    Run With Kubeconfig
    ...    oc get pod -n ${CONSOLE_NS} -l app.kubernetes.io/name=console -o jsonpath='{.items[0].metadata.annotations.openshift\\.io/scc}'
    Should Be Equal    ${scc}    restricted-v2

    ${tls_type}=    Run With Kubeconfig
    ...    oc get secret ${CONSOLE_TLS_SEC} -n ${CONSOLE_NS} -o jsonpath='{.type}'
    Should Be Equal    ${tls_type}    kubernetes.io/tls

    ${password}=    Get Console Password
    Should Not Be Empty    ${password}

    Command Should Work    sudo microshift healthcheck

Verify Console Route And Authentication
    [Documentation]    Verify reencrypt Route enforces Basic Auth and proxies Kubernetes API
    ${host}=    Run With Kubeconfig
    ...    oc get route ${CONSOLE_ROUTE} -n ${CONSOLE_NS} -o jsonpath='{.spec.host}'
    Should Not Be Empty    ${host}

    ${termination}=    Run With Kubeconfig
    ...    oc get route ${CONSOLE_ROUTE} -n ${CONSOLE_NS} -o jsonpath='{.spec.tls.termination}'
    Should Be Equal    ${termination}    reencrypt

    ${password}=    Get Console Password
    ${unauth_code}=    Console Curl Status    ${host}    /
    Should Be Equal    ${unauth_code}    401

    ${wrong_code}=    Console Curl Status    ${host}    /    admin:wrong-password
    Should Be Equal    ${wrong_code}    401

    ${root_code}=    Console Curl Status    ${host}    /    admin:${password}
    Should Be Equal    ${root_code}    200

    ${api_code}=    Console Curl Status    ${host}    /api/kubernetes/api/v1/nodes    admin:${password}
    Should Be Equal    ${api_code}    200

Verify Console Credentials Persist Across Pod Restart
    [Documentation]    Verify init-auth preserves Secret/console-auth across pod recreation
    ${password_before}=    Get Console Password
    Run With Kubeconfig    oc delete pod -n ${CONSOLE_NS} -l app.kubernetes.io/name=console
    Oc Wait    -n ${CONSOLE_NS} deployment/${CONSOLE_DEPLOY}    --for=condition=Available --timeout=180s

    ${password_after}=    Get Console Password
    Should Be Equal    ${password_before}    ${password_after}

    ${host}=    Run With Kubeconfig
    ...    oc get route ${CONSOLE_ROUTE} -n ${CONSOLE_NS} -o jsonpath='{.spec.host}'
    ${root_code}=    Console Curl Status    ${host}    /    admin:${password_after}
    Should Be Equal    ${root_code}    200


*** Keywords ***
Setup
    [Documentation]    Setup console suite with only its required optional workload
    Setup Suite
    Setup MicroShift With Optionals    090-microshift-console

Teardown
    [Documentation]    Restore config and teardown suite
    Teardown MicroShift With Optionals
    Teardown Suite

Get Console Password
    [Documentation]    Retrieve the decoded Basic Auth password from Secret/console-auth
    ${pw}=    Run With Kubeconfig
    ...    oc get secret ${CONSOLE_AUTH_SEC} -n ${CONSOLE_NS} -o jsonpath='{.data.password}' | base64 -d
    RETURN    ${pw}

Console Curl Status
    [Documentation]    Perform an HTTPS request to the console Route via loopback and return HTTP status code
    [Arguments]    ${host}    ${path}    ${credentials}=${EMPTY}
    VAR    ${auth_arg}=    ${EMPTY}
    IF    '${credentials}' != '${EMPTY}'
        VAR    ${auth_arg}=    -u '${credentials}'
    END
    ${code}=    Execute Command
    ...    curl -ksS ${auth_arg} --resolve '${host}:443:127.0.0.1' -o /dev/null -w '%{http_code}' 'https://${host}${path}'
    RETURN    ${code}
