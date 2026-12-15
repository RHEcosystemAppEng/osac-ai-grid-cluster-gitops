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

The `maas-osac` client secret is read from the OSAC Keycloak admin UI. The
`keycloak-client-secrets` Secret contains automation clients and does not have
a `maas-osac` key. Enter the saved client secret only at the hidden prompt
below; do not print or commit it. The Keycloak Route uses TLS passthrough, so
also include the CA from `keycloak/keycloak-tls-cert`, key `ca.crt`. Seal both
into the hub Secret `maas-db/maas-osac-client-secret`.

```sh
OSAC_KUBECONFIG=/path/to/osac.kubeconfig
HUB_KUBECONFIG=/path/to/hub.kubeconfig
oc --kubeconfig="$OSAC_KUBECONFIG" -n keycloak \
  get secret keycloak-tls-cert -o jsonpath='{.data.ca\.crt}' | base64 --decode \
  > /tmp/osac-keycloak-ca.crt
test -s /tmp/osac-keycloak-ca.crt || { echo 'OSAC Keycloak CA is empty' >&2; exit 1; }
read -r -s -p 'Enter the saved maas-osac client secret: ' maas_osac_client_secret
printf '\n'
printf '%s' "$maas_osac_client_secret" |
  python3 -c 'import base64,json,sys; secret=sys.stdin.buffer.read(); ca=open("/tmp/osac-keycloak-ca.crt","rb").read(); print(json.dumps({"apiVersion":"v1","kind":"Secret","metadata":{"name":"maas-osac-client-secret","namespace":"maas-db"},"type":"Opaque","data":{"clientSecret":base64.b64encode(secret).decode(),"ca.crt":base64.b64encode(ca).decode()}}))' |
  kubeseal --cert /tmp/sealed-secrets-cert.pem --scope strict --format yaml \
    > apps/rhoai/hub/00-maas-osac-client-secret.yaml
unset maas_osac_client_secret
```

Add the Argo sync-wave annotation `argocd.argoproj.io/sync-wave: "2"` to the
SealedSecret's top-level metadata before committing it. Commit only that
ciphertext manifest. The MaaS Policy reads the decrypted hub Secret and copies
the client credential to the RHOAI tenant namespace; the CA feeds Authorino and
the MaaS trust bundle. The issuer URL is configured separately in
`maas-db/maas-osac-oidc-config`.
