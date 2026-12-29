# OSAC install on the AI Grid lab's management cluster

The OSAC platform deployed on the lab's management cluster hosts the real
`osac` Keycloak realm the AI Grid federates to, and runs the AI Grid
provider-console plugin inside the OSAC UI. This directory is the durable
record of the pieces that live outside this repository's Argo apps:

- [`AI-Grid-OSAC-hand-over.md`](AI-Grid-OSAC-hand-over.md) — the install and
  hand-over record: how OSAC was deployed, the deployed images, login notes,
  and the plugin deployment details.
- [`instance-ai-grid-plugin.yaml`](instance-ai-grid-plugin.yaml) — the `osac`
  umbrella-release values that persist the AI Grid plugin registration.
- [`maas-hub-registration.md`](maas-hub-registration.md) — how the ai-dev07
  ACM hub and its MaaS spokes are registered as WorkloadClusters in this
  Fulfillment instance: the hub-side `osac-fulfillment` app, the vault
  Secret, and the registration and verification commands.

## Why the values file exists

The plugin's BFF and frontend are deployed by their own Helm release (chart
`osac-ui/plugins/ai-grid/charts/ai-grid-provider-console` in the OSAC source
tree), but the plugin *registration* — ConfigMap `osac-ui-plugins` and the UI
deployment's plugin-CA mount — belongs to the umbrella `osac` release. Those
two were first wired directly on the cluster. The release's stored values did
not know about them, so its next upgrade would have removed both.
`instance-ai-grid-plugin.yaml` makes the stored values match the live state.

## Applying the values

With the installer (matches how the release was originally installed):

```bash
make -C osac/osac-installer install-osac PLATFORM=openshift PROFILE=dev NS=osac \
  AAP_LICENSE_FILE=<path-to-existing-aap-license.zip> \
  INSTANCE_VALUES_EXTRA="-f $(pwd)/docs/osac-dev05/instance-ai-grid-plugin.yaml"
```

Or against the live release directly:

```bash
helm upgrade osac osac/osac-installer/charts/osac -n osac \
  --reuse-values --take-ownership \
  -f docs/osac-dev05/instance-ai-grid-plugin.yaml --dry-run
```

`--take-ownership` is needed once: the plugin ConfigMap was originally applied
by hand, so it carries no Helm ownership labels. After the first successful
upgrade the release owns it and the flag is no longer required.

Check the dry-run diff before applying: it must show **no removal** of ConfigMap
`osac-ui-plugins` and no change of the UI deployment's `api-ca-bundle` volume
away from `osac-ui-plugin-ca`. The release was installed at an OSAC commit
whose chart schema has since moved; a full upgrade may render unrelated
resources differently, so review the whole diff, not just the plugin pieces.
