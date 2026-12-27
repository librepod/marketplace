import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { Test, TestingModule } from '@nestjs/testing';
import { FluxStatusService } from './flux-status.service';

// Mock @kubernetes/client-node before importing FluxStatusService
// to avoid loadFromCluster() / loadFromDefault() errors in test env
const mockListNamespacedCustomObject = vi.fn();
const mockGetNamespacedCustomObject = vi.fn();
const mockListDeployments = vi.fn();
const mockListStatefulSets = vi.fn();
const mockListDaemonSets = vi.fn();
const mockListPods = vi.fn();
vi.mock('@kubernetes/client-node', () => ({
  KubeConfig: vi.fn().mockImplementation(() => ({
    loadFromCluster: vi.fn(),
    loadFromDefault: vi.fn(),
    makeApiClient: vi.fn().mockReturnValue({
      listNamespacedCustomObject: mockListNamespacedCustomObject,
      getNamespacedCustomObject: mockGetNamespacedCustomObject,
      listDeploymentForAllNamespaces: mockListDeployments,
      listStatefulSetForAllNamespaces: mockListStatefulSets,
      listDaemonSetForAllNamespaces: mockListDaemonSets,
      listNamespacedPod: mockListPods,
    }),
  })),
  CustomObjectsApi: vi.fn(),
  AppsV1Api: vi.fn(),
  CoreV1Api: vi.fn(),
}));

/** A Ready Kustomization whose inventory holds HelmRelease gatus/gatus. */
const READY_WITH_HELM = {
  status: {
    conditions: [{ type: 'Ready', status: 'True' }],
    inventory: {
      entries: [
        { id: 'gatus_gatus_helm.toolkit.fluxcd.io_HelmRelease' },
        { id: 'gatus_gatus-config__ConfigMap' },
      ],
    },
  },
};

/** A Ready HelmRelease labelled for a marketplace app, as the API lists it. */
const HELM_RELEASE_READY = {
  items: [
    {
      metadata: { name: 'open-webui', namespace: 'flux-system' },
      status: { conditions: [{ type: 'Ready', status: 'True' }] },
    },
  ],
};

/** A Deployment rendered by Helm with `available` of 1 replica up. */
function deployment(available: number) {
  return {
    metadata: { name: 'gatus', namespace: 'gatus' },
    spec: { replicas: 1, selector: { matchLabels: { app: 'gatus' } } },
    status: { availableReplicas: available },
  };
}

function podWaiting(reason: string, init = false) {
  const statuses = [{ name: 'c', state: { waiting: { reason } } }];
  return {
    status: init
      ? { initContainerStatuses: statuses }
      : { containerStatuses: statuses },
  };
}

describe('FluxStatusService', () => {
  let service: FluxStatusService;
  let module: TestingModule;

  function makeConditions(conditions: Array<{ type: string; status: string }>) {
    return {
      items: [{ status: { conditions } }],
    };
  }

  beforeEach(async () => {
    vi.clearAllMocks();
    for (const m of [
      mockListDeployments,
      mockListStatefulSets,
      mockListDaemonSets,
      mockListPods,
    ]) {
      m.mockReset().mockResolvedValue({ items: [] });
    }
    module = await Test.createTestingModule({
      providers: [FluxStatusService],
    }).compile();

    service = module.get<FluxStatusService>(FluxStatusService);
    await module.init();
  });

  afterEach(async () => {
    await module.close();
  });

  it('should be defined', () => {
    expect(service).toBeDefined();
  });

  describe('getStatusFor(appName)', () => {
    it('returns "running" when Kustomization has Ready=True (BACK-03)', async () => {
      mockListNamespacedCustomObject.mockResolvedValueOnce(
        makeConditions([{ type: 'Ready', status: 'True' }]),
      );

      const status = await service.getStatusFor('vaultwarden');

      expect(status).toBe('running');
    });

    it('returns "installing" when Kustomization has Reconciling=True (BACK-03)', async () => {
      mockListNamespacedCustomObject.mockResolvedValueOnce(
        makeConditions([{ type: 'Reconciling', status: 'True' }]),
      );

      const status = await service.getStatusFor('vaultwarden');

      expect(status).toBe('installing');
    });

    it('returns "error" when Kustomization has Ready=False (BACK-03)', async () => {
      mockListNamespacedCustomObject.mockResolvedValueOnce(
        makeConditions([{ type: 'Ready', status: 'False' }]),
      );

      const status = await service.getStatusFor('vaultwarden');

      expect(status).toBe('error');
    });

    it('returns "installing" when Kustomization CRD not found, HelmRelease also not found (BACK-03)', async () => {
      // Both queries return empty items list (propagation lag)
      mockListNamespacedCustomObject.mockResolvedValue({ items: [] });

      const status = await service.getStatusFor('vaultwarden');

      expect(status).toBe('installing');
    });

    it('falls back to HelmRelease when no Kustomization found, returns running (BACK-03)', async () => {
      // First call (Kustomization) returns empty
      mockListNamespacedCustomObject.mockResolvedValueOnce({ items: [] });
      // Second call (HelmRelease) returns Ready=True
      mockListNamespacedCustomObject.mockResolvedValueOnce(HELM_RELEASE_READY);

      const status = await service.getStatusFor('open-webui');

      expect(status).toBe('running');
    });

    it('follows a direct HelmRelease into its workloads too (#459)', async () => {
      mockListNamespacedCustomObject
        .mockResolvedValueOnce({ items: [] })
        .mockResolvedValueOnce(HELM_RELEASE_READY);
      mockListDeployments.mockResolvedValueOnce({ items: [deployment(0)] });
      mockListPods.mockResolvedValueOnce({
        items: [podWaiting('CrashLoopBackOff')],
      });

      expect(await service.getStatusFor('open-webui')).toBe('error');
      expect(mockListDeployments).toHaveBeenCalledWith({
        labelSelector:
          'helm.toolkit.fluxcd.io/name=open-webui,helm.toolkit.fluxcd.io/namespace=flux-system',
      });
    });

    it('returns "installing" on k8s API error (graceful degradation) (BACK-03)', async () => {
      mockListNamespacedCustomObject.mockRejectedValueOnce(new Error('ECONNREFUSED'));

      const status = await service.getStatusFor('vaultwarden');

      expect(status).toBe('installing');
    });

    it('queries using label selector marketplace.io/app={appName} (BACK-03)', async () => {
      mockListNamespacedCustomObject.mockResolvedValue({ items: [] });

      await service.getStatusFor('vaultwarden');

      expect(mockListNamespacedCustomObject).toHaveBeenCalledWith(
        expect.objectContaining({
          labelSelector: 'marketplace.io/app=vaultwarden',
        }),
      );
    });

    it('queries kustomize.toolkit.fluxcd.io/v1 Kustomizations first (BACK-03)', async () => {
      mockListNamespacedCustomObject.mockResolvedValue({ items: [] });

      await service.getStatusFor('vaultwarden');

      const firstCall = mockListNamespacedCustomObject.mock.calls[0][0];
      expect(firstCall.group).toBe('kustomize.toolkit.fluxcd.io');
      expect(firstCall.version).toBe('v1');
      expect(firstCall.plural).toBe('kustomizations');
    });

    it('queries helm.toolkit.fluxcd.io/v2 HelmReleases as fallback (BACK-03)', async () => {
      mockListNamespacedCustomObject.mockResolvedValue({ items: [] });

      await service.getStatusFor('vaultwarden');

      const secondCall = mockListNamespacedCustomObject.mock.calls[1][0];
      expect(secondCall.group).toBe('helm.toolkit.fluxcd.io');
      expect(secondCall.version).toBe('v2');
      expect(secondCall.plural).toBe('helmreleases');
    });

    it('Ready=False beats Reconciling=True (precedence fix)', async () => {
      mockListNamespacedCustomObject.mockResolvedValueOnce(
        makeConditions([
          { type: 'Ready', status: 'False' },
          { type: 'Reconciling', status: 'True' },
        ]),
      );

      const status = await service.getStatusFor('vaultwarden');

      expect(status).toBe('error');
    });

    it('Ready=True with Reconciling=True resolves to running', async () => {
      mockListNamespacedCustomObject.mockResolvedValueOnce(
        makeConditions([
          { type: 'Ready', status: 'True' },
          { type: 'Reconciling', status: 'True' },
        ]),
      );

      const status = await service.getStatusFor('vaultwarden');

      expect(status).toBe('running');
    });
  });

  // #459: the HelmRelease stays Ready while the pods Helm created crash, so a
  // Ready Kustomization is followed into the workloads its HelmReleases rendered.
  describe('Helm-rendered workloads behind a Ready Kustomization', () => {
    beforeEach(() => {
      mockListNamespacedCustomObject.mockResolvedValueOnce({
        items: [READY_WITH_HELM],
      });
    });

    it('selects workloads by the helm-controller origin labels', async () => {
      mockListDeployments.mockResolvedValueOnce({ items: [deployment(1)] });

      expect(await service.getStatusFor('gatus')).toBe('running');
      const selector =
        'helm.toolkit.fluxcd.io/name=gatus,helm.toolkit.fluxcd.io/namespace=gatus';
      for (const m of [
        mockListDeployments,
        mockListStatefulSets,
        mockListDaemonSets,
      ]) {
        expect(m).toHaveBeenCalledWith({ labelSelector: selector });
      }
      expect(mockListPods).not.toHaveBeenCalled();
    });

    it('returns "error" when an unready workload has a pod in CrashLoopBackOff (init container)', async () => {
      mockListDeployments.mockResolvedValueOnce({ items: [deployment(0)] });
      mockListPods.mockResolvedValueOnce({
        items: [podWaiting('CrashLoopBackOff', true)],
      });

      expect(await service.getStatusFor('gatus')).toBe('error');
      expect(mockListPods).toHaveBeenCalledWith({
        namespace: 'gatus',
        labelSelector: 'app=gatus',
      });
    });

    it('returns "installing" while an unready workload\'s pods are still starting', async () => {
      mockListDeployments.mockResolvedValueOnce({ items: [deployment(0)] });
      mockListPods.mockResolvedValueOnce({
        items: [podWaiting('ContainerCreating')],
      });

      expect(await service.getStatusFor('gatus')).toBe('installing');
    });

    it('checks StatefulSets by ready and DaemonSets by available counts', async () => {
      mockListStatefulSets.mockResolvedValueOnce({
        items: [
          {
            metadata: { namespace: 'gatus' },
            spec: { replicas: 1, selector: { matchLabels: { a: 'b' } } },
            status: { readyReplicas: 0 },
          },
        ],
      });
      mockListDaemonSets.mockResolvedValueOnce({
        items: [
          {
            metadata: { namespace: 'gatus' },
            spec: { selector: { matchLabels: { c: 'd' } } },
            status: { desiredNumberScheduled: 1, numberAvailable: 0 },
          },
        ],
      });
      mockListPods
        .mockResolvedValueOnce({ items: [podWaiting('ContainerCreating')] })
        .mockResolvedValueOnce({ items: [podWaiting('ImagePullBackOff')] });

      expect(await service.getStatusFor('gatus')).toBe('error');
      expect(mockListPods).toHaveBeenCalledTimes(2);
    });

    it('keeps Flux\'s "running" when the workload read fails (e.g. RBAC)', async () => {
      mockListDeployments.mockRejectedValueOnce(new Error('forbidden'));

      expect(await service.getStatusFor('gatus')).toBe('running');
    });
  });

  describe('getStatusFor(appName, { systemKustomization })', () => {
    it('follows the named Kustomization into its Helm workloads too', async () => {
      mockGetNamespacedCustomObject.mockResolvedValueOnce(READY_WITH_HELM);
      mockListDeployments.mockResolvedValueOnce({ items: [deployment(0)] });
      mockListPods.mockResolvedValueOnce({
        items: [podWaiting('CrashLoopBackOff')],
      });

      expect(
        await service.getStatusFor('gatus', { systemKustomization: 'gatus' }),
      ).toBe('error');
    });

    it('queries the named Kustomization and returns running when Ready=True', async () => {
      mockGetNamespacedCustomObject.mockResolvedValueOnce({
        status: { conditions: [{ type: 'Ready', status: 'True' }] },
      });

      // nfs-provisioner's Flux object is named "storage"
      const status = await service.getStatusFor('nfs-provisioner', {
        systemKustomization: 'storage',
      });

      expect(status).toBe('running');
      expect(mockGetNamespacedCustomObject).toHaveBeenCalledWith(
        expect.objectContaining({
          group: 'kustomize.toolkit.fluxcd.io',
          version: 'v1',
          namespace: 'flux-system',
          plural: 'kustomizations',
          name: 'storage',
        }),
      );
      // Must NOT use the marketplace label query for system apps.
      expect(mockListNamespacedCustomObject).not.toHaveBeenCalled();
    });

    it('returns installing on k8s error (graceful degradation)', async () => {
      mockGetNamespacedCustomObject.mockRejectedValueOnce(new Error('ECONNREFUSED'));

      const status = await service.getStatusFor('frp-operator', {
        systemKustomization: 'frp-operator',
      });

      expect(status).toBe('installing');
    });
  });
});
