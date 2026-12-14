*** Settings ***
Documentation       Verify that each optional metrics exporter is running
...                 and producing metrics.

Resource            ../../resources/common.resource
Resource            ../../resources/kubeconfig.resource
Resource            ../../resources/microshift-host.resource
Resource            ../../resources/oc.resource
Resource            ../../resources/optional-config.resource
Resource            ../../resources/microshift-process.resource

Suite Setup         Setup
Suite Teardown      Teardown


*** Variables ***
${METRICS_NS}           openshift-monitoring
${CLIENT_CERT}          /tmp/metrics-test-client.crt
${CLIENT_KEY}           /tmp/metrics-test-client.key
${SERVICE_CA}           /tmp/metrics-test-service-ca.crt
${RESTART_ATTEMPTS}     3


*** Test Cases ***
Kube State Metrics Deployment Is Running
    [Documentation]    The kube-state-metrics deployment should be available.
    Named Deployment Should Be Available    kube-state-metrics    ns=${METRICS_NS}

Kube State Metrics Main Metrics Are Exported
    [Documentation]    The main metrics port (8443) should return kube_node_info.
    Wait Until Keyword Succeeds    60s    5s
    ...    Metrics Endpoint Should Contain    8443    kube_node_info

Kube State Metrics Self Metrics Are Exported
    [Documentation]    The self/telemetry port (9443) should return process_* metrics.
    Wait Until Keyword Succeeds    60s    5s
    ...    Metrics Endpoint Should Contain    9443    process_cpu_seconds_total

Node Exporter DaemonSet Is Running
    [Documentation]    The node-exporter daemonset should be available.
    Named Daemonset Should Be Available    node-exporter    ns=${METRICS_NS}

Node Exporter Metrics Are Exported
    [Documentation]    Port 9100 on localhost should return node_cpu_seconds_total.
    Wait Until Keyword Succeeds    60s    5s
    ...    Node Exporter Should Contain    node_cpu_seconds_total

Metrics Server Deployment Is Running
    [Documentation]    The metrics-server deployment should be available.
    Named Deployment Should Be Available    metrics-server    ns=${METRICS_NS}

Metrics Server API Is Available
    [Documentation]    The v1beta1.metrics.k8s.io APIService should report Available.
    Oc Wait    apiservice v1beta1.metrics.k8s.io    --for=condition=Available --timeout\=120s

Metrics Server Reports Node Metrics
    [Documentation]    oc adm top nodes should return resource usage data.
    Wait Until Keyword Succeeds    2m    5s
    ...    Metrics Server Should Report Node Metrics

Metrics Server Recovers After Restart Storm
    [Documentation]    Service-ca must recreate the deleted metrics-server serving Secret
    ...    after MicroShift is interrupted repeatedly during startup. The retry ceiling
    ...    makes the pre-fix failure deterministic without creating a certificate here.
    ${old_uid}=    Simulate Metrics Server Serving Certificate Retry Ceiling
    FOR    ${attempt}    IN RANGE    ${RESTART_ATTEMPTS}
        Stop MicroShift
        Start MicroShift Without Waiting For Systemd Readiness
        Sleep    1s
        Restart MicroShift
    END
    Wait Until Keyword Succeeds    5m    5s
    ...    Metrics Server Serving Certificate Secret Should Be Recreated    ${old_uid}
    Named Deployment Should Be Available    metrics-server    ns=${METRICS_NS}
    Metrics Server API Should Be Available
    [Teardown]    Clear Metrics Server Serving Certificate Failure State


*** Keywords ***
Setup
    [Documentation]    Login, setup kubeconfig, enable metrics optionals, and extract client certs for mTLS.
    Setup Suite
    Setup MicroShift With Optionals
    ...    080-microshift-metrics-server
    ...    081-microshift-kube-state-metrics
    ...    082-microshift-node-exporter
    Extract Metrics Client Certs

Teardown
    [Documentation]    Remove temporary client certs, restore config, and tear down suite.
    Cleanup Metrics Client Certs
    Teardown MicroShift With Optionals
    Teardown Suite

Extract Metrics Client Certs
    [Documentation]    Extract the admin kubeconfig client cert and key to temp files
    ...    on the remote host. These are signed by the admin-kubeconfig-signer CA,
    ...    which the kube-rbac-proxy sidecars trust via the metrics-client-ca ConfigMap.
    ...    Uses SSH (Command Should Work) because the cert files must exist on the
    ...    remote host where curl runs, not locally.
    Command Should Work
    ...    oc config view --kubeconfig=/var/lib/microshift/resources/kubeadmin/kubeconfig --raw -o jsonpath\='{.users[0].user.client-certificate-data}' | base64 -d > ${CLIENT_CERT}
    Command Should Work
    ...    oc config view --kubeconfig=/var/lib/microshift/resources/kubeadmin/kubeconfig --raw -o jsonpath\='{.users[0].user.client-key-data}' | base64 -d > ${CLIENT_KEY}
    Command Should Work
    ...    oc get configmap signing-cabundle -n openshift-service-ca --kubeconfig\=/var/lib/microshift/resources/kubeadmin/kubeconfig -o jsonpath\='{.data.ca-bundle\\.crt}' > ${SERVICE_CA}

Cleanup Metrics Client Certs
    [Documentation]    Remove temporary client cert files from the remote host.
    Command Should Work    rm -f ${CLIENT_CERT} ${CLIENT_KEY} ${SERVICE_CA}

Simulate Metrics Server Serving Certificate Retry Ceiling
    [Documentation]    Put service-ca in its documented retry-ceiling state: the serving
    ...    Secret is deleted and the controller's failure bookkeeping is recorded.
    ...    The test never writes certificate data itself.
    ...
    ...    The Secret is deleted and the bookkeeping recorded only while the
    ...    controller is scaled to zero. On service-ca releases carrying
    ...    OCPBUGS-61981 a reconcile that finds the generation satisfied clears
    ...    the error annotations outright, so annotating the healthy Service
    ...    merely raced the readback and always lost; the controller watches
    ...    Services, so the annotate triggered that reconcile itself. And
    ...    OCPBUGS-153180 makes the ceiling block only when the recorded
    ...    error-name matches the service's serving-cert secret name, so the
    ...    name is recorded beside the counter. Pausing also closes the window
    ...    in which a Secret-deletion reconcile could regenerate the Secret
    ...    before the bookkeeping lands (the controller watches Secrets too).
    ${old_uid}=    Run With Kubeconfig
    ...    oc get secret metrics-server-tls -n ${METRICS_NS} -o jsonpath\\='{.metadata.uid}'
    Should Not Be Empty    ${old_uid}
    Pause Service CA Controller
    Run With Kubeconfig    oc delete secret metrics-server-tls -n ${METRICS_NS}
    ${annotate}=    Catenate    SEPARATOR=${SPACE}
    ...    oc annotate service metrics-server -n ${METRICS_NS} --overwrite
    ...    service.beta.openshift.io/serving-cert-generation-error-num=10
    ...    service.beta.openshift.io/serving-cert-generation-error-name=metrics-server-tls
    ...    service.alpha.openshift.io/serving-cert-generation-error-num=10
    ...    service.alpha.openshift.io/serving-cert-generation-error-name=metrics-server-tls
    Run With Kubeconfig    ${annotate}
    Resume Service CA Controller
    Serving Cert Generation Should Stay Blocked
    RETURN    ${old_uid}

Metrics Server Serving Cert Generation Should Be Blocked
    [Documentation]    service-ca is stuck at its retry ceiling: the failure
    ...    bookkeeping survives reconciles and the deleted serving Secret
    ...    stays absent. A satisfied generation here would mean the ceiling
    ...    no longer blocks, and every later recovery assertion would pass
    ...    vacuously.
    ${error_num}=    Run With Kubeconfig
    ...    oc get service metrics-server -n ${METRICS_NS} -o jsonpath\\='{.metadata.annotations.service\\.beta\\.openshift\\.io/serving-cert-generation-error-num}'
    Should Be Equal As Integers    ${error_num}    10
    ${error_name}=    Run With Kubeconfig
    ...    oc get service metrics-server -n ${METRICS_NS} -o jsonpath\\='{.metadata.annotations.service\\.beta\\.openshift\\.io/serving-cert-generation-error-name}'
    Should Be Equal As Strings    ${error_name}    metrics-server-tls
    Metrics Server Serving Certificate Secret Should Be Absent

Serving Cert Generation Should Stay Blocked
    [Documentation]    Give the resumed controller a settle window and require
    ...    the ceiling to hold. Robot Framework runs its retries only after
    ...    failures, so the blocked-state assertion alone could pass before
    ...    the controller ever reconciled.
    Sleep    10s
    Wait Until Keyword Succeeds    30s    5s
    ...    Metrics Server Serving Cert Generation Should Be Blocked

Pause Service CA Controller
    [Documentation]    Scale service-ca to zero and wait until the controller
    ...    process is gone: availableReplicas excludes terminating pods, so
    ...    a still-running process could react to the Secret deletion and
    ...    Service update that follow while the ceiling state is assembled.
    Run With Kubeconfig
    ...    oc scale deployment service-ca -n openshift-service-ca --replicas=0
    Wait Until Keyword Succeeds    60s    5s
    ...    Deployment Available Replicas Should Be    service-ca    openshift-service-ca    ${0}
    Wait Until Keyword Succeeds    90s    5s
    ...    Service CA Pods Should Be Gone

Resume Service CA Controller
    [Documentation]    Scale service-ca back to one replica and wait until the
    ...    controller is available, so the blocked-state check that follows
    ...    sees a running controller.
    Run With Kubeconfig
    ...    oc scale deployment service-ca -n openshift-service-ca --replicas=1
    Wait Until Keyword Succeeds    120s    10s
    ...    Deployment Available Replicas Should Be    service-ca    openshift-service-ca    ${1}

Service CA Pods Should Be Gone
    [Documentation]    No service-ca pod object remains, so no controller
    ...    process can react while the ceiling state is assembled.
    ${pods}=    Run With Kubeconfig
    ...    oc get pods -n openshift-service-ca -o jsonpath='{.items[*].metadata.name}'
    Should Be Empty    ${pods}

Deployment Available Replicas Should Be
    [Documentation]    The deployment reports the expected number of available
    ...    replicas. An unset field counts as zero: scaling a deployment down
    ...    removes status.availableReplicas entirely.
    [Arguments]    ${name}    ${namespace}    ${expected}
    ${available}=    Run With Kubeconfig
    ...    oc get deployment ${name} -n ${namespace} -o jsonpath='{.status.availableReplicas}'
    ${available}=    Set Variable If    '${available}' == ''    ${0}    ${available}
    Should Be Equal As Integers    ${available}    ${expected}

Metrics Server Serving Certificate Secret Should Be Absent
    [Documentation]    Prove the service-ca serving Secret was deleted before recovery.
    ${output}    ${rc}=    Run With Kubeconfig
    ...    oc get secret metrics-server-tls -n ${METRICS_NS}
    ...    allow_fail=${TRUE}
    ...    return_rc=${TRUE}
    Should Not Be Equal As Integers    ${rc}    0

Metrics Server Serving Certificate Secret Should Be Recreated
    [Documentation]    Verify service-ca recreated a new TLS Secret with its ownership annotation.
    [Arguments]    ${old_uid}
    ${new_uid}=    Run With Kubeconfig
    ...    oc get secret metrics-server-tls -n ${METRICS_NS} -o jsonpath\\='{.metadata.uid}'
    Should Not Be Empty    ${new_uid}
    Should Not Be Equal    ${new_uid}    ${old_uid}
    Run With Kubeconfig
    ...    test "$(oc get secret metrics-server-tls -n ${METRICS_NS} -o jsonpath\\='{.data.tls\\.crt}' | base64 -d | wc -c)" -gt 0
    Run With Kubeconfig
    ...    test "$(oc get secret metrics-server-tls -n ${METRICS_NS} -o jsonpath\\='{.data.tls\\.key}' | base64 -d | wc -c)" -gt 0
    ${owner}=    Run With Kubeconfig
    ...    oc get secret metrics-server-tls -n ${METRICS_NS} -o jsonpath\\='{.metadata.annotations.service\\.beta\\.openshift\\.io/originating-service-name}'
    Should Be Equal    ${owner}    metrics-server

Clear Metrics Server Serving Certificate Failure State
    [Documentation]    Leave the service-ca retry bookkeeping clear and the
    ...    controller running: a mid-setup failure could leave the controller
    ...    scaled to zero, so restoration is retried and verified instead of
    ...    best-effort — a silent zero would poison every later check on
    ...    this cluster. The recorded error name is cleared along with the
    ...    counter and message for both beta and alpha annotations.
    Wait Until Keyword Succeeds    60s    10s
    ...    Run With Kubeconfig
    ...    oc scale deployment service-ca -n openshift-service-ca --replicas=1
    Wait Until Keyword Succeeds    180s    10s
    ...    Deployment Available Replicas Should Be    service-ca    openshift-service-ca    ${1}
    ${clear_beta}=    Catenate    SEPARATOR=${SPACE}
    ...    oc annotate service metrics-server -n ${METRICS_NS}
    ...    service.beta.openshift.io/serving-cert-generation-error-
    ...    service.beta.openshift.io/serving-cert-generation-error-num-
    ...    service.beta.openshift.io/serving-cert-generation-error-name-
    ${clear_alpha}=    Catenate    SEPARATOR=${SPACE}
    ...    oc annotate service metrics-server -n ${METRICS_NS}
    ...    service.alpha.openshift.io/serving-cert-generation-error-
    ...    service.alpha.openshift.io/serving-cert-generation-error-num-
    ...    service.alpha.openshift.io/serving-cert-generation-error-name-
    Run With Kubeconfig    ${clear_beta}    allow_fail=${TRUE}
    Run With Kubeconfig    ${clear_alpha}    allow_fail=${TRUE}

Metrics Server API Should Be Available
    [Documentation]    Wait until the aggregated metrics API can route to metrics-server.
    Oc Wait    apiservice v1beta1.metrics.k8s.io    --for=condition=Available --timeout\\=120s

Metrics Server Should Report Node Metrics
    [Documentation]    Verify metrics-server has collected and serves node usage data.
    ${out}=    Run With Kubeconfig    oc adm top nodes --no-headers
    Should Match Regexp    ${out}    \\d+m

Metrics Endpoint Should Contain
    [Documentation]    Scrape kube-state-metrics on the given port and assert the
    ...    response contains the expected metric name.
    [Arguments]    ${port}    ${expected}
    ${metrics}=    Scrape Metrics From    kube-state-metrics    ${port}
    Should Contain    ${metrics}    ${expected}

Node Exporter Should Contain
    [Documentation]    Scrape node-exporter and assert the response contains the
    ...    expected metric name.
    [Arguments]    ${expected}
    ${metrics}=    Scrape Metrics From    node-exporter    9100
    Should Contain    ${metrics}    ${expected}

Scrape Metrics From
    [Documentation]    Curl the named metrics Service endpoint on the given port
    ...    with mTLS client certs. Resolves the IP from the Endpoints object
    ...    to validate that the headless Service selector matches the pod.
    [Arguments]    ${metrics_service}    ${port}
    # Oc Get JsonPath uses Run With Kubeconfig which merges stderr into stdout;
    # the v1 Endpoints deprecation warning from K8s 1.33+ pollutes the IP value.
    ${ep_ip}=    Command Should Work
    ...    oc get endpoints -n ${METRICS_NS} ${metrics_service} -o jsonpath\='{.subsets[0].addresses[0].ip}' --kubeconfig\=/var/lib/microshift/resources/kubeadmin/kubeconfig
    VAR    ${svc_host}=    ${metrics_service}.${METRICS_NS}.svc
    ${stdout}=    Command Should Work
    ...    curl -s --resolve ${svc_host}:${port}:${ep_ip} --cacert ${SERVICE_CA} --cert ${CLIENT_CERT} --key ${CLIENT_KEY} https://${svc_host}:${port}/metrics
    Should Not Be Empty    ${stdout}
    RETURN    ${stdout}
