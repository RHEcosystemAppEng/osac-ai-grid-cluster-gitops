# MaaS Hub registration on the OSAC Fulfillment instance

How the ai-dev07 ACM hub and its MaaS spokes are connected to the dev05
Fulfillment instance as WorkloadClusters. The durable, reviewable half lives
in this repository (the `osac-fulfillment` app on the hub); the runtime
credentials are minted in-cluster and stored in the instance's secret vault.
Both halves are needed for the projection to work.

## The pieces

| Piece | Where | Managed how |
|---|---|---|
| `osac-fulfillment-observer` ServiceAccount + RBAC | dev07, namespace `osac-fulfillment` | Argo app [`apps/osac-fulfillment`](../../apps/osac-fulfillment) |
| Long-lived token Secret `osac-fulfillment-observer-token` | dev07, namespace `osac-fulfillment` | Minted by hand; a credential, never committed |
| Kubeconfig Secret `maas-hub-ai-dev07` (type kubeconfig) | dev05 Fulfillment secret vault | `osac create secret`, from the token above |
| WorkloadCluster `ai-dev07` (maas-hub) | dev05 Fulfillment | `osac create workloadcluster`, references the Secret |
| Spoke registrations | dev05 Fulfillment | Auto-discovered by the OSAC operator from the hub's ManagedClusters |

The Hub record the registration projects through (`hub`, namespace `osac`,
backed by the installer's `hub-access` ServiceAccount) is created by the
osac-installer; nothing here touches it.

## Registering the hub

The token Secret and kubeconfig must carry embedded credentials (inline token
and certificate-authority-data): both Fulfillment and the operator reject
kubeconfigs that reference local files, exec plugins or auth providers.

```bash
# 1. On the hub (dev07): mint the long-lived token for the observer
#    ServiceAccount. The app's Argo Application must have synced first.
oc apply -f - <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: osac-fulfillment-observer-token
  namespace: osac-fulfillment
  annotations:
    kubernetes.io/service-account.name: osac-fulfillment-observer
type: kubernetes.io/service-account-token
EOF

# 2. Build the kubeconfig from the token and the cluster CA the token
#    Secret carries, pointing at the hub's public API URL.
work=$(mktemp -d)
oc get secret osac-fulfillment-observer-token -n osac-fulfillment \
  -o jsonpath='{.data.token}' | base64 -d > "$work/token"
oc get secret osac-fulfillment-observer-token -n osac-fulfillment \
  -o jsonpath='{.data.ca\.crt}' | base64 -d > "$work/ca.crt"
printf 'apiVersion: v1\nkind: Config\nclusters:\n- cluster:\n    certificate-authority-data: %s\n    server: https://api.ai-dev07.kni.syseng.devcluster.openshift.com:6443\n  name: ai-dev07\ncontexts:\n- context:\n    cluster: ai-dev07\n    user: osac-fulfillment-observer\n  name: ai-dev07\ncurrent-context: ai-dev07\nusers:\n- name: osac-fulfillment-observer\n  user:\n    token: %s\n' \
  "$(base64 -w0 "$work/ca.crt")" "$(cat "$work/token")" > "$work/kubeconfig"
chmod -R 600 "$work"

# 3. Store it in the Fulfillment vault and register the hub.
#    Log in first: AI-Grid-OSAC-hand-over.md, "Build and use the OSAC CLI".
cat "$work/kubeconfig" | ./bin/osac create secret \
  --name maas-hub-ai-dev07 --type kubeconfig --from-file=kubeconfig=-
./bin/osac create workloadcluster \
  --name ai-dev07 --source-hub hub --types maas-hub --secret maas-hub-ai-dev07

rm -rf "$work"
```

Spokes need no manual registration: the OSAC operator discovers the hub's
ManagedClusters that carry `ai-grid/enabled=true` and a valid
`ai-grid/role` (ingress, inference or combined), and registers each as a
`spoke-<name>-<hash>` WorkloadCluster with the observed labels and the
`id.k8s.io` identity claim. To change a spoke's desired labels or acceptance,
edit its WorkloadCluster registration, not the ManagedCluster.

## Verifying

```bash
# Projected WorkloadCluster resources on dev05:
oc get workloadclusters -n osac

# Registrations and observed state through the private API:
./bin/osac get workloadcluster
./bin/osac describe workloadcluster <registration-name>
```

The hub registration reports `Available=True` ("MaaS Hub and ManagedCluster
watch are reachable"). Each spoke shows the identity claim, availability,
capacity, versions, provisioning state and its reconciled labels.

GPU inventory comes from ACM Search on the hub. If the cluster page lists
clusters without GPU details, check the hub's search API first: the operator
logs `ACM GPU inventory query failed` and retries every minute while Search
is unreachable.

## Rotating the token

Repeat step 1 with a new Secret name (or delete and re-create it), then
replace the vault Secret and patch the registration's `spec.secret` reference
or re-create both. The operator re-reads the Secret on its five-minute hub
health check; rotating under the same names needs no registration change.
