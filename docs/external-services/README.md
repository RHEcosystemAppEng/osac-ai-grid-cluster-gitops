# MaaS external services

MaaS depends on a database, an OIDC provider and a Redis. In production the user owns and operates these. This repository installs stand-ins for demos only.

## Demo install

Label one cluster `ai-grid/external-services=true` and apply `apps/external-services/application.yaml` on the hub. [apps/external-services](../../apps/external-services/README.md) then installs these on it:

| Service | Demo stand-in |
|---|---|
| Database | PostgreSQL through CloudNativePG, `maas-db` |
| OIDC provider | Keycloak |
| Redis for Limitador | `limitador-redis` |
| Secret delivery | External Secrets Operator |

These are not supported for production. They have no backup, sizing or upgrade plan here.

## What MaaS needs

| Service | Where MaaS reads it | Value |
|---|---|---|
| Database | Secret `redhat-ai-gateway-infra/maas-db-config` | `DB_CONNECTION_URL` and `DB_READ_CONNECTION_URL`, PostgreSQL URLs with `sslmode=require` |
| OIDC provider | The `issuerUrl` in the tenant Policy, [apps/rhoai/hub/02-ingress-clusters-policy.yaml](../../apps/rhoai/hub/02-ingress-clusters-policy.yaml) | The issuer URL, a client ID and an audience |
| Redis | Secret `kuadrant-system/limitador-redis`, key `URL`, which `Limitador/limitador` references | A `redis://` URL |

The tenant Policy copies the OSAC Keycloak client secret into
`models-as-a-service/tenant-demo-oidc-client` and references it from
`AITenant.spec.oidc.clientSecretRef`. The source is the runbook-minted
`maas-db/maas-osac-client-secret`; the issuer is configured in
`maas-db/maas-osac-oidc-config`. The demo Keycloak installed by this app is not
the MaaS issuer.

The MaaS Gateway listener hostname is `maas.<cluster-ingress-domain>`, where
the ingress domain starts with `apps.`. `apps/rhoai/values.yaml` owns the
`maas` prefix, and a target-cluster ConfigurationPolicy appends the cluster's
ingress domain to both listeners.
The demo Keycloak app's redirect-URI CronJob manages its own `tenant-demo`
client. It does not configure the OSAC-owned `maas-osac` client used by MaaS.

## Current limits

The demo database and Gateway hostnames are policy-driven. Policies write the
database Secret and Redis Secret. MaaS OIDC uses the configured OSAC issuer,
the runbook-minted client secret, and the realm CA minted into
`openshift-config/osac-federation-ca`. Using your own services means changing
those Policies. Nothing here has run against user-owned services.
