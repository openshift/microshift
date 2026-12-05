*** Settings ***
Documentation       MicroShift optional web console tests

Resource            ../../resources/common.resource
Resource            ../../resources/microshift-process.resource
Resource            ../../resources/oc.resource
Resource            ../../resources/optional-config.resource

Suite Setup         Setup
Suite Teardown      Teardown

Test Tags           optional    console


*** Variables ***
${CONSOLE_NS}           openshift-console
${CONSOLE_DEPLOY}       console
${CONSOLE_ROUTE}        console
${CONSOLE_AUTH_SEC}     console-auth
${CONSOLE_TLS_SEC}      console-tls
# Client-side route of the console "Pods" page (all namespaces).
${CONSOLE_PODS_PAGE}    /k8s/all-namespaces/core~v1~Pod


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
    ${host}=    Get Console Route Host
    ${node_ip}=    Get Node Internal IP

    ${termination}=    Run With Kubeconfig
    ...    oc get route ${CONSOLE_ROUTE} -n ${CONSOLE_NS} -o jsonpath='{.spec.tls.termination}'
    Should Be Equal    ${termination}    reencrypt

    ${password}=    Get Console Password
    ${unauth_code}=    Console HTTPS Status    ${host}    ${node_ip}    /
    Should Be Equal    ${unauth_code}    401

    ${wrong_code}=    Console HTTPS Status    ${host}    ${node_ip}    /    admin:wrong-password
    Should Be Equal    ${wrong_code}    401

    ${root_code}=    Console HTTPS Status    ${host}    ${node_ip}    /    admin:${password}
    Should Be Equal    ${root_code}    200

    ${api_code}=    Console HTTPS Status    ${host}    ${node_ip}    /api/kubernetes/api/v1/nodes    admin:${password}
    Should Be Equal    ${api_code}    200

Verify Console Lists Pods
    [Documentation]    Validate the console Pods page: the SPA route is served over HTTPS and
    ...    the console Kubernetes API proxy returns the pod list the page renders.
    ...    The page is client-side rendered, so the data the UI lists comes from
    ...    /api/kubernetes/api/v1/pods through the console proxy.
    ${host}=    Get Console Route Host
    ${node_ip}=    Get Node Internal IP
    ${password}=    Get Console Password
    ${console_pod}=    Get Console Pod Name

    ${spa}=    Console HTTPS Get    ${host}    ${node_ip}    ${CONSOLE_PODS_PAGE}    admin:${password}
    Should Contain    ${spa}    <div id="app">

    ${names}=    Console Pod Names    ${host}    ${node_ip}    admin:${password}
    @{pod_list}=    Split To Lines    ${names}
    Should Not Be Empty    ${pod_list}
    Should Contain    ${pod_list}    ${console_pod}

Verify Console Credentials Persist Across Pod Restart
    [Documentation]    Verify init-auth preserves Secret/console-auth across pod recreation
    ${password_before}=    Get Console Password
    Run With Kubeconfig    oc delete pod -n ${CONSOLE_NS} -l app.kubernetes.io/name=console
    Oc Wait    -n ${CONSOLE_NS} deployment/${CONSOLE_DEPLOY}    --for=condition=Available --timeout=180s

    ${password_after}=    Get Console Password
    Should Be Equal    ${password_before}    ${password_after}

    ${host}=    Get Console Route Host
    ${node_ip}=    Get Node Internal IP
    ${root_code}=    Console HTTPS Status    ${host}    ${node_ip}    /    admin:${password_after}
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

Get Console Route Host
    [Documentation]    Return the host of the console Route
    ${host}=    Run With Kubeconfig
    ...    oc get route ${CONSOLE_ROUTE} -n ${CONSOLE_NS} -o jsonpath='{.spec.host}'
    RETURN    ${host}

Get Node Internal IP
    [Documentation]    Return the node InternalIP address the ingress router listens on
    ${ip}=    Run With Kubeconfig
    ...    oc get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'
    RETURN    ${ip}

Get Console Pod Name
    [Documentation]    Return the name of the running console pod
    ${name}=    Run With Kubeconfig
    ...    oc get pods -n ${CONSOLE_NS} -l app.kubernetes.io/name=console -o jsonpath='{.items[0].metadata.name}'
    RETURN    ${name}

Console HTTPS Get
    [Documentation]    GET a console Route path over HTTPS and return the response body
    [Arguments]    ${host}    ${node_ip}    ${path}    ${credentials}=${EMPTY}
    IF    '${credentials}' == '${EMPTY}'
        ${out}=    Execute Command
        ...    curl -ksS --resolve '${host}:443:${node_ip}' 'https://${host}${path}'
    ELSE
        ${out}=    Execute Command
        ...    curl -ksS -u '${credentials}' --resolve '${host}:443:${node_ip}' 'https://${host}${path}'
    END
    RETURN    ${out}

Console HTTPS Status
    [Documentation]    GET a console Route path over HTTPS and return the HTTP status code
    [Arguments]    ${host}    ${node_ip}    ${path}    ${credentials}=${EMPTY}
    IF    '${credentials}' == '${EMPTY}'
        ${out}=    Execute Command
        ...    curl -ksS -o /dev/null -D - --resolve '${host}:443:${node_ip}' 'https://${host}${path}' | awk 'NR==1{print $2}'
    ELSE
        ${out}=    Execute Command
        ...    curl -ksS -o /dev/null -D - -u '${credentials}' --resolve '${host}:443:${node_ip}' 'https://${host}${path}' | awk 'NR==1{print $2}'
    END
    RETURN    ${out}

Console Pod Names
    [Documentation]    Return the pod names served by the console Kubernetes API proxy,
    ...    i.e. the data the console Pods page lists.
    [Arguments]    ${host}    ${node_ip}    ${credentials}
    ${names}=    Execute Command
    ...    curl -ksS -u '${credentials}' --resolve '${host}:443:${node_ip}' 'https://${host}/api/kubernetes/api/v1/pods' | jq -r '.items[].metadata.name'
    RETURN    ${names}
