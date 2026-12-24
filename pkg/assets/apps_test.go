package assets

import (
	"fmt"
	"reflect"
	"testing"

	"github.com/openshift/library-go/pkg/operator/resource/resourceapply"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	appdefaults "k8s.io/kubernetes/pkg/apis/apps/v1"
)

func TestAppsPodAnnotations(t *testing.T) {
	for _, kind := range []string{"Deployment", "DaemonSet"} {
		t.Run(kind, func(t *testing.T) {
			manifest := []byte(fmt.Sprintf(`apiVersion: apps/v1
kind: %s
metadata:
  name: managed
  namespace: managed
spec:
  template:
    metadata:
      annotations:
        existing: retained
    spec:
      containers:
      - name: test
        image: test
`, kind))
			read := func(annotations map[string]string) corev1.PodTemplateSpec {
				if kind == "Deployment" {
					handler := &dpApplier{podAnnotations: annotations}
					handler.Read(manifest, nil, nil)
					return handler.dp.Spec.Template
				}
				handler := &dsApplier{podAnnotations: annotations}
				handler.Read(manifest, nil, nil)
				return handler.ds.Spec.Template
			}
			original := read(nil)
			if !reflect.DeepEqual(original.Annotations, map[string]string{"existing": "retained"}) {
				t.Fatalf("unselected workload annotations changed: %v", original.Annotations)
			}
			annotations := map[string]string{"certificate-generation": "first"}
			first := read(annotations)
			if first.Annotations["existing"] != "retained" || first.Annotations["certificate-generation"] != "first" {
				t.Fatalf("annotations not merged into pod template: %v", first.Annotations)
			}
			if !reflect.DeepEqual(first, read(annotations)) {
				t.Fatal("unchanged generation changes the pod template on restart")
			}
			annotations["certificate-generation"] = "second"
			second := read(annotations)
			if reflect.DeepEqual(first, second) || first.Annotations["certificate-generation"] != "first" {
				t.Fatal("renewal must change only the new pod template")
			}
		})
	}
}

func TestAnnotatePodTemplateWithoutAnnotations(t *testing.T) {
	template := &corev1.PodTemplateSpec{}
	annotatePodTemplate(template, nil)
	if template.Annotations != nil {
		t.Fatal("nil annotations must leave the template unchanged")
	}
	annotatePodTemplate(template, map[string]string{"generation": "one"})
	if template.Annotations["generation"] != "one" {
		t.Fatal("annotation missing")
	}
}

func TestApplyDeployment(t *testing.T) {
	const certGeneration = "microshift.openshift.io/certificate-generation"
	for _, tc := range []struct {
		name          string
		mutateLive    func(*appsv1.Deployment)
		mutateDesired func(*appsv1.Deployment)
		wantWrite     string
	}{
		{name: "unchanged with API defaults and status"},
		{name: "missing", wantWrite: "create"},
		{
			name: "live spec drift with unchanged hash",
			mutateLive: func(dp *appsv1.Deployment) {
				dp.Spec.Template.Spec.Containers[0].Image = "other-image:v2"
			},
			wantWrite: "update",
		},
		{
			name: "managed metadata drift",
			mutateLive: func(dp *appsv1.Deployment) {
				dp.Labels["managed"] = "wrong"
			},
			wantWrite: "update",
		},
		{
			name: "certificate generation changes the pod template",
			mutateDesired: func(dp *appsv1.Deployment) {
				dp.Spec.Template.Annotations[certGeneration] = "second"
			},
			wantWrite: "update",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			desired := &appsv1.Deployment{
				ObjectMeta: metav1.ObjectMeta{
					Name: "service-ca", Namespace: "openshift-service-ca",
					Labels: map[string]string{"managed": "correct"},
				},
				Spec: appsv1.DeploymentSpec{
					Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "service-ca"}},
					Template: corev1.PodTemplateSpec{
						ObjectMeta: metav1.ObjectMeta{
							Labels:      map[string]string{"app": "service-ca"},
							Annotations: map[string]string{certGeneration: "first"},
						},
						Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "service-ca", Image: "service-ca:v1"}}},
					},
				},
			}
			var objects []runtime.Object
			if tc.wantWrite != "create" {
				live := desired.DeepCopy()
				if err := resourceapply.SetSpecHashAnnotation(&live.ObjectMeta, live.Spec); err != nil {
					t.Fatal(err)
				}
				appdefaults.SetObjectDefaults_Deployment(live)
				live.Generation = 3
				live.ResourceVersion = "17"
				live.Annotations["external"] = "keep"
				live.Status.AvailableReplicas = 1
				if tc.mutateLive != nil {
					tc.mutateLive(live)
				}
				objects = append(objects, live)
			}
			if tc.mutateDesired != nil {
				tc.mutateDesired(desired)
			}

			client := fake.NewSimpleClientset(objects...)
			actual, changed, err := applyDeployment(t.Context(), client.AppsV1().Deployments(desired.Namespace), desired)
			if err != nil {
				t.Fatal(err)
			}
			wantVerbs := []string{"get"}
			if tc.wantWrite != "" {
				wantVerbs = append(wantVerbs, tc.wantWrite)
			}
			actions := client.Actions()
			verbs := make([]string, len(actions))
			for i, action := range actions {
				verbs[i] = action.GetVerb()
			}
			if !reflect.DeepEqual(verbs, wantVerbs) || changed != (tc.wantWrite != "") {
				t.Fatalf("got requests %v and changed=%t, want requests %v", verbs, changed, wantVerbs)
			}
			if got := actual.Spec.Template.Spec.Containers[0].Image; got != desired.Spec.Template.Spec.Containers[0].Image {
				t.Errorf("image drift not repaired: %q", got)
			}
			if got := actual.Labels["managed"]; got != desired.Labels["managed"] {
				t.Errorf("managed label drift not repaired: %q", got)
			}
			if got := actual.Spec.Template.Annotations[certGeneration]; got != desired.Spec.Template.Annotations[certGeneration] {
				t.Errorf("certificate generation not applied to pod template: %q", got)
			}
			if tc.wantWrite == "update" {
				if actual.Annotations["external"] != "keep" || actual.ResourceVersion != "17" {
					t.Errorf("update lost external annotation or resourceVersion: %v", actual.ObjectMeta)
				}
				if actual.Spec.Replicas != nil {
					t.Error("update submitted local comparison defaults instead of the desired spec")
				}
			}
		})
	}
}

func TestApplyDaemonSet(t *testing.T) {
	const certGeneration = "microshift.openshift.io/certificate-generation"
	for _, tc := range []struct {
		name      string
		wantWrite string
		drift     bool
		rotate    bool
	}{
		{name: "unchanged with API defaults and status"},
		{name: "missing", wantWrite: "create"},
		{name: "live image drift with unchanged hash", wantWrite: "update", drift: true},
		{name: "certificate generation changes the pod template", wantWrite: "update", rotate: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			desired := &appsv1.DaemonSet{
				ObjectMeta: metav1.ObjectMeta{Name: "dns-default", Namespace: "openshift-dns"},
				Spec: appsv1.DaemonSetSpec{
					Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "dns"}},
					Template: corev1.PodTemplateSpec{
						ObjectMeta: metav1.ObjectMeta{
							Labels:      map[string]string{"app": "dns"},
							Annotations: map[string]string{certGeneration: "first"},
						},
						Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "dns", Image: "dns:v1"}}},
					},
				},
			}
			var objects []runtime.Object
			if tc.wantWrite != "create" {
				live := desired.DeepCopy()
				if err := resourceapply.SetSpecHashAnnotation(&live.ObjectMeta, live.Spec); err != nil {
					t.Fatal(err)
				}
				appdefaults.SetObjectDefaults_DaemonSet(live)
				live.Generation = 3
				live.ResourceVersion = "17"
				live.Annotations["external"] = "keep"
				live.Status.NumberReady = 1
				if tc.drift {
					live.Spec.Template.Spec.Containers[0].Image = "other-dns:v2"
				}
				objects = append(objects, live)
			}
			if tc.rotate {
				desired.Spec.Template.Annotations[certGeneration] = "second"
			}

			client := fake.NewSimpleClientset(objects...)
			actual, changed, err := applyDaemonSet(t.Context(), client.AppsV1().DaemonSets(desired.Namespace), desired)
			if err != nil {
				t.Fatal(err)
			}
			wantVerbs := []string{"get"}
			if tc.wantWrite != "" {
				wantVerbs = append(wantVerbs, tc.wantWrite)
			}
			actions := client.Actions()
			verbs := make([]string, len(actions))
			for i, action := range actions {
				verbs[i] = action.GetVerb()
			}
			if !reflect.DeepEqual(verbs, wantVerbs) || changed != (tc.wantWrite != "") {
				t.Fatalf("got requests %v and changed=%t, want requests %v", verbs, changed, wantVerbs)
			}
			if got := actual.Spec.Template.Spec.Containers[0].Image; got != desired.Spec.Template.Spec.Containers[0].Image {
				t.Errorf("image drift not repaired: %q", got)
			}
			if got := actual.Spec.Template.Annotations[certGeneration]; got != desired.Spec.Template.Annotations[certGeneration] {
				t.Errorf("certificate generation not applied to pod template: %q", got)
			}
			if tc.wantWrite == "update" {
				if actual.Annotations["external"] != "keep" || actual.ResourceVersion != "17" {
					t.Errorf("update lost external annotation or resourceVersion: %v", actual.ObjectMeta)
				}
				if actual.Spec.UpdateStrategy.Type != "" {
					t.Error("update submitted local comparison defaults instead of the desired spec")
				}
			}
		})
	}
}
