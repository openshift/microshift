# Gateway API
Gateway API is included since MicroShift 4.18 as a dev preview feature, meaning limited suport. In order to use the feature let's see the basic use case to enable it in your applications.
The example listed here is the same as [basic north/south use case](https://gateway-api.sigs.k8s.io/concepts/use-cases/#basic-northsouth-use-case) except for TLS and DNS, not included for simplicity.

> Gateway API is based on OpenShift Service Mesh 3. There is no support for service mesh capabilities outside the ones mentioned here.

## Installing
Gateway API functionality is released as a separate RPM in the same way as other optional components, such as OLM or Multus. To install it you only need to do:
```bash
$ sudo dnf install -y microshift-gateway-api
```
There is also a separate RPM package with the release information:
```bash
$ sudo dnf install -y microshift-gateway-api-release-info
```
For the purpose of this document only the first RPM is required.

> Please note the RPM was released alongside MicroShift 4.18.

## Verifying the install
Once installed you should be able to see the gateway api resources in the api server:
```bash
# Available resources for gateway api functionality. Note that not all of these are used/supported.
$ oc api-resources | grep -E "istio|gateway|sailoperator"
trafficextensions                                 extensions.istio.io/v1alpha1      true         TrafficExtension
wasmplugins                                       extensions.istio.io/v1alpha1      true         WasmPlugin
backendtlspolicies                  btlspolicy    gateway.networking.k8s.io/v1      true         BackendTLSPolicy
gatewayclasses                      gc            gateway.networking.k8s.io/v1      false        GatewayClass
gateways                            gtw           gateway.networking.k8s.io/v1      true         Gateway
grpcroutes                                        gateway.networking.k8s.io/v1      true         GRPCRoute
httproutes                                        gateway.networking.k8s.io/v1      true         HTTPRoute
listenersets                        lset          gateway.networking.k8s.io/v1      true         ListenerSet
referencegrants                     refgrant      gateway.networking.k8s.io/v1      true         ReferenceGrant
tcproutes                                         gateway.networking.k8s.io/v1      true         TCPRoute
tlsroutes                                         gateway.networking.k8s.io/v1      true         TLSRoute
udproutes                                         gateway.networking.k8s.io/v1      true         UDPRoute
destinationrules                    dr            networking.istio.io/v1            true         DestinationRule
envoyfilters                                      networking.istio.io/v1alpha3      true         EnvoyFilter
gateways                            gw            networking.istio.io/v1            true         Gateway
proxyconfigs                                      networking.istio.io/v1beta1       true         ProxyConfig
serviceentries                      se            networking.istio.io/v1            true         ServiceEntry
sidecars                                          networking.istio.io/v1            true         Sidecar
virtualservices                     vs            networking.istio.io/v1            true         VirtualService
workloadentries                     we            networking.istio.io/v1            true         WorkloadEntry
workloadgroups                      wg            networking.istio.io/v1            true         WorkloadGroup
istiocnis                                         sailoperator.io/v1                false        IstioCNI
istiorevisions                      istiorev      sailoperator.io/v1                false        IstioRevision
istiorevisiontags                   istiorevtag   sailoperator.io/v1                false        IstioRevisionTag
istios                                            sailoperator.io/v1                false        Istio
ztunnels                                          sailoperator.io/v1                false        ZTunnel
authorizationpolicies               ap            security.istio.io/v1              true         AuthorizationPolicy
peerauthentications                 pa            security.istio.io/v1              true         PeerAuthentication
requestauthentications              ra            security.istio.io/v1              true         RequestAuthentication
telemetries                         telemetry     telemetry.istio.io/v1             true         Telemetry

# A gateway class for applications to use gateways on
$ oc get gatewayclass openshift-gateway-api -o yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  creationTimestamp: "2024-11-05T13:15:50Z"
  generation: 1
  name: openshift-gateway-api
  resourceVersion: "1518"
  uid: 2490e78e-9000-42cf-8234-d3e5482825a9
spec:
  controllerName: openshift.io/gateway-controller
status:
  conditions:
  - lastTransitionTime: "2024-11-05T13:18:02Z"
    message: Handled by Istio controller
    observedGeneration: 1
    reason: Accepted
    status: "True"
    type: Accepted

# Service mesh operator and istio controller
$ oc get deployment -n openshift-gateway-api
NAME                           READY   UP-TO-DATE   AVAILABLE   AGE
istiod-openshift-gateway-api   1/1     1            1           26h
servicemesh-operator3          1/1     1            1           26h
```
There are also additional roles and role bindings, not shown here for brevity.

The Gateway API CRDs come from the upstream Standard channel release bundle. The installed bundle version is available in the CRD annotations:
```bash
$ oc get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}'
v1.7.1
```
The Gateway API resources are handled by the Istio controller that the bundled OpenShift Service Mesh operator deploys. Not all the installed CRDs are handled by it: `UDPRoute` resources are accepted by the API server, but they are ignored and do not get any status.

The `default` `IstioRevisionTag` makes the `openshift-gateway-api` control plane handle the gateways that do not select a control plane revision with the `istio.io/rev` label.

The bundle also includes the upstream `safe-upgrades.gateway.networking.k8s.io` `ValidatingAdmissionPolicy` and its binding. They reject installing Gateway API CRDs older than v1.7.0, as well as Experimental channel CRDs on top of the installed Standard channel CRDs. MicroShift creates them again on every start while the `microshift-gateway-api` RPM is installed, and while they exist, older Gateway API CRDs cannot be applied, including those shipped by older MicroShift releases.

## Configuring Gateways
In order to use the feature we need an application that we want to expose through a gateway, a gateway, and some routes.

First we create a sample application:
```bash
$ oc create -f test/assets/hello-microshift.yaml 
$ oc create -f test/assets/hello-microshift-service.yaml 
$ oc get pod,svc hello-microshift
NAME                   READY   STATUS    RESTARTS   AGE
pod/hello-microshift   1/1     Running   0          48s

NAME                       TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)    AGE
service/hello-microshift   ClusterIP   10.43.216.183   <none>        8080/TCP   13s
```

Then we can create a gateway for it:
```bash
$ cat gatewayapi/gateway.yaml 
apiVersion: gateway.networking.k8s.io/v1beta1
kind: Gateway
metadata:
  name: demo-gateway
  namespace: openshift-gateway-api
spec:
  gatewayClassName: openshift-gateway-api
  listeners:
  - name: demo
    hostname: "*.microshift-9"
    port: 8080
    protocol: HTTP
    allowedRoutes:
      namespaces:
        from: All

$ oc create -f gatewayapi/gateway.yaml 
gateway.gateway.networking.k8s.io/demo-gateway created

# Output truncated to show relevant parts for this doc.
$ oc get gateway -n openshift-gateway-api demo-gateway -o yaml | yq '.status'
addresses:
  - type: IPAddress
    value: 192.168.113.117
conditions:
  - ...
  - lastTransitionTime: "2024-11-06T16:03:20Z"
    message: Resource programmed, assigned to service(s) demo-gateway-openshift-gateway-api.openshift-gateway-api.svc.cluster.local:8080
    observedGeneration: 1
    reason: Programmed
    status: "True"
    type: Programmed
listeners:
  - attachedRoutes: 0
    conditions:
      ...
    name: demo
    supportedKinds:
      ...
```
The gateway defined above is using the GatewayClass that MicroShift created, it includes a listener called `demo` listening in port 8080 for any request with hostname `*.microshift-9` and is able to accept routes from any namespace in the cluster.
Note there are no attached routes to the gateway because we have not created any yet.

The gateway definition will kickstart the creation of the resources needed to accept and route traffic. A deployment (using the gateway name with the gateway class as the resource name), and a service to expose it outside of the cluster:
```bash
$ oc get deployments.apps -n openshift-gateway-api demo-gateway-openshift-gateway-api
NAME                                 READY   UP-TO-DATE   AVAILABLE   AGE
demo-gateway-openshift-gateway-api   1/1     1            1           3m12s

$ oc get svc -n openshift-gateway-api demo-gateway-openshift-gateway-api 
NAME                                 TYPE           CLUSTER-IP    EXTERNAL-IP       PORT(S)                          AGE
demo-gateway-openshift-gateway-api   LoadBalancer   10.43.69.88   192.168.113.117   15021:32736/TCP,8080:30877/TCP   2m36s
```

And to be able to use it, a route. Following is a simple route to redirect all traffic from a specific hostname into a service. Note how the status reveals information about whether the route was accepted by a gateway (and which one):
```bash
$ cat gatewayapi/httproute.yaml 
apiVersion: gateway.networking.k8s.io/v1beta1
kind: HTTPRoute
metadata:
  name: http
  namespace: default
spec:
  parentRefs:
  - name: demo-gateway
    namespace: openshift-gateway-api
  hostnames: ["test.microshift-9"]
  rules:
  - backendRefs:
    - name: hello-microshift
      namespace: default
      port: 8080

$ oc create -f  gatewayapi/httproute.yaml 
httproute.gateway.networking.k8s.io/http created

$ oc get httproutes.gateway.networking.k8s.io http -o yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  creationTimestamp: "2024-11-06T16:10:41Z"
  generation: 1
  name: http
  namespace: default
  resourceVersion: "133629"
  uid: ab8deb11-458b-43a8-9ff3-b63e47b3d5c3
spec:
  hostnames:
  - test.microshift-9
  parentRefs:
  - group: gateway.networking.k8s.io
    kind: Gateway
    name: demo-gateway
    namespace: openshift-gateway-api
  rules:
  - backendRefs:
    - group: ""
      kind: Service
      name: hello-microshift
      namespace: default
      port: 8080
      weight: 1
    matches:
    - path:
        type: PathPrefix
        value: /
status:
  parents:
  - conditions:
    - lastTransitionTime: "2024-11-06T16:10:41Z"
      message: Route was valid
      observedGeneration: 1
      reason: Accepted
      status: "True"
      type: Accepted
    - lastTransitionTime: "2024-11-06T16:10:41Z"
      message: All references resolved
      observedGeneration: 1
      reason: ResolvedRefs
      status: "True"
      type: ResolvedRefs
    controllerName: openshift.io/gateway-controller
    parentRef:
      group: gateway.networking.k8s.io
      kind: Gateway
      name: demo-gateway
      namespace: openshift-gateway-api
```

Note that the route is in a different namespace than the gateway but is still accepted due to its configuration. This is also noted in the gateway status:
```bash
$ oc get gateway -n openshift-gateway-api demo-gateway -o yaml | yq '.status.listeners'
- attachedRoutes: 1
  conditions:
    - lastTransitionTime: "2024-11-06T16:03:18Z"
      message: No errors found
      observedGeneration: 1
      reason: Accepted
      status: "True"
      type: Accepted
    - lastTransitionTime: "2024-11-06T16:03:18Z"
      message: No errors found
      observedGeneration: 1
      reason: NoConflicts
      status: "False"
      type: Conflicted
    - lastTransitionTime: "2024-11-06T16:03:18Z"
      message: No errors found
      observedGeneration: 1
      reason: Programmed
      status: "True"
      type: Programmed
    - lastTransitionTime: "2024-11-06T16:03:18Z"
      message: No errors found
      observedGeneration: 1
      reason: ResolvedRefs
      status: "True"
      type: ResolvedRefs
  name: demo
  supportedKinds:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
    - group: gateway.networking.k8s.io
      kind: GRPCRoute
```
Which is now showing 1 attached route, as in the `parentRef` from the `HTTPRoute` above.

We should now be able to query the service through the gateway:
```bash
$ curl http://test.microshift-9:8080 --connect-to test.microshift-9::192.168.113.117: -i
HTTP/1.1 200 OK
content-length: 16
x-envoy-upstream-service-time: 1
date: Wed, 06 Nov 2024 16:12:30 GMT
server: istio-envoy

Hello MicroShift
```
Note the headers from the gateway (`server` and `x-envoy-upstream-service-time`), proving that the request went through it (a curl to the service IP does not yield those headers). If we were to delete the route we should get a 404:
```bash
$ oc delete -f gatewayapi/httproute.yaml 
httproute.gateway.networking.k8s.io "http" deleted

$ curl http://test.microshift-9:8080 --connect-to test.microshift-9::192.168.113.117: -i
HTTP/1.1 404 Not Found
date: Wed, 06 Nov 2024 16:17:07 GMT
server: istio-envoy
content-length: 0
```

## Upgrading from a release based on OpenShift Service Mesh 3.0 Technology Preview
> **Warning:** Upgrading in place from a MicroShift release whose `microshift-gateway-api` RPM is based on OpenShift Service Mesh 3.0 Technology Preview is not supported.

Those releases install the `istios`, `istiorevisions` and `istiocnis` `sailoperator.io` CRDs with `v1alpha1` as their storage version, while this release, based on the current OpenShift Service Mesh operator, only defines their `v1` version. The API server rejects the update of a CRD that removes a version listed in its `status.storedVersions`, so the manifests of this release cannot be applied on top of those of a previous release, and the Service Mesh operator fails to start.

With the default manifest paths, MicroShift applies the `000-microshift-gateway-api` manifests before the manifests of the other optional RPMs in `/usr/lib/microshift/manifests.d`, and before the manifests in `/etc/microshift/manifests` and `/etc/microshift/manifests.d`. On every start, MicroShift retries the failing manifests every 10 seconds for up to 10 minutes, and only then applies those other manifests.

### Reinstalling the Gateway API add-on
On RPM-based systems, remove the Gateway API add-on of the previous release before you update MicroShift, then install the add-on of the new release. Run these steps while the previous release is still installed. They do not cover ostree and bootc systems, or systems where the new release is already installed.

> **Note:** These steps were checked on a test API server without a MicroShift host. They have not been validated end to end on an RPM-based system.

> **Warning:** Reinstalling permanently deletes the Gateway API and Istio resources, including the `Gateway`, `HTTPRoute`, `GRPCRoute` and `ReferenceGrant` resources that you created, and it does not keep a copy of them. Keep your own manifests of these resources to create them again. Gateway traffic can stop as soon as the control plane is deleted, and it only resumes after you create the gateways again with the new release. Updating MicroShift also restarts MicroShift or the host, which can interrupt other workloads.

1. With the previous release running, remove the Gateway API add-on as described in [Uninstall](#uninstall), including its checks and stop conditions. You can keep the `openshift-gateway-api` namespace.

2. Update MicroShift, following the MicroShift update procedure for RPM-based systems. Before you restart MicroShift or reboot the host, as that procedure requires, install the add-on RPMs of the new release:
   ```bash
   $ sudo dnf update microshift
   $ sudo dnf install -y microshift-gateway-api microshift-gateway-api-release-info
   $ sudo systemctl restart microshift
   ```
   For a minor-version update, reboot the host instead of restarting MicroShift.

3. Verify the new control plane. Do not continue until both checks succeed:
   ```bash
   $ oc get crd istios.sailoperator.io -o jsonpath='{.status.storedVersions}'
   ["v1"]
   $ sudo microshift healthcheck --namespace openshift-gateway-api --deployments servicemesh-operator3,istiod-openshift-gateway-api --timeout 300s
   ```

4. Create your Gateway API resources again from your own manifests, and verify every gateway and route:
   ```bash
   $ oc wait gateways.gateway.networking.k8s.io/<name> -n <namespace> --for=condition=Programmed --timeout=5m
   $ oc get httproutes.gateway.networking.k8s.io <name> -n <namespace> -o jsonpath='{.status.parents[*].conditions[?(@.type=="Accepted")].status}'
   True
   ```
   Check every `HTTPRoute` and `GRPCRoute` in the same way. Then send requests through each gateway, as shown in [Configuring Gateways](#configuring-gateways).

## Uninstall
Removing the Gateway API add-on permanently deletes the Gateway API and Istio resources in all namespaces, including the `Gateway`, `HTTPRoute`, `GRPCRoute` and `ReferenceGrant` resources that you created. Gateway traffic stops. Your `Secret`, `Service` and application resources are kept, but the `Deployment` and `Service` that istiod created for each gateway are deleted with the gateway.

1. Check that the add-on is the only user of the Gateway API, Istio and Service Mesh APIs, because their CRDs are deleted for the whole cluster. These commands do not change anything:
   ```bash
   $ oc get $(oc api-resources --api-group=sailoperator.io -o name | paste -sd, -) -o name
   istiorevision.sailoperator.io/openshift-gateway-api
   istio.sailoperator.io/openshift-gateway-api
   $ oc get gatewayclasses.gateway.networking.k8s.io -o custom-columns=NAME:.metadata.name,CONTROLLER:.spec.controllerName
   NAME                    CONTROLLER
   istio                   openshift.io/gateway-controller
   istio-remote            istio.io/unmanaged-gateway
   openshift-gateway-api   openshift.io/gateway-controller
   $ oc get $(oc api-resources --api-group=gateway.networking.k8s.io --namespaced -o name | paste -sd, -) -A -o custom-columns=KIND:.kind,NAMESPACE:.metadata.namespace,NAME:.metadata.name,OWNER:.metadata.ownerReferences[*].kind
   $ oc get $(oc api-resources -o name | grep -E '\.istio\.io$' | paste -sd, -) -A
   No resources found
   $ oc get clusterroles,roles -A --no-headers -o custom-columns=KIND:.kind,NAMESPACE:.metadata.namespace,NAME:.metadata.name,API_GROUPS:.rules[*].apiGroups | grep -E 'gateway\.networking\.k8s\.io|\.istio\.io|sailoperator\.io' | awk '{print $1, $2, $3}'
   ClusterRole <none> istio-reader-clusterrole-openshift-gateway-api-openshift-gateway-api
   ClusterRole <none> istiod-clusterrole-openshift-gateway-api-openshift-gateway-api
   ClusterRole <none> servicemesh-operator3
   Role openshift-gateway-api istiod-openshift-gateway-api
   $ oc get deployment servicemesh-operator3 -n openshift-gateway-api
   NAME                    READY   UP-TO-DATE   AVAILABLE   AGE
   servicemesh-operator3   1/1     1            1           26h
   ```
   The `sailoperator.io` resources of the add-on are the `openshift-gateway-api` `Istio` and `IstioRevision` resources, and, in releases based on the current OpenShift Service Mesh operator, the `default` `IstioRevisionTag` resource. Stop, and do not remove the add-on, if a command fails, if you are not sure about a result, or if:
   * There are other `sailoperator.io` resources. Another Service Mesh installation uses the same CRDs.
   * A `GatewayClass` has a controller other than `openshift.io/gateway-controller` or `istio.io/unmanaged-gateway`. Another Gateway API implementation uses the Gateway API CRDs.
   * A Gateway API resource has an owner. Another controller manages it.
   * There are Istio resources, such as `VirtualService` or `DestinationRule` resources. The add-on does not create them.
   * A role other than the four roles in the example grants access to these APIs. Other software is allowed to use them, such as the AI Model Serving, cert-manager or kube-state-metrics add-ons.
   * You installed other software that uses these APIs.
   * The `servicemesh-operator3` deployment is not ready. It must remove the control plane in step 3.

2. Remove the RPM packages, so that MicroShift no longer applies the add-on manifests. The resources remain in the cluster until you delete them in the next steps.
   ```bash
   $ sudo dnf remove -y microshift-gateway-api-release-info microshift-gateway-api
   ```

3. Delete the `IstioRevisionTag` and `Istio` resources, and wait until the Service Mesh operator removes the control plane, including its webhook configurations. Releases based on OpenShift Service Mesh 3.0 Technology Preview do not have the `IstioRevisionTag` resource: skip the first command on them.
   ```bash
   $ oc delete istiorevisiontags.sailoperator.io default
   $ oc delete istios.sailoperator.io openshift-gateway-api
   $ oc wait --for=delete istiorevisions.sailoperator.io/openshift-gateway-api --timeout=5m
   $ oc wait --for=delete deployment/istiod-openshift-gateway-api -n openshift-gateway-api --timeout=5m
   ```
   Do not remove finalizers. If a wait times out, do not continue: check the logs of the operator with `oc logs deployment/servicemesh-operator3 -n openshift-gateway-api`.

4. Delete the CRDs of the add-on, with all of their resources, and the Gateway API `ValidatingAdmissionPolicy` and its binding. The lists include the CRDs of all releases, and `--ignore-not-found` skips the CRDs that a release does not have. If a deletion does not finish, do not remove finalizers.
   ```bash
   $ oc delete crd --ignore-not-found {backendtlspolicies,gatewayclasses,gateways,grpcroutes,httproutes,listenersets,referencegrants,tcproutes,tlsroutes,udproutes}.gateway.networking.k8s.io
   $ oc delete crd --ignore-not-found {destinationrules,envoyfilters,gateways,proxyconfigs,serviceentries,sidecars,virtualservices,workloadentries,workloadgroups}.networking.istio.io {authorizationpolicies,peerauthentications,requestauthentications}.security.istio.io telemetries.telemetry.istio.io {trafficextensions,wasmplugins}.extensions.istio.io
   $ oc delete crd --ignore-not-found {istiocnis,istiorevisions,istiorevisiontags,istios,remoteistios,ztunnels}.sailoperator.io
   $ oc delete validatingadmissionpolicybinding,validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io --ignore-not-found
   ```

5. Delete the Service Mesh operator and its permissions:
   ```bash
   $ oc delete deployment/servicemesh-operator3 service/servicemesh-operator3-metrics-service serviceaccount/servicemesh-operator3 role/servicemesh-operator3 rolebinding/servicemesh-operator3 -n openshift-gateway-api --ignore-not-found
   $ oc delete clusterrolebinding/servicemesh-operator3 clusterrole/servicemesh-operator3 --ignore-not-found
   ```

6. Optionally, delete the `openshift-gateway-api` namespace. List the objects that remain in it. The list only shows their kinds and names:
   ```bash
   $ oc api-resources --verbs=list --namespaced -o name | xargs -n 1 oc get --show-kind --ignore-not-found -o name -n openshift-gateway-api
   ```
   Delete the namespace only if every object in the list was created by Kubernetes or by the add-on:
   * The `kube-root-ca.crt`, `istio-ca-root-cert`, `istio-ca-crl`, `istio-gateway-status-leader`, `istio-ip-autoallocate`, `istio-leader` and `istio-namespace-controller-election` ConfigMaps.
   * The `istio-ca-secret` and `serving-cert` Secrets.
   * The `default` service account.
   * The `istio-gateway-deployment-openshift-gateway-api`, `istio-gateway-status-leader-openshift-gateway-api` and `sail-operator-lock` leases.
   * Events.

   If the namespace contains any other object, keep the namespace, even if you can create the object again. A new installation of the add-on uses the namespace again, including the certificate authority of istiod in the `istio-ca-secret` Secret.
   ```bash
   $ oc delete namespace openshift-gateway-api
   ```

7. Optionally, delete the `istio-ca-root-cert` ConfigMaps that istiod created in other namespaces. A new installation of the add-on updates them.
   ```bash
   $ oc get configmaps -A --field-selector metadata.name=istio-ca-root-cert
   $ oc delete configmap istio-ca-root-cert -n <namespace>
   ```
