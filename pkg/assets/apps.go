package assets

import (
	"context"
	"fmt"
	"maps"

	embedded "github.com/openshift/microshift/assets"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apiequality "k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/serializer"
	appsclientv1 "k8s.io/client-go/kubernetes/typed/apps/v1"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
	"k8s.io/klog/v2"
	appdefaults "k8s.io/kubernetes/pkg/apis/apps/v1"

	"github.com/openshift/library-go/pkg/operator/resource/resourceapply"
	"github.com/openshift/library-go/pkg/operator/resource/resourcehelper"
	"github.com/openshift/library-go/pkg/operator/resource/resourcemerge"
)

var (
	appsScheme = scheme
	appsCodecs = serializer.NewCodecFactory(appsScheme)
)

func appsClient(kubeconfigPath string) *appsclientv1.AppsV1Client {
	restConfig, err := clientcmd.BuildConfigFromFlags("", kubeconfigPath)
	if err != nil {
		panic(err)
	}

	return appsclientv1.NewForConfigOrDie(rest.AddUserAgent(restConfig, "apps-agent"))
}

type dpApplier struct {
	Client         *appsclientv1.AppsV1Client
	dp             *appsv1.Deployment
	podAnnotations map[string]string
}

func (d *dpApplier) Read(objBytes []byte, render RenderFunc, params RenderParams) {
	var err error
	if render != nil {
		objBytes, err = render(objBytes, params)
		if err != nil {
			panic(err)
		}
	}
	obj, err := runtime.Decode(appsCodecs.UniversalDecoder(appsv1.SchemeGroupVersion), objBytes)
	if err != nil {
		panic(err)
	}
	d.dp = obj.(*appsv1.Deployment)
	annotatePodTemplate(&d.dp.Spec.Template, d.podAnnotations)
}

func (d *dpApplier) Handle(ctx context.Context) error {
	obj, changed, err := applyDeployment(ctx, d.Client.Deployments(d.dp.Namespace), d.dp)
	if err != nil {
		klog.ErrorS(err, "Failed to apply deployment asset", "actual", obj, "new", d.dp)
	} else if changed && len(d.podAnnotations) > 0 {
		klog.InfoS("Reconciled deployment pod annotations", "deployment", klog.KObj(d.dp), "annotations", d.podAnnotations)
	}
	return err
}

func applyDeployment(ctx context.Context, deployments appsclientv1.DeploymentInterface, desired *appsv1.Deployment) (*appsv1.Deployment, bool, error) {
	return applyAppsWorkload(ctx, deployments, desired, "Deployment",
		func(obj *appsv1.Deployment) (*metav1.ObjectMeta, *appsv1.DeploymentSpec) {
			return &obj.ObjectMeta, &obj.Spec
		},
		func(spec *appsv1.DeploymentSpec) appsv1.DeploymentSpec {
			var comparison appsv1.Deployment
			spec.DeepCopyInto(&comparison.Spec)
			appdefaults.SetObjectDefaults_Deployment(&comparison)
			return comparison.Spec
		})
}

type appsWorkload[Object any] interface {
	*Object
	runtime.Object
}

type appsWorkloadClient[T runtime.Object] interface {
	Get(ctx context.Context, name string, opts metav1.GetOptions) (T, error)
	Create(ctx context.Context, obj T, opts metav1.CreateOptions) (T, error)
	Update(ctx context.Context, obj T, opts metav1.UpdateOptions) (T, error)
}

func applyAppsWorkload[Object, Spec any, T appsWorkload[Object]](
	ctx context.Context, client appsWorkloadClient[T], desired T, kind string,
	fields func(T) (*metav1.ObjectMeta, *Spec), defaultedSpec func(*Spec) Spec,
) (T, bool, error) {
	required := *desired
	requiredMeta, requiredSpec := fields(T(&required))
	requiredMeta.Annotations = maps.Clone(requiredMeta.Annotations)
	if err := resourceapply.SetSpecHashAnnotation(requiredMeta, *requiredSpec); err != nil {
		return nil, false, err
	}

	live, err := client.Get(ctx, requiredMeta.Name, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		created, err := client.Create(ctx, T(&required), metav1.CreateOptions{})
		resourcehelper.ReportCreateEvent(assetsEventRecorder, T(&required), err)
		return created, true, err
	}
	if err != nil {
		return nil, false, err
	}

	liveMeta, liveSpec := fields(live)
	candidate := *live
	candidateMeta, candidateSpec := fields(T(&candidate))
	liveMeta.DeepCopyInto(candidateMeta)
	*candidateSpec = *requiredSpec
	metadataChanged := false
	resourcemerge.EnsureObjectMeta(&metadataChanged, candidateMeta, *requiredMeta)
	// Compare with API defaults, but let the server default the original
	// desired spec when an update is needed.
	if !metadataChanged && apiequality.Semantic.DeepEqual(*liveSpec, defaultedSpec(requiredSpec)) {
		return live, false, nil
	}

	if klog.V(2).Enabled() {
		klog.Infof("%s %q changes: %v", kind, requiredMeta.Namespace+"/"+requiredMeta.Name, resourceapply.JSONPatchNoError(live, T(&candidate)))
	}
	updated, err := client.Update(ctx, T(&candidate), metav1.UpdateOptions{})
	resourcehelper.ReportUpdateEvent(assetsEventRecorder, T(&required), err)
	return updated, true, err
}

type dsApplier struct {
	Client         *appsclientv1.AppsV1Client
	ds             *appsv1.DaemonSet
	podAnnotations map[string]string
}

func (d *dsApplier) Read(objBytes []byte, render RenderFunc, params RenderParams) {
	var err error
	if render != nil {
		objBytes, err = render(objBytes, params)
		if err != nil {
			panic(err)
		}
	}
	obj, err := runtime.Decode(appsCodecs.UniversalDecoder(appsv1.SchemeGroupVersion), objBytes)
	if err != nil {
		panic(err)
	}
	d.ds = obj.(*appsv1.DaemonSet)
	annotatePodTemplate(&d.ds.Spec.Template, d.podAnnotations)
}
func (d *dsApplier) Handle(ctx context.Context) error {
	_, changed, err := applyDaemonSet(ctx, d.Client.DaemonSets(d.ds.Namespace), d.ds)
	if err == nil && changed && len(d.podAnnotations) > 0 {
		klog.InfoS("Reconciled daemonset pod annotations", "daemonset", klog.KObj(d.ds), "annotations", d.podAnnotations)
	}
	return err
}

func applyDaemonSet(ctx context.Context, daemonSets appsclientv1.DaemonSetInterface, desired *appsv1.DaemonSet) (*appsv1.DaemonSet, bool, error) {
	return applyAppsWorkload(ctx, daemonSets, desired, "DaemonSet",
		func(obj *appsv1.DaemonSet) (*metav1.ObjectMeta, *appsv1.DaemonSetSpec) {
			return &obj.ObjectMeta, &obj.Spec
		},
		func(spec *appsv1.DaemonSetSpec) appsv1.DaemonSetSpec {
			var comparison appsv1.DaemonSet
			spec.DeepCopyInto(&comparison.Spec)
			appdefaults.SetObjectDefaults_DaemonSet(&comparison)
			return comparison.Spec
		})
}

func applyApps(ctx context.Context, apps []string, handler resourceHandler, render RenderFunc, params RenderParams) error {
	lock.Lock()
	defer lock.Unlock()

	for _, app := range apps {
		klog.Infof("Applying apps api %s", app)
		objBytes, err := embedded.Asset(app)
		if err != nil {
			return fmt.Errorf("error getting asset %s: %v", app, err)
		}
		handler.Read(objBytes, render, params)
		if err := handleWithRetry(ctx, handler, app); err != nil {
			klog.Warningf("Failed to apply apps api %s: %v", app, err)
			return err
		}
	}

	return nil
}

func ApplyDeployments(ctx context.Context, dps []string, render RenderFunc, params RenderParams, kubeconfigPath string, podAnnotations map[string]string) error {
	dp := &dpApplier{podAnnotations: podAnnotations}
	dp.Client = appsClient(kubeconfigPath)
	return applyApps(ctx, dps, dp, render, params)
}

func ApplyDaemonSets(ctx context.Context, apps []string, render RenderFunc, params RenderParams, kubeconfigPath string, podAnnotations map[string]string) error {
	ds := &dsApplier{podAnnotations: podAnnotations}
	ds.Client = appsClient(kubeconfigPath)
	return applyApps(ctx, apps, ds, render, params)
}

func annotatePodTemplate(template *corev1.PodTemplateSpec, annotations map[string]string) {
	for key, value := range annotations {
		if template.Annotations == nil {
			template.Annotations = make(map[string]string, len(annotations))
		}
		template.Annotations[key] = value
	}
}
