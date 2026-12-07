# Lab: enable Perses monitoring (console Monitoring page)

## Goal

Unblock the provider-console **Monitoring** page (Perses) so hub OAuth / BFF
silent login can be tested end-to-end on workerbm1.

## Why it was broken

| Layer | Status before |
|-------|----------------|
| Console `PERSES_*` + hubOAuth | Already set (#209) |
| Perses CRDs / `perses` Service | Missing — no COO |
| ACM `MultiClusterObservability` | OutOfSync — needs `ObjectBucketClaim` |
| ODF (provides OBC) | Stuck — two OperatorGroups in `openshift-storage` (LVMS + ODF chart) |

## What we enabled (lab)

1. Installed **Cluster Observability Operator** + `UIPlugin/monitoring` with
   `perses.enabled: true` → Perses operator + `Service/perses` in
   `openshift-cluster-observability-operator`.
2. Applied lab Prometheus `PersesDatasource` (thanos-querier) and the
   `ai-grid-o11y` PersesDashboards into `redhat-ods-monitoring`.
3. Applied `ScrapeConfig`s (RHOBS CRDs now present). Loki/OBC pieces still
   blocked on ODF.

Manifests: `docs/lab/manifests/coo-perses-monitoring.yaml`,
`docs/lab/manifests/perses-lab-prometheus-datasource.yaml`.

```bash
export KUBECONFIG=/root/rj_folder/secrets/ai-grid-hub-for-osac.kubeconfig
oc apply -f docs/lab/manifests/coo-perses-monitoring.yaml
# wait for CSV Succeeded + pods Running, then:
oc apply -f docs/lab/manifests/perses-lab-prometheus-datasource.yaml
# dashboards from chart:
oc apply -f charts/ai-grid-o11y/dashboards/
```

## How to test

1. Log into provider console as `provider-admin` (hub OAuth / osac).
2. Open **Monitoring** — BFF should obtain a hub token and call Perses.
3. Expect Cluster / Model Admin tabs from `PERSES_PROJECT=redhat-ods-monitoring`.

## Still blocked / follow-ups

- Full ACM MCO + usage-logs Loki need ODF: resolve duplicate OperatorGroup in
  `openshift-storage` (set ODF `operatorGroup.create=false` to reuse LVMS OG,
  or move LVMS). Until then leave COO installed by this lab path.
- If MCO later installs its own COO OperatorGroup, remove this lab Subscription
  first to avoid `TooManyOperatorGroups`.

## Cross-cluster URL (OSAC UI / remote BFF)

Perses on this hub is exposed by Route (lab):

- **URL:** `https://perses-openshift-cluster-observability-operator.apps.sno-01.workerbm1.example.com`
- **Project:** `redhat-ods-monitoring`

Put those on the **remote** provider-console Helm release (OSAC sno-01 BFF), not
the in-cluster `.svc` address. Unauthenticated `GET /api/v1/projects` → **401**
means the Route is up.

```bash
./docs/lab/manifests/apply-perses-route.sh
```
