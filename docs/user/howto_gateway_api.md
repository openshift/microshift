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

### Manual transition
The following steps apply to RPM-based systems where the previous release is still installed. They do not cover ostree and bootc systems, or systems where the new release is already installed. They remove the Service Mesh control plane and the `sailoperator.io` CRDs of the previous release while its Service Mesh operator is still running, so that the new release can install its own.

> **Note:** These steps have only been validated in isolation. Their `oc` and `yq` commands were run on a test API server, with the manifests, Service Mesh operators and istiod of a release based on OpenShift Service Mesh 3.0 Technology Preview and of this release. That test did not include a MicroShift host, and it did not run the `rpm`, `dnf`, `systemctl`, `journalctl` and `microshift` commands. The complete transition on an RPM-based system, and the way back after the new release is installed, have not been validated end to end. Try the procedure on a test system before you use it on a production system.

The transition deletes:
* The `openshift-gateway-api` `Istio` resource, its `IstioRevision`, and the istiod control plane that the Service Mesh operator created for it.
* The `istios`, `istiorevisions`, `istiocnis` and `remoteistios` `sailoperator.io` CRDs, and every resource of those kinds.

It keeps the Gateway API CRDs and the user resources, such as `Gateway`, `HTTPRoute`, `GRPCRoute` and `ReferenceGrant`, and the `Secret` and `Service` resources they reference. The new control plane takes over the existing gateways.

From the deletion of the `Istio` resource until the new control plane is ready, there is no istiod control plane and no controller reconciles the Gateway API resources. Plan for a gateway traffic interruption until the checks of step 7 succeed.

1. Check that the previous release is installed, that the system is affected, that it only has the Service Mesh resources created by MicroShift, and that the Service Mesh operator of the previous release is running. These commands do not change anything:
   ```bash
   $ rpm -q microshift microshift-gateway-api
   $ oc get crd istios.sailoperator.io istiorevisions.sailoperator.io istiocnis.sailoperator.io -o custom-columns=NAME:.metadata.name,STORED:.status.storedVersions
   NAME                             STORED
   istios.sailoperator.io           [v1alpha1]
   istiorevisions.sailoperator.io   [v1alpha1]
   istiocnis.sailoperator.io        [v1alpha1]
   $ oc get istios.sailoperator.io,istiorevisions.sailoperator.io,istiocnis.sailoperator.io,remoteistios.sailoperator.io -o name
   istio.sailoperator.io/openshift-gateway-api
   istiorevision.sailoperator.io/openshift-gateway-api
   $ oc get deployment servicemesh-operator3 -n openshift-gateway-api
   NAME                    READY   UP-TO-DATE   AVAILABLE   AGE
   servicemesh-operator3   1/1     1            1           26h
   $ oc get gateways.gateway.networking.k8s.io,httproutes.gateway.networking.k8s.io,grpcroutes.gateway.networking.k8s.io,referencegrants.gateway.networking.k8s.io -A
   $ oc get gateways.gateway.networking.k8s.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}:{range .spec.listeners[*].tls.certificateRefs[*]} {.namespace}/{.name}{end}{"\n"}{end}'
   ```
   The last command lists the `Secret` resources that each gateway references, as `<namespace>/<name>`, without their contents. An empty namespace is the namespace of the gateway.

   Stop if the RPMs of the new release are already installed. Stop if the CRDs do not list `v1alpha1`, because the transition is not needed, or if there are other `sailoperator.io` resources. They would be deleted with their CRDs, and they cannot be restored unchanged because `v1alpha1` resources are not valid `v1` resources. Also stop if the `servicemesh-operator3` deployment is not ready, because step 3 needs it.

2. Back up the system:
   * Create a backup of the MicroShift data in a directory that does not exist yet. Backups require stopping MicroShift. If the backup command reports that MicroShift must be stopped, wait until `microshift-etcd.scope` is inactive and run the command again:
     ```bash
     $ sudo systemctl stop microshift
     $ sudo microshift backup /var/lib/microshift-backups/<backup_name>
     ```
     After the new release is installed, this backup is the only way back to the previous release.
   * Start MicroShift, and wait until it applies the Gateway API manifests again, so that it does not create the `Istio` resource again after step 3 deletes it:
     ```bash
     $ start=$(date '+%Y-%m-%d %H:%M:%S')
     $ sudo systemctl start microshift
     $ sudo journalctl -u microshift --since "${start}" | grep -E 'kustomization at /usr/lib/microshift/manifests.d/000-microshift-gateway-api (was successful|failed)'
     ```
     Repeat the last command until it prints a line. Continue only if the line ends with `was successful.`. If it reports that the kustomization failed, do not continue.
   * Export the user Gateway API resources to a new file that only your user can read:
     ```bash
     $ (umask 077; oc get gateways.gateway.networking.k8s.io,httproutes.gateway.networking.k8s.io,grpcroutes.gateway.networking.k8s.io,referencegrants.gateway.networking.k8s.io -A -o yaml > gateway-api-backup.yaml)
     ```
     The export does not contain the `Secret` resources referenced by the gateways, which the transition does not delete. Do not add their contents to the export.

3. With the previous release still running, delete the `Istio` resource, and wait until the Service Mesh operator of the previous release removes its control plane:
   ```bash
   $ oc delete istios.sailoperator.io openshift-gateway-api
   $ oc wait --for=delete istiorevisions.sailoperator.io/openshift-gateway-api --timeout=5m
   $ oc wait --for=delete deployment/istiod-openshift-gateway-api -n openshift-gateway-api --timeout=5m
   ```
   Do not remove finalizers. If a wait times out, do not continue: check the logs of the operator with `oc logs deployment/servicemesh-operator3 -n openshift-gateway-api`. The `servicemesh-operator3` deployment, and the deployments of the gateways, which are named `<gateway>-openshift-gateway-api`, remain. Do not delete them. When the istiod deployment is gone, delete the `sailoperator.io` CRDs of the previous release:
   ```bash
   $ oc delete crd istios.sailoperator.io istiorevisions.sailoperator.io istiocnis.sailoperator.io remoteistios.sailoperator.io
   ```
   Until the new release is installed, restarting MicroShift with the previous release creates the previous CRDs and control plane again. To go back to the previous release at this point, restart MicroShift. To continue after such a restart, wait until MicroShift applies the Gateway API manifests, as in step 2, and repeat this step.

4. Install the new release, following the MicroShift update procedure for RPM-based systems, which describes the repositories to enable. Stop MicroShift before updating the RPMs: when the `microshift` RPM is updated, it restarts a running MicroShift, which can then apply manifests before the `microshift-gateway-api` RPM is updated.
   ```bash
   $ sudo systemctl stop microshift
   $ sudo dnf update microshift microshift-gateway-api
   $ rpm -q microshift microshift-gateway-api microshift-gateway-api-release-info
   ```
   Check that the `microshift-gateway-api` RPM, and the `microshift-gateway-api-release-info` RPM if it is installed, have the same version as the `microshift` RPM. Then start MicroShift, or reboot the host instead if the update procedure requires it, as it does for a minor-version update:
   ```bash
   $ sudo systemctl start microshift
   ```

5. Verify the new control plane:
   ```bash
   $ oc get crd istios.sailoperator.io -o jsonpath='{.status.storedVersions}'
   ["v1"]
   $ sudo microshift healthcheck --namespace openshift-gateway-api --deployments servicemesh-operator3,istiod-openshift-gateway-api --timeout 300s
   ```
   Do not continue until both checks succeed. If they fail, check the logs of the operator with `oc logs deployment/servicemesh-operator3 -n openshift-gateway-api`.

6. Create again any resource from the export that is missing. `oc create` creates the missing resources, reports `AlreadyExists` for the resources that exist, does not change them, and exits with an error if any resource exists:
   ```bash
   $ yq '.items[] |= del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.generation, .metadata.managedFields, .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"], .status)' gateway-api-backup.yaml > gateway-api-restore.yaml
   $ oc create -f gateway-api-restore.yaml
   ```

7. Verify every gateway and route:
   ```bash
   $ oc wait gateways.gateway.networking.k8s.io/<name> -n <namespace> --for=condition=Programmed --timeout=5m
   $ oc get httproutes.gateway.networking.k8s.io <name> -n <namespace> -o jsonpath='{.status.parents[*].conditions[?(@.type=="Accepted")].status}'
   True
   ```
   Check every `HTTPRoute` and `GRPCRoute` in the same way. Then send requests through each gateway, as shown in [Configuring Gateways](#configuring-gateways).

After the new release is installed, the previous release cannot apply its manifests again: the API server rejects its `sailoperator.io` CRDs, and the `safe-upgrades.gateway.networking.k8s.io` policy rejects its Gateway API CRDs. The only way back is the MicroShift data backup from step 2. Restoring it discards every change made to the MicroShift data after the backup was created. The following steps use the MicroShift backup and restore commands, but they have not been validated for this transition. Do not start MicroShift until all of these steps are done, because the new release would apply its manifests again:

1. Stop MicroShift:
   ```bash
   $ sudo systemctl stop microshift
   ```
2. Install the RPMs of the previous release, at the version that created the backup.
3. Restore the backup. If the restore command reports that MicroShift must be stopped, wait until `microshift-etcd.scope` is inactive and run the command again:
   ```bash
   $ sudo microshift restore /var/lib/microshift-backups/<backup_name>
   ```
4. Reboot the host:
   ```bash
   $ sudo systemctl reboot
   ```

## Uninstall
Gateway API is installed through RPM packages, therefore removing them will erase the files for all the new manifests.
```bash
$ sudo dnf remove -y microshift-gateway-api-release-info microshift-gateway-api
```

However, this is not enough because the resources remain installed in etcd. To completely remove Gateway API resources we need to do the following:
* Remove the user defined Gateway API resources, such as `Gateway`, `HTTPRoute`, `GRPCRoute` and `ReferenceGrant`. These depend on your application.
* Remove the `IstioRevisionTag` and `Istio` resources. The Service Mesh operator removes the control plane, including its webhook configurations.
  ```bash
  $ oc delete istiorevisiontags.sailoperator.io default
  $ oc delete istios.sailoperator.io openshift-gateway-api
  ```
* Remove `openshift-gateway-api` namespace. This will remove all the namespaced resources.
  ```bash
  $ oc delete namespace openshift-gateway-api
  ```
* Remove `ClusterRole` and `ClusterRoleBindings`.
  ```bash
  $ oc get clusterrole | grep -E "openshift-gateway-api|servicemesh-operator" | awk '{print $1}' | xargs oc delete clusterrole
  $ oc get clusterrolebinding | grep -E "openshift-gateway-api|servicemesh-operator" | awk '{print $1}' | xargs oc delete clusterrolebinding
  ```
* Remove CRD definitions.
  ```bash
  $ oc get crd | grep -E "gateway|istio|sailoperator" | awk '{print $1}' | xargs oc delete crd
  ```
* Remove the Gateway API `ValidatingAdmissionPolicy` and its binding.
  ```bash
  $ oc delete validatingadmissionpolicybinding,validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io
  ```

