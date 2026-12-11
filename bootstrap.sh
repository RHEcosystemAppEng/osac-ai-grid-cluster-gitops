#!/bin/bash
set -e
# Bootstrap a cluster to be managed by this repo
# Per https://docs.redhat.com/en/documentation/red_hat_openshift_gitops/1.22/html/installing_gitops/installing-openshift-gitops#installing-gitops-operator-using-cli_installing-openshift-gitops
# BOOTSTRAP_PROFILE=dedicated-hub installs a hub that runs no Grid or RHOAI workloads.
profile="${BOOTSTRAP_PROFILE:-}"
case "$profile" in
  ""|dedicated-hub) ;;
  *) echo "ERROR: unknown BOOTSTRAP_PROFILE ${profile}." >&2; exit 1 ;;
esac
# The dedicated-hub root installs cert-manager from apps/cert-manager, with its own
# OperatorGroup in cert-manager-operator. OLM can't install into a namespace with two
# OperatorGroups, so on a hub that already runs cert-manager both the platform's and
# the library's stop being managed. Refuse before any write. Only the library's own
# OperatorGroup, tracked by Argo CD's cert-manager Application, is allowed, so a rerun
# passes. The platform's CLI install uses the same name, so the name alone isn't enough.
check_no_other_cert_manager() {
  local ogs csvs other="" og label tracking ns csv copied library=false
  if ! ogs=$(oc get operatorgroups.operators.coreos.com -n cert-manager-operator \
      -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.labels.app\.kubernetes\.io/instance}{"|"}{.metadata.annotations.argocd\.argoproj\.io/tracking-id}{"\n"}{end}') ||
    ! csvs=$(oc get clusterserviceversions.operators.coreos.com -A \
      -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.metadata.labels.olm\.copiedFrom}{"\n"}{end}'); then
    echo "ERROR: can't read OperatorGroups and ClusterServiceVersions to check for an existing cert-manager (oc's error is above). Log in as cluster-admin and run it again; nothing was changed." >&2
    return 1
  fi
  while IFS='|' read -r og label tracking; do
    [ -n "$og" ] || continue
    if [ "$og" = openshift-cert-manager-operator ] && { [ "$label" = cert-manager ] || [ "${tracking%%:*}" = cert-manager ]; }; then
      library=true
    else
      other="OperatorGroup cert-manager-operator/${og}"
    fi
  done <<<"$ogs"
  if [ -z "$other" ] && [ "$library" = false ]; then
    while IFS='|' read -r ns csv copied; do
      case "$csv" in cert-manager-operator.*) [ -n "$copied" ] || { other="ClusterServiceVersion ${ns}/${csv}"; break; } ;; esac
    done <<<"$csvs"
  fi
  if [ -n "$other" ]; then
    echo "ERROR: this hub already runs cert-manager (${other}). The dedicated-hub root installs its own, and OLM fails both. To keep the hub's cert-manager, delete the line '- path: apps/cert-manager/application.yaml' from bootstrap/dedicated-hub/applicationset.yaml in your fork, commit and push it to the branch the hub tracks, and run this again. Nothing was changed." >&2
    return 1
  fi
}
# A fork whose dedicated-hub root leaves out apps/cert-manager uses the hub's own cert-manager,
# such as the platform's, which can also issue the cluster's ingress and API certificates.
# grid-bootstrap still needs a running one, and OLM at most one OperatorGroup in its namespace.
# On a hub where this repository installed cert-manager before, its Argo CD Application recreates
# what it installed until Argo removes it, which it does once the root change is pushed.
check_platform_cert_manager() {
  local crd ready argo app="" ogs og label tracking names="" count=0 library="" hint
  if ! crd=$(oc get customresourcedefinitions.apiextensions.k8s.io certificates.cert-manager.io --ignore-not-found -o name) ||
    ! ready=$(oc get deployments -A -l app.kubernetes.io/name=cert-manager -o jsonpath='{range .items[*]}{.status.readyReplicas}{"\n"}{end}') ||
    ! argo=$(oc get customresourcedefinitions.apiextensions.k8s.io applications.argoproj.io --ignore-not-found -o name) ||
    { [ -n "$argo" ] && ! app=$(oc get applications.argoproj.io cert-manager -n openshift-gitops --ignore-not-found -o name); } ||
    ! ogs=$(oc get operatorgroups.operators.coreos.com -n cert-manager-operator \
      -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.labels.app\.kubernetes\.io/instance}{"|"}{.metadata.annotations.argocd\.argoproj\.io/tracking-id}{"\n"}{end}'); then
    echo "ERROR: can't read cert-manager's CRD, Deployments and OperatorGroups or the Argo CD cert-manager Application (oc's error is above). Log in as cluster-admin and run it again; nothing was changed." >&2
    return 1
  fi
  if [ -z "$crd" ]; then
    echo "ERROR: bootstrap/dedicated-hub/applicationset.yaml doesn't install cert-manager, and this hub has no cert-manager (no certificates.cert-manager.io CRD). Restore its apps/cert-manager/application.yaml line, or install the cert-manager Operator. Nothing was changed." >&2
    return 1
  fi
  if ! grep -qE '^[1-9]' <<<"$ready"; then
    echo "ERROR: bootstrap/dedicated-hub/applicationset.yaml doesn't install cert-manager, and this hub has its CRDs but no cert-manager controller ready (no ready Deployment labelled app.kubernetes.io/name=cert-manager). Restore its apps/cert-manager/application.yaml line, or install the cert-manager Operator. Nothing was changed." >&2
    return 1
  fi
  if [ -n "$app" ]; then
    echo "ERROR: Application openshift-gitops/cert-manager still exists, so Argo CD keeps installing this repository's cert-manager. Push the root change to the branch the hub tracks, wait until Argo CD removes that Application, and run this again. Nothing was changed." >&2
    return 1
  fi
  while IFS='|' read -r og label tracking; do
    [ -n "$og" ] || continue
    count=$((count + 1)); names="${names:+${names}, }cert-manager-operator/${og}"
    if [ "$label" = cert-manager ] || [ "${tracking%%:*}" = cert-manager ]; then library="cert-manager-operator/${og}"; fi
  done <<<"$ogs"
  if [ "$count" -gt 1 ]; then
    hint=""
    [ -z "$library" ] || hint=" Delete OperatorGroup ${library}, which this repository's cert-manager Application created, and run this again."
    echo "ERROR: cert-manager-operator has ${count} OperatorGroups (${names}); OLM needs exactly one.${hint} Nothing was changed." >&2
    return 1
  fi
}
if [ "$profile" = dedicated-hub ]; then
  root=bootstrap/dedicated-hub/applicationset.yaml
  [ -r "$root" ] || { echo "ERROR: can't read ${root}; run bootstrap.sh from the repository's top directory. Nothing was changed." >&2; exit 1; }
  # Any uncommented mention counts as installing cert-manager, so an unusual spelling fails safe.
  if grep -qE '^[^#]*apps/cert-manager/application\.yaml' "$root"; then
    check_no_other_cert_manager
  else
    check_platform_cert_manager
  fi
fi

oc apply -f bootstrap/namespace.yaml
oc apply -f bootstrap/gitops-operator-group.yaml
oc apply -f bootstrap/openshift-gitops-sub.yaml

echo "Waiting for OpenShift GitOps CRDs..."
wait_for_crd() {
  local crd="$1"
  for _ in $(seq 1 120); do
    # A just-created CRD has no status.conditions yet, which oc wait reports as an error.
    if oc get "customresourcedefinitions.apiextensions.k8s.io/${crd}" >/dev/null 2>&1 &&
      oc wait --for=condition=Established "customresourcedefinitions.apiextensions.k8s.io/${crd}" --timeout=1m 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  echo "ERROR: timed out waiting for CRD ${crd}." >&2
  return 1
}

wait_for_crd applications.argoproj.io
wait_for_crd applicationsets.argoproj.io

# The default Argo CD instance appears shortly after the operator's CRDs register; wait for it
# (ARGOCD_READY_TIMEOUT_SECONDS, default 600; ARGOCD_POLL_SECONDS, default 5) before applying into it.
echo "Waiting for the openshift-gitops Argo CD instance..."
wait_for_argocd() {
  timeout="${ARGOCD_READY_TIMEOUT_SECONDS:-600}"
  poll="${ARGOCD_POLL_SECONDS:-5}"
  deadline=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$deadline" ]; do
    remaining=$((deadline - SECONDS)); [ "$remaining" -gt 0 ] || break
    request_timeout=30; [ "$request_timeout" -gt "$remaining" ] && request_timeout=$remaining
    if phase=$(oc --request-timeout="${request_timeout}s" -n openshift-gitops get argocd openshift-gitops -o jsonpath='{.status.phase}' 2>/dev/null) \
      && [ "$phase" = Available ] && [ "$SECONDS" -lt "$deadline" ]; then
      return 0
    fi
    remaining=$((deadline - SECONDS)); [ "$remaining" -gt 0 ] || break
    if [ "$poll" -lt "$remaining" ]; then sleep "$poll"; else sleep "$remaining"; fi
  done
  echo "ERROR: argocd/openshift-gitops not Available after ${timeout}s; set ARGOCD_READY_TIMEOUT_SECONDS to wait longer." >&2
  return 1
}
wait_for_argocd

# Under ACM load the application controller can be OOM-killed before it syncs gitops-config, which is
# what sets its memory. Apply the same controller resources here, read from that manifest so it stays
# the one source of the values, before the root ApplicationSet starts the fan-out.
patch_argocd_controller_resources() {
  local manifest=apps/gitops-config/manifests/argocd.yaml resources
  # The ai-grid.dev/read label only exists in --local's stdout; it is never applied to the live CR.
  resources=$(KUBECONFIG=/dev/null oc label --local -f "$manifest" ai-grid.dev/read=true \
    -o jsonpath='{.spec.controller.resources}')
  if [ -z "$resources" ]; then
    echo "ERROR: no spec.controller.resources in ${manifest}." >&2
    return 1
  fi
  echo "Setting the Argo CD application controller's resources from ${manifest}..."
  oc patch argocd openshift-gitops -n openshift-gitops --type merge \
    -p "{\"spec\":{\"controller\":{\"resources\":${resources}}}}"
}
patch_argocd_controller_resources

# The patch only changes the CR; the GitOps operator then rolls the controller's StatefulSet. Wait
# (ARGOCD_CONTROLLER_TIMEOUT_SECONDS, default 600) until its pod template carries the manifest's memory
# limit and the rollout is done, so the fan-out doesn't start on the old limit.
wait_for_argocd_controller_resources() {
  local manifest=apps/gitops-config/manifests/argocd.yaml sts=openshift-gitops-application-controller want got
  timeout="${ARGOCD_CONTROLLER_TIMEOUT_SECONDS:-600}"
  poll="${ARGOCD_POLL_SECONDS:-5}"
  deadline=$((SECONDS + timeout))
  want=$(KUBECONFIG=/dev/null oc label --local -f "$manifest" ai-grid.dev/read=true \
    -o jsonpath='{.spec.controller.resources.limits.memory}')
  if [ -z "$want" ]; then
    echo "ERROR: no spec.controller.resources.limits.memory in ${manifest}." >&2
    return 1
  fi
  echo "Waiting for statefulset/${sts} to run with memory limit ${want}..."
  while :; do
    got=$(oc -n openshift-gitops get statefulset "$sts" \
      -o jsonpath='{.spec.template.spec.containers[?(@.name=="argocd-application-controller")].resources.limits.memory}' 2>/dev/null) || got=
    [ "$got" = "$want" ] && break
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -le 0 ]; then
      echo "ERROR: statefulset/${sts} memory limit is '${got}', not ${want}, after ${timeout}s; set ARGOCD_CONTROLLER_TIMEOUT_SECONDS to wait longer." >&2
      return 1
    fi
    if [ "$poll" -lt "$remaining" ]; then sleep "$poll"; else sleep "$remaining"; fi
  done
  remaining=$((deadline - SECONDS)); [ "$remaining" -gt 0 ] || remaining=1
  if ! oc -n openshift-gitops rollout status "statefulset/${sts}" --timeout="${remaining}s"; then
    echo "ERROR: statefulset/${sts} did not finish rolling out within ${timeout}s; set ARGOCD_CONTROLLER_TIMEOUT_SECONDS to wait longer." >&2
    return 1
  fi
}
wait_for_argocd_controller_resources

oc apply -f "bootstrap/${profile:+${profile}/}applicationset.yaml"
oc apply -f bootstrap/openshift-gitops-admin.yaml
# Add the GitOps console plugin to the ones already enabled; a merge patch would replace the list.
add_console_plugin() {
  local plugin="$1" enabled
  enabled=$(oc get consoles.operator.openshift.io cluster -o jsonpath='{.spec.plugins[*]}') || return 1
  case " ${enabled} " in *" ${plugin} "*) return 0 ;; esac
  if [ -z "$enabled" ]; then
    oc patch consoles.operator.openshift.io cluster --type=json -p "[{\"op\":\"add\",\"path\":\"/spec/plugins\",\"value\":[\"${plugin}\"]}]"
  else
    oc patch consoles.operator.openshift.io cluster --type=json -p "[{\"op\":\"add\",\"path\":\"/spec/plugins/-\",\"value\":\"${plugin}\"}]"
  fi
}
add_console_plugin gitops-plugin

# Seed only the hub-side Quay credential. The rhoai-prerequisites ACM app
# distributes the registry mirror and pull secret to every managed cluster.
bash apps/rhoai-prerequisites/create-hub-secret.sh
