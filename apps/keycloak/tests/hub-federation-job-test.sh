#!/usr/bin/env bash
# Runs the osac-hub-federation Job's script offline against a stubbed oc and
# a local TLS discovery server: both input modes (lab and production), the
# IdP merge patch, the admin binding, and the grids hand-off (OAuthClient +
# osac-grid-entry Secret, secret kept across reruns). Needs curl, python3
# with PyYAML, and openssl.
set -Eeuo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP_DIR=$(mktemp -d)
SERVER_PID=""
trap '[[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$TMP_DIR"' EXIT
export TMP_DIR

# ---- extract the Job's command script from the component -----------------
python3 - "$HERE/../components/examples/osac-hub-federation.yaml" "$TMP_DIR/job.sh" <<'PYEOF'
import re, sys
src = open(sys.argv[1]).read()
m = re.search(r'command:\n\s+- /bin/bash\n\s+- -c\n\s+- \|\n(.*?)(?=^\S|\Z)', src, re.S | re.M)
if not m:
    sys.exit('no command block found in the Job')
lines = m.group(1).split('\n')
base = min(len(l) - len(l.lstrip()) for l in lines if l.strip())
open(sys.argv[2], 'w').write('\n'.join(l[base:] if l.strip() else '' for l in lines) + '\n')
PYEOF
bash -n "$TMP_DIR/job.sh"

# ---- a local HTTPS "realm" for the discovery preflight -------------------
openssl req -x509 -newkey rsa:2048 -keyout "$TMP_DIR/tls.key" -out "$TMP_DIR/tls.crt" \
  -days 1 -nodes -subj '/CN=127.0.0.1' \
  -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
export PORT
python3 - <<'PYEOF' &
import http.server, json, os, ssl
port = int(os.environ['PORT'])
tmp = os.environ['TMP_DIR']
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"issuer": f"https://127.0.0.1:{port}/realms/osac"}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *_):
        pass
srv = http.server.HTTPServer(('127.0.0.1', port), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(f'{tmp}/tls.crt', f'{tmp}/tls.key')
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PYEOF
SERVER_PID=$!
up=false
for _ in $(seq 1 50); do
  if curl -fsS --cacert "$TMP_DIR/tls.crt" -o /dev/null \
    "https://127.0.0.1:$PORT/.well-known/openid-configuration" 2>/dev/null; then
    up=true; break
  fi
  sleep 0.2
done
[[ "$up" == true ]] || { echo "discovery server did not come up" >&2; exit 1; }

# ---- the stubbed oc -------------------------------------------------------
# Scenario knobs (exported by the runs below): LAB_HUB_OAUTH,
# PROD_HUB_OAUTH, EXISTING_PROXY_SECRET. The stub's behavior is keyed on the
# arguments; secrets pass through files or the environment, never argv.
mkdir -p "$TMP_DIR/bin" "$TMP_DIR/capture"
cat > "$TMP_DIR/bin/oc" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/oc.log"
progress_file="$TMP_DIR/progressing"
touch "$progress_file"
count=0
apply() {
  local dest
  dest="$TMP_DIR/capture/$(printf '%03d' "$(ls "$TMP_DIR/capture" | wc -l)")-apply"
  cat > "$dest"
}
case "$*" in
  "get clusteroperator authentication"*)
    if [[ "$*" == *Progressing* ]]; then
      # True on the first poll, False after: the script must see the roll.
      count=$(wc -l < "$progress_file")
      echo x >> "$progress_file"
      [[ "$count" -eq 0 ]] && echo True || echo False
    else
      echo True
    fi
    ;;
  *"route keycloak"*)
    echo "127.0.0.1:$PORT" ;;
  *"secret keycloak-secrets"*)
    echo "$LAB_HUB_OAUTH" | base64 ;;
  *"configmap router-ca"*|*"configmap osac-federation-ca"*)
    if [[ "$*" == *create* ]]; then
      # --from-file=ca.crt=/dev/stdin --dry-run -o yaml: wrap stdin.
      cat > "$TMP_DIR/ca-passthrough"
      printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: osac-federation-ca\n  namespace: openshift-config\ndata:\n  ca.crt: |\n'
      sed 's/^/    /' "$TMP_DIR/ca-passthrough"
    else
      cat "$TMP_DIR/tls.crt"
    fi ;;
  *"secret osac-federation"*)
    echo "$PROD_HUB_OAUTH" | base64 ;;
  *"oauth cluster -o json"*)
    cat "$TMP_DIR/oauth.json" ;;
  *"patch oauth cluster"*)
    cp "${@: -1}" "$TMP_DIR/capture/oauth-patch.json" ;;
  "get clusterrole "*)
    ;;
  *"route ai-grid-provider-console"*)
    echo "console.apps.test-grid.example.com" ;;
  *"ingresses.config cluster"*)
    echo "apps.test-grid.example.com" ;;
  *"-oauth"*)
    # The proxy client's kept secret: not found unless the scenario sets one.
    if [[ -n "${EXISTING_PROXY_SECRET:-}" ]]; then
      echo "$EXISTING_PROXY_SECRET" | base64
    else
      exit 1
    fi ;;
  *"apply"*)
    apply ;;
  *)
    echo "STUB: unhandled: $*" >&2; exit 3 ;;
esac
STUB
chmod +x "$TMP_DIR/bin/oc"

# The oauth object the merge patch starts from: one foreign provider that
# must survive.
cat > "$TMP_DIR/oauth.json" <<'JSON'
{"apiVersion":"config.openshift.io/v1","kind":"OAuth","metadata":{"name":"cluster"},
 "spec":{"identityProviders":[
   {"name":"ldap-corp","type":"LDAP","ldap":{},"mappingMethod":"claim"}]}}
JSON

run_job() {
  rm -rf "$TMP_DIR/capture"; mkdir -p "$TMP_DIR/capture"; : > "$TMP_DIR/oc.log"
  : > "$TMP_DIR/progressing"
  PATH="$TMP_DIR/bin:$PATH" bash "$TMP_DIR/job.sh"
}

# ===========================================================================
echo "== production mode + grids emission =="
export LAB_HUB_OAUTH="lab-should-not-be-used" PROD_HUB_OAUTH="handed-off-secret"
export EXISTING_PROXY_SECRET=""

OSAC_ISSUER="https://127.0.0.1:$PORT/realms/osac" \
OSAC_ADMIN_ROLE="custom-provider-admin" OSAC_ADMIN_GROUP="custom-admins" \
OSAC_ADMIN_BINDING="custom-binding" OSAC_PROXY_CLIENT="custom-proxy" \
GRID_ID="test-grid" \
OSAC_PROXY_REDIRECTS="https://ui.osac.example.com/api/grids/test-grid/callback http://localhost:5173/api/grids/test-grid/callback" \
JOB_NAMESPACE="maas-db" \
  run_job

python3 - "$TMP_DIR" <<'PYEOF'
import json, os, sys, glob, yaml
tmp = sys.argv[1]
def find(kind, name):
    for f in sorted(glob.glob(f'{tmp}/capture/*-apply')):
        d = yaml.safe_load(open(f))
        if isinstance(d, dict) and d.get('kind') == kind and d.get('metadata', {}).get('name') == name:
            return d
    return None

# The IdP merge: one osac entry, the foreign provider preserved.
patch = json.load(open(f'{tmp}/capture/oauth-patch.json'))
idps = patch['spec']['identityProviders']
assert [p['name'] for p in idps] == ['ldap-corp', 'osac'], idps
osac = idps[1]
assert osac['openID']['issuer'] == f"https://127.0.0.1:{os.environ['PORT']}/realms/osac", \
    osac['openID']['issuer']
assert osac['openID']['clientID'] == 'openshift-oauth-osac'
assert osac['openID']['clientSecret']['name'] == 'osac-federation'
assert osac['openID']['ca']['name'] == 'osac-federation-ca'
assert osac['openID']['claims']['groups'] == ['groups']

# Production mode consumes: nothing minted into openshift-config.
assert find('Secret', 'osac-federation') is None, \
    'production mode must not mint the osac-federation secret'
assert find('ConfigMap', 'osac-federation-ca') is None, \
    'production mode must not copy the router CA'

# The admin binding is parameterized.
d = find('ClusterRoleBinding', 'custom-binding')
assert d is not None, 'custom binding missing'
assert d['roleRef']['name'] == 'custom-provider-admin', d['roleRef']
assert d['subjects'][0]['name'] == 'custom-admins', d['subjects']

# The proxy OAuthClient: both redirects, grantMethod auto, a minted secret.
d = find('OAuthClient', 'custom-proxy')
assert d is not None, 'OAuthClient custom-proxy missing'
assert d['grantMethod'] == 'auto'
assert d['redirectURIs'] == ['https://ui.osac.example.com/api/grids/test-grid/callback',
                             'http://localhost:5173/api/grids/test-grid/callback'], d['redirectURIs']
assert len(d['secret']) == 64, 'minted secret should be 64 hex chars'
minted = d['secret']

# The grids entry: the shape ui.grids.existingSecret expects.
d = find('Secret', 'osac-grid-entry')
assert d is not None, 'osac-grid-entry missing'
entry = json.loads(d['stringData']['grids.json'])
assert entry == {'grids': [{
    'id': 'test-grid',
    'hubURL': 'https://console.apps.test-grid.example.com',
    'oauthURL': 'https://oauth-openshift.apps.test-grid.example.com',
    'clientID': 'custom-proxy',
    'clientSecret': minted,
    'idp': 'osac',
}]}, entry

# The keeper secret holds the same value for the next rerun.
d = find('Secret', 'custom-proxy-oauth')
assert d is not None, 'keeper secret missing'
assert d['stringData']['clientSecret'] == minted

open(f'{tmp}/minted-secret', 'w').write(minted)
print('production mode + grids: OK')
PYEOF

# ===========================================================================
echo "== rerun keeps the proxy secret =="
export EXISTING_PROXY_SECRET="$(cat "$TMP_DIR/minted-secret")"

OSAC_ISSUER="https://127.0.0.1:$PORT/realms/osac" \
OSAC_PROXY_CLIENT="custom-proxy" \
GRID_ID="test-grid" \
OSAC_PROXY_REDIRECTS="https://ui.osac.example.com/api/grids/test-grid/callback" \
JOB_NAMESPACE="maas-db" \
  run_job

python3 - "$TMP_DIR" <<'PYEOF'
import json, sys, glob, yaml
tmp = sys.argv[1]
def find(kind, name):
    for f in sorted(glob.glob(f'{tmp}/capture/*-apply')):
        d = yaml.safe_load(open(f))
        if isinstance(d, dict) and d.get('kind') == kind and d.get('metadata', {}).get('name') == name:
            return d
    return None
minted = open(f'{tmp}/minted-secret').read()
d = find('OAuthClient', 'custom-proxy')
assert d is not None and d['secret'] == minted, 'rerun must reuse the kept secret'
d = find('Secret', 'osac-grid-entry')
assert json.loads(d['stringData']['grids.json'])['grids'][0]['clientSecret'] == minted
print('secret reuse: OK')
PYEOF

# ===========================================================================
echo "== lab mode =="
export LAB_HUB_OAUTH="generated-lab-secret" EXISTING_PROXY_SECRET=""
# Empty the scenario-1 overrides: the Job's ${VAR:-default} falls back.
OSAC_ISSUER="" OSAC_ADMIN_ROLE="" OSAC_ADMIN_GROUP="" OSAC_ADMIN_BINDING="" \
OSAC_PROXY_CLIENT="" GRID_ID="" OSAC_PROXY_REDIRECTS="" \
JOB_NAMESPACE="maas-db" \
  run_job

python3 - "$TMP_DIR" <<'PYEOF'
import json, os, sys, glob, yaml
tmp = sys.argv[1]
def find(kind, name):
    for f in sorted(glob.glob(f'{tmp}/capture/*-apply')):
        d = yaml.safe_load(open(f))
        if isinstance(d, dict) and d.get('kind') == kind and d.get('metadata', {}).get('name') == name:
            return d
    return None

# Lab mode mints: the secret from keycloak-secrets lands in openshift-config.
d = find('Secret', 'osac-federation')
assert d is not None and d['stringData']['clientSecret'] == 'generated-lab-secret', d
assert d['metadata']['namespace'] == 'openshift-config'
# ...and the router CA is copied.
d = find('ConfigMap', 'osac-federation-ca')
assert d is not None and d['metadata']['namespace'] == 'openshift-config'
assert 'BEGIN CERTIFICATE' in d['data']['ca.crt']

# The issuer came from the local route, not a handed-off value.
patch = json.load(open(f'{tmp}/capture/oauth-patch.json'))
osac = [p for p in patch['spec']['identityProviders'] if p['name'] == 'osac'][0]
assert osac['openID']['issuer'] == f"https://127.0.0.1:{os.environ['PORT']}/realms/osac", \
    osac['openID']

# The default binding names are back.
d = find('ClusterRoleBinding', 'ai-grid-osac-provider-admin')
assert d is not None and d['roleRef']['name'] == 'ai-grid-provider-admin'

# No grids emission without GRID_ID: no OAuthClient, no entry.
assert find('OAuthClient', 'ai-grid-proxy') is None, 'grids emission must be off without GRID_ID'
assert find('Secret', 'osac-grid-entry') is None
print('lab mode: OK')
PYEOF

echo "ALL OK"
