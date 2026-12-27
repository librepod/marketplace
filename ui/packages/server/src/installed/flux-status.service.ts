import { Injectable, Logger, OnModuleInit } from '@nestjs/common';
import {
  KubeConfig,
  CustomObjectsApi,
  AppsV1Api,
  CoreV1Api,
  type V1Pod,
  type V1PodList,
} from '@kubernetes/client-node';
import type { AppStatus, FluxCondition } from './installed.types';

interface Kustomization {
  status?: {
    conditions?: FluxCondition[];
    inventory?: { entries?: Array<{ id: string }> };
  };
}

interface HelmReleaseRef {
  name: string;
  namespace: string;
}

/** Waiting reasons a pod does not recover from by itself: broken, not starting. */
const STUCK_REASONS = new Set([
  'CrashLoopBackOff',
  'ImagePullBackOff',
  'CreateContainerConfigError',
  'InvalidImageName',
]);

/** HelmReleases a Kustomization applied; inventory ids are `<ns>_<name>_<group>_<Kind>`. */
function helmReleasesIn(k: Kustomization): HelmReleaseRef[] {
  return (k.status?.inventory?.entries ?? [])
    .map((e) => e.id.split('_'))
    .filter(
      ([, , group, kind]) =>
        group === 'helm.toolkit.fluxcd.io' && kind === 'HelmRelease',
    )
    .map(([namespace, name]) => ({ name, namespace }));
}

function isStuck(pod: V1Pod): boolean {
  return [
    ...(pod.status?.initContainerStatuses ?? []),
    ...(pod.status?.containerStatuses ?? []),
  ].some((c) => STUCK_REASONS.has(c.state?.waiting?.reason ?? ''));
}

@Injectable()
export class FluxStatusService implements OnModuleInit {
  private readonly logger = new Logger(FluxStatusService.name);
  private customObjectsApi!: CustomObjectsApi;
  private appsApi!: AppsV1Api;
  private coreApi!: CoreV1Api;

  onModuleInit(): void {
    const kc = new KubeConfig();
    if (process.env.KUBERNETES_SERVICE_HOST) {
      kc.loadFromCluster();
    } else {
      kc.loadFromDefault();
    }
    this.customObjectsApi = kc.makeApiClient(CustomObjectsApi);
    this.appsApi = kc.makeApiClient(AppsV1Api);
    this.coreApi = kc.makeApiClient(CoreV1Api);
  }

  /**
   * Derive an app's health from Flux.
   * - User app (no opts): look up the marketplace-installed object by the
   *   `marketplace.io/app=<name>` label (Kustomization, then HelmRelease).
   * - System app ({ systemKustomization }): look up the cluster's platform
   *   Kustomization BY NAME (it has no marketplace label).
   */
  async getStatusFor(
    appName: string,
    opts?: { systemKustomization?: string },
  ): Promise<AppStatus> {
    if (opts?.systemKustomization) {
      return this.getStatusOfNamedKustomization(opts.systemKustomization);
    }
    return this.getStatusOfMarketplaceApp(appName);
  }

  private async getStatusOfMarketplaceApp(appName: string): Promise<AppStatus> {
    const labelSelector = `marketplace.io/app=${appName}`;
    try {
      const kustResp = await this.customObjectsApi.listNamespacedCustomObject({
        group: 'kustomize.toolkit.fluxcd.io',
        version: 'v1',
        namespace: 'flux-system',
        plural: 'kustomizations',
        labelSelector,
      });
      const kustItems = (kustResp as any).items ?? [];
      if (kustItems.length > 0) {
        const k = kustItems[0] as Kustomization;
        return this.statusWithHelmWorkloads(
          k.status?.conditions ?? [],
          helmReleasesIn(k),
        );
      }

      const helmResp = await this.customObjectsApi.listNamespacedCustomObject({
        group: 'helm.toolkit.fluxcd.io',
        version: 'v2',
        namespace: 'flux-system',
        plural: 'helmreleases',
        labelSelector,
      });
      const helmItems = (helmResp as any).items ?? [];
      if (helmItems.length > 0) {
        const hr = helmItems[0] as {
          metadata: HelmReleaseRef;
          status?: { conditions?: FluxCondition[] };
        };
        return this.statusWithHelmWorkloads(hr.status?.conditions ?? [], [
          hr.metadata,
        ]);
      }

      return 'installing'; // CRD not found yet — propagation lag after Gogs commit
    } catch (error: unknown) {
      const message = error instanceof Error ? error.message : String(error);
      this.logger.warn(`k8s API unreachable for ${appName}, returning installing: ${message}`);
      return 'installing';
    }
  }

  private async getStatusOfNamedKustomization(name: string): Promise<AppStatus> {
    try {
      const resp = (await this.customObjectsApi.getNamespacedCustomObject({
        group: 'kustomize.toolkit.fluxcd.io',
        version: 'v1',
        namespace: 'flux-system',
        plural: 'kustomizations',
        name,
      })) as Kustomization;
      return await this.statusWithHelmWorkloads(
        resp.status?.conditions ?? [],
        helmReleasesIn(resp),
      );
    } catch (error: unknown) {
      const message = error instanceof Error ? error.message : String(error);
      this.logger.warn(`k8s API unreachable for system kustomization ${name}, returning installing: ${message}`);
      return 'installing';
    }
  }

  /**
   * Flux's Ready, then the workloads the given HelmReleases rendered: Flux's
   * own health check stops at the HelmRelease, which stays Ready while its
   * pods crash (#459). A failed workload read keeps Flux's answer.
   */
  private async statusWithHelmWorkloads(
    conditions: FluxCondition[],
    releases: HelmReleaseRef[],
  ): Promise<AppStatus> {
    const status = this.deriveStatusFromConditions(conditions);
    if (status !== 'running' || releases.length === 0) return status;
    try {
      const unready = (
        await Promise.all(
          releases.map((r) => this.podsOfUnreadyWorkloads(r.name, r.namespace)),
        )
      ).flat();
      if (unready.some((pods) => pods.items.some(isStuck))) return 'error';
      return unready.length > 0 ? 'installing' : status;
    } catch (error: unknown) {
      const message = error instanceof Error ? error.message : String(error);
      this.logger.warn(
        `Helm workload read failed, keeping Flux's status: ${message}`,
      );
      return status;
    }
  }

  /** Pods of the release's workloads that are not at their replica count. */
  private async podsOfUnreadyWorkloads(
    name: string,
    namespace: string,
  ): Promise<V1PodList[]> {
    // helm-controller stamps these labels on every object it renders (not on pods).
    const labelSelector = `helm.toolkit.fluxcd.io/name=${name},helm.toolkit.fluxcd.io/namespace=${namespace}`;
    const [deployments, statefulSets, daemonSets] = await Promise.all([
      this.appsApi.listDeploymentForAllNamespaces({ labelSelector }),
      this.appsApi.listStatefulSetForAllNamespaces({ labelSelector }),
      this.appsApi.listDaemonSetForAllNamespaces({ labelSelector }),
    ]);
    const unready = [
      ...deployments.items.filter(
        (w) => (w.status?.availableReplicas ?? 0) < (w.spec?.replicas ?? 1),
      ),
      ...statefulSets.items.filter(
        (w) => (w.status?.readyReplicas ?? 0) < (w.spec?.replicas ?? 1),
      ),
      ...daemonSets.items.filter(
        (w) =>
          (w.status?.numberAvailable ?? 0) <
          (w.status?.desiredNumberScheduled ?? 0),
      ),
    ];
    // Unready is normal while pods start (reboot, restart, upgrade): only a pod
    // that cannot recover by itself turns the app to error.
    return Promise.all(
      unready.flatMap((w) => {
        const matchLabels = w.spec?.selector?.matchLabels;
        // shortcut: a matchExpressions-only selector reads as installing, never error; handle it if a chart ships one
        if (!matchLabels || !w.metadata?.namespace) return [];
        return [
          this.coreApi.listNamespacedPod({
            namespace: w.metadata.namespace,
            labelSelector: Object.entries(matchLabels)
              .map(([k, v]) => `${k}=${v}`)
              .join(','),
          }),
        ];
      }),
    );
  }

  private deriveStatusFromConditions(conditions: FluxCondition[]): AppStatus {
    const ready = conditions.find((c) => c.type === 'Ready');
    const reconciling = conditions.find((c) => c.type === 'Reconciling');
    if (ready?.status === 'True') return 'running';
    // Ready=False must beat Reconciling=True: a degraded object that is also
    // retrying should read as Error, not a forever-yellow "Installing".
    if (ready?.status === 'False') return 'error';
    if (reconciling?.status === 'True') return 'installing';
    return 'installing';
  }
}
