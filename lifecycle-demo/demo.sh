#!/usr/bin/env bash
# Helper for the Atlas operator demo. See LIFECYCLE-DEMO.md.
#   ./lifecycle-demo/demo.sh preflight | 1 | write | 2 | read | 3 | status | watch
#                  logs | ipcheck | pause | resume | nudge | reset   (4th group is Act 4)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/.."
set -a; source .env; set +a

NS=fleet-demo
IMG="${MONGOSH_IMAGE:-mongodb/mongodb-community-server:latest}"

need_ctx() {
  local want="${KUBE_CONTEXT:-docker-desktop}"
  [ "$(kubectl config current-context)" = "$want" ] || { echo "kubectl context is not $want, refusing. Set KUBE_CONTEXT to use another cluster on purpose." >&2; exit 1; }
}

ip_vars() {
  IP="${ATLAS_IP_ACCESS_LIST:-$(curl -s https://checkip.amazonaws.com)}"
  case "$IP" in */*) IPKEY=cidrBlock ;; *) IPKEY=ipAddress ;; esac
}

apply_file() {  # show the manifest, then apply it
  echo; echo "---- $1 ----"; cat "$HERE/$1"; echo "------------------"
  ip_vars
  sed -e "s#__IPKEY__#$IPKEY#" -e "s#__IP__#$IP#" "$HERE/$1" | kubectl apply -f -
}

wait_ready() {  # kind name timeout_seconds
  local s=""
  for _ in $(seq 1 $(( $3 / 10 ))); do
    s=$(kubectl get "$1" "$2" -n $NS -o=jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    [ "$s" = "True" ] && { echo "$1/$2 Ready"; return 0; }
    sleep 10
  done
  echo "$1/$2 not Ready after $3 s" >&2; return 1
}

secret_name() {
  kubectl get secrets -n $NS -o json | jq -r '.items[] | select(.data.connectionStringStandardSrv) | .metadata.name' | head -1
}

mongo() {  # run a mongosh command from a throwaway pod using the generated connection secret
  local uri; uri=$(kubectl get secret "$(secret_name)" -n $NS -o jsonpath='{.data.connectionStringStandardSrv}' | base64 -d)
  kubectl run "mongosh-$RANDOM" -n $NS --rm -i --restart=Never --quiet --image=$IMG \
    --command -- mongosh "$uri" --quiet --eval "$1"
}

case "${1:-}" in
  preflight)
    need_ctx
    kubectl -n mongodb-atlas-system rollout status deploy/mongodb-atlas-operator --timeout=60s
    kubectl get crd | grep -c atlas.mongodb.com | sed 's/^/atlas CRDs: /'
    echo "Pulling mongosh image so the demo is not waiting on it..."
    docker pull -q $IMG >/dev/null && echo ok
    ;;
  1)
    need_ctx
    for v in ATLAS_ORG_ID ATLAS_CLIENT_ID ATLAS_CLIENT_SECRET DB_USER_PASSWORD; do
      [ -n "${!v:-}" ] || { echo "Missing $v in .env (see LIFECYCLE-DEMO.md, 'Create the service account')" >&2; exit 1; }
    done
    kubectl create namespace $NS --dry-run=client -o yaml | kubectl apply -f -
    # Project-level service account secret, referenced by AtlasProject spec.connectionSecretRef
    kubectl create secret generic fleet-sa-connection -n $NS \
      --from-literal="orgId=$ATLAS_ORG_ID" \
      --from-literal="clientId=$ATLAS_CLIENT_ID" \
      --from-literal="clientSecret=$ATLAS_CLIENT_SECRET" --dry-run=client -o yaml | kubectl apply -f -
    kubectl label secret fleet-sa-connection -n $NS atlas.mongodb.com/type=credentials --overwrite
    kubectl create secret generic fleet-user-password -n $NS --from-literal="password=$DB_USER_PASSWORD" --dry-run=client -o yaml | kubectl apply -f -
    kubectl label secret fleet-user-password -n $NS atlas.mongodb.com/type=credentials --overwrite
    apply_file 01-provision.yaml
    wait_ready atlasdatabaseuser fleet-user 900
    echo; echo "Connection secret: $(secret_name)"
    ;;
  write)
    need_ctx
    mongo 'db.getSiblingDB("fleet").vehicles.insertOne({plate:"VEH-001", status:"in_service", at:new Date()}); print("inserted")'
    ;;
  read)
    need_ctx
    mongo 'const c=db.getSiblingDB("fleet").vehicles; print("vehicles:", c.countDocuments()); printjson(c.findOne({}, {_id:0}))'
    ;;
  2)
    need_ctx
    apply_file 02-upgrade.yaml
    echo; echo "Run './lifecycle-demo/demo.sh watch' to follow the upgrade."
    ;;
  3)
    need_ctx
    apply_file 03-backup.yaml
    ;;
  logs)  # follow only the demo project's operator log lines (Act 4)
    need_ctx
    kubectl logs -n mongodb-atlas-system deploy/mongodb-atlas-operator -f --since=2m \
      | jq -R --unbuffered -r 'fromjson? | select(.atlasproject=="fleet-demo/fleet-project") | "\(.time[11:19]) \(.level) \(.msg)" | .[0:160]'
    ;;
  ipcheck)  # what Kubernetes wants vs what Atlas has for the project IP access list (Act 4)
    need_ctx
    echo "Desired (Kubernetes spec):"
    kubectl get atlasproject fleet-project -n $NS -o json | jq -r '.spec.projectIpAccessList[] | "  \(.ipAddress // .cidrBlock)  \(.comment // "")"'
    PID=$(kubectl get atlasproject fleet-project -n $NS -o jsonpath='{.status.id}')
    echo "Actual (Atlas, project $PID):"
    if command -v atlas >/dev/null 2>&1 && atlas accessLists list --projectId "$PID" -o json >/tmp/fleet-acl.json 2>/dev/null; then
      jq -r '.results[] | "  \(.ipAddress // .cidrBlock)  \(.comment // "")"' /tmp/fleet-acl.json
    else
      echo "  (atlas CLI not logged in; check Atlas UI > Network Access for project 'Fleet Demo Project')"
    fi
    ;;
  pause)   # tell the operator to stop reconciling the project (Act 4)
    need_ctx
    kubectl annotate atlasproject fleet-project -n $NS mongodb.com/atlas-reconciliation-policy=skip --overwrite
    ;;
  resume)
    need_ctx
    kubectl annotate atlasproject fleet-project -n $NS mongodb.com/atlas-reconciliation-policy-
    ;;
  nudge)   # force a fresh reconcile of everything by restarting the operator (affects ALL projects briefly)
    need_ctx
    kubectl rollout restart deploy/mongodb-atlas-operator -n mongodb-atlas-system
    kubectl -n mongodb-atlas-system rollout status deploy/mongodb-atlas-operator --timeout=120s
    ;;
  status)
    need_ctx
    kubectl get atlasproject,atlasdeployment,atlasdatabaseuser,atlasbackuppolicy,atlasbackupschedule -n $NS
    ;;
  watch)
    need_ctx
    while true; do
      clear; date
      kubectl get atlasdeployment -n $NS
      kubectl get atlasdeployment fleet-telemetry -n $NS -o json 2>/dev/null \
        | jq -r '.status.conditions[]? | "\(.type)=\(.status) \(.reason // "") \(.message // "")"' | cut -c1-150
      sleep 10
    done
    ;;
  reset)
    need_ctx
    echo "Resetting: this deletes the demo cluster and project in Atlas, not only in Kubernetes."
    # A paused project (Act 4) would ignore the deletion, so unpause first.
    kubectl annotate atlasproject --all -n $NS mongodb.com/atlas-reconciliation-policy- 2>/dev/null || true
    for k in atlasdeployment atlasdatabaseuser atlasproject; do
      kubectl annotate "$k" --all -n $NS mongodb.com/atlas-resource-policy=delete --overwrite 2>/dev/null || true
    done
    kubectl delete atlasdeployment --all -n $NS --ignore-not-found --timeout=1200s
    kubectl delete atlasdatabaseuser --all -n $NS --ignore-not-found --timeout=300s
    kubectl delete atlasbackupschedule --all -n $NS --ignore-not-found
    kubectl delete atlasbackuppolicy --all -n $NS --ignore-not-found
    kubectl delete atlasproject --all -n $NS --ignore-not-found --timeout=300s
    kubectl delete namespace $NS --ignore-not-found --timeout=300s
    echo "Done. Confirm in the Atlas UI that 'Fleet Demo Project' is gone."
    ;;
  *)
    sed -n '2,4p' "$0"; exit 1 ;;
esac
