# OSAC and AI Grid hand-over

Cluster: `ai-dev05`  
OSAC source commit: `720b65ca3` (`OSAC-7350: Complete MaaS WorkloadCluster API`)

## Installation

OSAC was installed on the existing OpenShift cluster through the installer Makefile's `install` flow. It deploys the `osac-deps`, `osac-infra`, and `osac` Helm releases. The install selected MaaS and the OSAC UI, and disabled unrelated OSAC services and controllers. It reused the cluster's cert-manager and used the existing AAP license archive because the installer requires the license Secret even with AAP disabled.

The retained session confirms the installer flow and deployed state, but not the exact original command line or the temporary feature-selection overlay (that overlay was removed). The command shape is:

```bash
make -C osac/osac-installer install \
  PLATFORM=openshift PROFILE=dev NS=osac \
  AAP_LICENSE_FILE=<path-to-existing-aap-license.zip>
```

The overlay is important: the stock `dev` values differ from this installation's feature selection. The installed Fulfillment Service, operator, and metering images were pinned to `sha-720b65c`; the UI used `latest`.

## UI login

OSAC UI: <https://osac-ui-osac.apps.ai-dev05.kni.syseng.devcluster.openshift.com/>

Cloud Provider Admin username: `admin`. Its password is the `admin-password` key in the Keycloak Secret (not `default-user-password`):

```bash
oc get secret keycloak-admin-credentials -n keycloak \
  -o jsonpath='{.data.admin-password}' | base64 -d
printf '\n'
```

## Build and use the OSAC CLI

Build the CLI from the same OSAC commit as the deployed WorkloadCluster API (`720b65ca3`), or from a newer checkout that includes that support:

```bash
cd osac
git checkout 720b65ca3
cd fulfillment-service
mkdir -p bin
go build -o bin/osac ./cmd/osac
./bin/osac describe workloadcluster --help
```

Use the locally built `bin/osac` for the login and query commands below. For a newer deployed OSAC version, check out that version's commit before building.

Log in to the private API using the same Cloud Provider Admin account. This keeps the password out of shell history:

```bash
cd osac/fulfillment-service
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
oc get configmap -n osac ca-bundle -o json \
  | jq -r '.data["bundle.pem"]' > "$work/osac-ca.pem"
oc get secret keycloak-admin-credentials -n keycloak \
  -o jsonpath='{.data.admin-password}' | base64 -d > "$work/osac-admin-password"
chmod 600 "$work/osac-admin-password"

./bin/osac login \
  https://fulfillment-internal-api-osac.apps.ai-dev05.kni.syseng.devcluster.openshift.com \
  --private \
  --ca-file "$work/osac-ca.pem" \
  --user admin \
  --password-file "$work/osac-admin-password"
```

Describe a WorkloadCluster by its registration name:

```bash
cd osac/fulfillment-service
./bin/osac describe workloadcluster <registration-name>
```

The private CLI currently has a WorkloadCluster `describe` command, but no generic list command. To list the projected Kubernetes CRs, use:

```bash
oc get workloadclusters -A
```

## Deployed images and AI Grid plugin

| Component | Image currently deployed |
|---|---|
| Fulfillment Service | `ghcr.io/osac-project/fulfillment-service:sha-720b65c` |
| OSAC operator | `ghcr.io/osac-project/osac-operator:sha-720b65c` |
| OSAC UI host | `ghcr.io/osac-project/osac-ui:latest` |
| Metering | `ghcr.io/osac-project/metering-service:sha-720b65c` |

The OSAC WorkloadCluster API and reconciliation code are in the Fulfillment Service and operator images above. Metering is unrelated to Grid support.

The AI Grid plugin is now deployed in namespace `osac` and registered with the OSAC UI. Open the OSAC UI and select **AI Grid** in the navigation. The plugin Route shares the OSAC UI host:

<https://osac-ui-osac.apps.ai-dev05.kni.syseng.devcluster.openshift.com/plugins/ai-grid-provider-console/>

For the browser, proxy, plugin backend, and Fulfillment request paths, see the UI flow diagram (`AI-Grid-UI-WorkloadCluster-flow.md`, kept in the change workspace, not this repository).

The plugin uses Fulfillment for WorkloadCluster inventory. Its `clusters` source is `fulfillment`, and `writesPaused: [clusters]` keeps it read-only for the initial verification. There are currently no WorkloadCluster resources in namespace `osac`, so the cluster page will be empty until registrations are projected into this Fulfillment instance.

### Plugin deployment details

The plugin chart is `osac/osac-ui/plugins/ai-grid/charts/ai-grid-provider-console`; it deploys the plugin's BFF and the AI Grid provider backend in one pod. The plugin frontend is built from the OSAC source tree at commit `52e928c36` and pushed to this cluster's internal image registry. The published `ghcr.io/ai-grid-cloud/ai-grid-provider-console:latest` was older than the WorkloadCluster routing change, so it was not used.

| Grid component | Image / source |
|---|---|
| Plugin BFF + frontend | `image-registry.openshift-image-registry.svc:5000/osac/ai-grid-provider-console:osac-52e928c` (digest `sha256:7cd04f4608c03bdff2a9a4765a0f1e7a347b26f16d58941a720e3170daf28f3d`) |
| AI Grid provider backend sidecar | `ghcr.io/ai-grid-cloud/ai-grid-provider-backend:sha-eb1acde5a4825a524b86ee774d2d3db6f444b17c` (pinned digest `sha256:70a937d52c9e08d738653cd43d6d887630ceac03e892090ba8dfee04cdf84226`) |
| Standalone OAuth proxy | Not deployed; plugin mode uses the OSAC UI login and proxy. |

The plugin chart's values set `console.plugin.enabled=true`, the OSAC Keycloak issuer and client ID, `console.plugin.apiRouting.clusters=fulfillment`, and `console.plugin.apiRouting.writesPaused=[clusters]`. The provider backend remains part of the chart for its provider-backed APIs; the WorkloadCluster screen calls the OSAC UI proxy at `/api/fulfillment` and does not use that backend. The chart's backend Keycloak Secret is `ai-grid-backend-keycloak`; its credentials were copied from the existing Keycloak admin Secret in-cluster and are not recorded here.

The OSAC UI was registered using the maintainer-documented `plugins` configuration shape. The live `osac` umbrella release's current chart does not match its installed values schema, and a dry-run showed it would change unrelated resources; therefore the plugin ConfigMap and UI Deployment were updated directly. The UI's API CA bundle was extended with the OpenShift service CA so its proxy can verify the plugin Service certificate. The `ui.plugins` entry and the `ui.api.fulfillment.certs.caBundle.configMap` setting that match these live settings are persisted in [instance-ai-grid-plugin.yaml](instance-ai-grid-plugin.yaml); see the [README](README.md) for how to apply them, or Helm may remove the plugin registration on the next upgrade.

The ai-dev07 ACM hub and its MaaS spokes are registered in this Fulfillment instance; the cluster list shows them through the `fulfillment` source. See [maas-hub-registration.md](maas-hub-registration.md) for the pieces and the verification commands. Cluster updates remain paused until the list and identity/status projection are verified.
