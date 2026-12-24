# Bare metal

The [getting started](../README.md) steps apply unchanged: a hub, then
clusters, then models. This page lists what a site without a cloud provider
must bring, which inputs it declares, and what has been qualified. Every
command and file here exists in this repository; nothing is specific to one
lab.

## Qualified configuration

Tested end to end on three OpenShift 4.22 clusters (one combined hub, one
inference site, one second ingress site) with ACM 2.17, a RHOAI 3.6 nightly
build, the default OVN-Kubernetes network, a host-network default ingress
controller, LVM Storage for block volumes and OpenShift Data Foundation's
NooBaa for object storage. That deployment ran the fixes this guide relies on
in their original form; the procedure as written here (the chart-based usage
logs and the per-site inputs) has not been exercised end to end yet.
Not qualified: IPv6 or dual-stack, other network plugins, single-node
OpenShift, a hub on managed OpenShift mixed with bare-metal sites, GPU models.
A dedicated hub with three GPU sites (OpenShift 4.22, ACM 2.17, RHOAI 3.6,
single-node clusters) has reached tenant inference routed across sites,
token rate limits and usage metering with the steps on this page; it is not
qualified.

## What a site must bring

Beyond the [dependencies](../README.md#dependencies):

- **DNS.** Every site's router names must answer `A` queries, and `AAAA`
  queries must return either an address or `NOERROR` with an empty answer; an
  `AAAA` answered with `NXDOMAIN` makes the grid operator's lookups fail (see
  [cluster onboarding](../cluster-onboarding/README.md)). An ingress or combined
  site also needs `maas.apps.<cluster>.<domain>` answering with the MaaS
  gateway's own LoadBalancer address (`oc -n openshift-ingress get gateway
  maas-default-gateway -o jsonpath='{.status.addresses[0].value}'`): the
  `*.apps` wildcard points at the router, which answers MaaS requests with 503.
- **A load balancer for the gateways the site's role needs** (the MaaS
  gateway on an ingress or combined site, the serving gateway where models
  run): an existing one is fine; a site without one declares an L2 range and
  gets MetalLB (below). Submariner's gateways default to a LoadBalancer Service
  (`loadBalancerEnable: true` in `apps/acm/submariner/values.yaml`); a
  deployment without one sets it to `false` in that file, in its fork, before
  the hub's first sync, and the gateway nodes must then be reachable from the
  other sites on their own addresses and Submariner's tunnel ports. Size an L2
  range for every LoadBalancer Service the cluster gets: on a combined site the
  MaaS and serving gateways, the grid operator's `grid-operator-signals` and
  `grid-operator-swim`, and Submariner's gateway (5); on an inference site the
  same without the MaaS gateway (4); on a hub that runs ODF, NooBaa's `s3`, `sts`,
  `iam` and `vectors` plus Submariner's gateway (5). Leave one or two spare. The
  hub takes its range as the same label on its `local-cluster` ManagedCluster;
  without one its Submariner gateway stays `<pending>` and no site connects.
- **Block storage** with a default StorageClass (LVM Storage or equivalent)
  for RHOAI monitoring, the MaaS database replica, Prometheus and the usage
  logs; **object storage** with an ObjectBucketClaim class (NooBaa) on the
  hub: the hub's Thanos requires a claim (its bridge Job writes the Secret from
  it); the usage logs take a claim or, alternatively, an existing S3 Secret.
- **Registry credentials** for the RHOAI and model images, given to the
  bootstrap script; the hub's pull-secret policy merges them into every site's
  global pull secret with the hub's values winning.

## Site inputs

All inputs are ManagedCluster labels or small files next to the app that
reads them; nothing identifies a site in a shared file.

| Input | Where | When |
|---|---|---|
| `ai-grid/enabled`, `ai-grid/role` | ManagedCluster labels | Every site ([cluster onboarding](../cluster-onboarding/README.md)). |
| `ai-grid/metallb-pool=<first>-<last>` | ManagedCluster label | A site without a load balancer; more pools or an existing operator in `apps/metallb/values-<cluster>.yaml`, committed before the label ([MetalLB](../../../apps/metallb/README.md)). |
| `ai-grid/platform-namespaces=true` | ManagedCluster label | Only managed OpenShift, whose platform owns the Loki operator namespace; not on bare metal. |
| `ai-grid/platform-cert-manager=true` | ManagedCluster label | Only a site that already runs the platform's cert-manager Operator, before the role label ([cluster onboarding](../cluster-onboarding/README.md#what-the-site-must-provide)). |
| `ai-grid/machine-network=<cidr with _>` | ManagedCluster label | Only where the provider gateway sees peers as node machine addresses. On the qualified path (OVN-Kubernetes, host-network router) peers arrive from the router node's management address, which the ingress policy group admits; [cluster onboarding](../cluster-onboarding/README.md) says how to observe the path. |
| `lokiStack.storageClassName` | `values/hub/ai-grid-o11y/values.yaml` | The hub, before the usage-logs store syncs. The chart's default is `gp3-csi`; on any other platform the store's volumes stay Pending and usage metering has nowhere to write ([usage logs](../../../apps/ai-grid-usage-logs/README.md)). A volume's class can't be changed later. |
| Console backend's Keycloak URL | `KEYCLOAK_BACKEND_URL` to `apps/console/create-secrets.sh` | When the backend cannot trust the ingress CA ([console](../../../apps/console/README.md)). |

## Deployment order

1. Hub: [hub onboarding](../hub-onboarding/README.md). On a fresh cluster the
   bootstrap script waits for the default Argo CD instance before applying
   anything (`ARGOCD_READY_TIMEOUT_SECONDS`), and the catalog refresh Job's
   deadline is derived from its waits. Commit `lokiStack.storageClassName` in
   `values/hub/ai-grid-o11y/values.yaml` with the hub's block class before the
   first sync.
2. Sites: import, then label `ai-grid/enabled`; add the MetalLB label (with
   its values file first, if any), then the role. The MaaS home's ingress CA
   reaches Authorino and the TAC proxy through ACM once the home's Keycloak
   Route exists; onboard tenants after that.
3. Models: [AI project onboarding](../ai-project-onboarding/README.md).

## Sizing

Bare-metal clusters carry the platform services a cloud would otherwise host,
so size them for those as well as for models:

- **Capacity.** Measured requests on OpenShift 4.22 with ACM 2.17 and RHOAI 3.6:
  a dedicated hub with observability, ODF and the usage-log store about 31 CPU
  and 69 GiB; a combined site about 16 CPU and 35 GiB before models; an
  inference site about 14 CPU and 22 GiB before models. An undersized hub leaves
  NooBaa Pending, so the acm Application never reaches the governance add-ons
  and no site gets its policies.
- **Pods per node.** Those counts were 289 pods on the hub, 215 on a combined
  site and 188 on an inference site. When the platform runs on few nodes (a
  compact or single-node cluster), a node can pass the kubelet's default of
  250: new pods stay Pending with `Too many pods`, on the hub including
  cluster-proxy's second replica, and Argo CD loses the sites. Raise the limit,
  at install time as an extra manifest (no reboot) or afterwards (one reboot
  per node):

  ```yaml
  apiVersion: machineconfiguration.openshift.io/v1
  kind: KubeletConfig
  metadata:
    name: set-max-pods
  spec:
    machineConfigPoolSelector:
      matchLabels:
        pools.operator.machineconfiguration.openshift.io/master: ""
    kubeletConfig:
      maxPods: 500
  ```

  Target the `worker` pool instead where workers run the workloads.
- **LVM Storage on the hub.** Label `local-cluster`
  `ai-grid/odf-operatorgroup=existing` as soon as it registers, before ODF's
  Application is generated ([dedicated hub](../hub-onboarding/README.md#dedicated-hub)).

## Verification

The [getting started](../README.md#verification) checks, plus:

- `apps/maas-db/check-read-alias.sh <hub kubeconfig> <MaaS site kubeconfig>...`
  reports every MaaS site's read endpoint ready with an authenticated read.
- The gateways the role needs hold an address: the MaaS gateway on an ingress
  or combined site, the serving gateway where models run, from the site's pool
  or its own load balancer (`oc -n openshift-ingress get svc`).
- The hub's Thanos holds the site's grid series once the collection
  ScrapeConfigs are registered (`apps/acm/manifests/observability/README.md`):
  `grid_collection_up{cluster="<site>"}` in the hub's Grafana explore view.

## Upgrading and rolling back

- The read-endpoint switch (`maas-read-r`) deploys after the alias has
  reconciled everywhere; the gate above is the check
  ([maas-db](../../../apps/maas-db/README.md)).
- A managed-OpenShift hub carries `ai-grid/platform-namespaces=true` before
  taking a revision with that label; bare-metal clusters need nothing.
- Withdrawing collection: registration policy out of Git first, then the
  addon entries, then the ScrapeConfigs (`apps/acm/manifests/observability/README.md`).
- MetalLB handover: the operator objects are never pruned; pools are, while
  the label is set ([MetalLB](../../../apps/metallb/README.md)).
- Rolling back a chart revision keeps object identities (the usage-logs chart
  renders the names its manifests had); a LokiStack volume class cannot be
  changed in place.
