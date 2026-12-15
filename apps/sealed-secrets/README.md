# Sealed Secrets on the hub

Argo CD installs the Bitnami Sealed Secrets controller on the ACM hub. Git
stores only `SealedSecret` ciphertext; the controller's private sealing key
stays in the hub Secret `sealed-secrets/sealed-secrets-key`. Back up that key
securely before relying on sealed manifests for recovery; without it, the hub
cannot decrypt existing SealedSecrets after a key loss.

The controller's API proxy binding for `system:authenticated` is disabled.
Fetch its public certificate through a local port-forward:

```sh
oc --kubeconfig="$HUB_KUBECONFIG" -n sealed-secrets \
  port-forward svc/sealed-secrets-controller 8080:8080
curl -fsS http://127.0.0.1:8080/v1/cert.pem -o /tmp/sealed-secrets-cert.pem
```

The OSAC Keycloak deployment owns the MaaS client secret at
`keycloak/keycloak-client-secrets`, key `maas-osac`. Its Route uses TLS
passthrough, so trust the CA from `keycloak/keycloak-tls-cert`, key `ca.crt`.
Seal both into the hub Secret `maas-db/maas-osac-client-secret`; do not print
or commit the source Secret. The following streams the client credential
through `jq` and `kubeseal` without writing plaintext to disk or the terminal:

```sh
OSAC_KUBECONFIG=/path/to/osac.kubeconfig
HUB_KUBECONFIG=/path/to/hub.kubeconfig
ca_bundle=$(oc --kubeconfig="$OSAC_KUBECONFIG" -n keycloak \
  get secret keycloak-tls-cert -o jsonpath='{.data.ca\.crt}' | base64 --decode)
test -n "$ca_bundle" || { echo 'OSAC Keycloak CA is empty' >&2; exit 1; }
oc --kubeconfig="$OSAC_KUBECONFIG" -n keycloak \
  get secret keycloak-client-secrets -o json |
  jq --arg ca "$ca_bundle" '
    if .data["maas-osac"] == null then error("missing maas-osac client secret") else . end |
    {apiVersion:"v1",kind:"Secret",
     metadata:{name:"maas-osac-client-secret",namespace:"maas-db"},
     type:"Opaque",data:{clientSecret:.data["maas-osac"],"ca.crt":($ca|@base64)}}' |
  kubeseal --cert /tmp/sealed-secrets-cert.pem --scope strict --format yaml \
    > apps/rhoai/hub/00-maas-osac-client-secret.yaml
unset ca_bundle
```

Add the Argo sync-wave annotation `argocd.argoproj.io/sync-wave: "2"` to the
SealedSecret's top-level metadata before committing it. Commit only that
ciphertext manifest. The MaaS Policy reads the decrypted hub Secret and copies
the client credential to the RHOAI tenant namespace; the CA feeds Authorino and
the MaaS trust bundle. The issuer URL is configured separately in
`maas-db/maas-osac-oidc-config`.
