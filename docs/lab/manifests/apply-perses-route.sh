#!/usr/bin/env bash
# Apply Perses Route on the ACM hub with reencrypt destination CA.
set -euo pipefail
NS=openshift-cluster-observability-operator
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
oc apply -f "$ROOT/docs/lab/manifests/perses-route.yaml"
CA=$(oc get cm openshift-service-ca.crt -n "$NS" -o jsonpath='{.data.service-ca\.crt}')
# Merge destinationCACertificate without clobbering other tls fields
oc get route perses -n "$NS" -o json | \
  python3 -c '
import json,sys,os
r=json.load(sys.stdin)
r.setdefault("spec",{}).setdefault("tls",{})["destinationCACertificate"]=os.environ["CA"]
# strip status/resourceVersion noise for apply
for k in ("status","managedFields"):
  r.pop(k, None)
md=r.get("metadata",{})
for k in ("resourceVersion","uid","creationTimestamp","generation","managedFields"):
  md.pop(k, None)
json.dump(r, sys.stdout)
' | CA="$CA" oc apply -f -
echo "Perses URL: https://$(oc get route perses -n "$NS" -o jsonpath='{.spec.host}')"
