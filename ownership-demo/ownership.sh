#!/usr/bin/env bash
# Ownership demo: platform team vs squads. See OWNERSHIP-DEMO.md.
# Manifests: platform/ (platform team), squad1/ and squad2/ (one folder per squad), attempts/.
#   ./ownership-demo/ownership.sh preflight | platform | 1 | 2 | 3 | rbac | status | tags | reset
# Squad actions run as the squad (kubectl --as=<squad>-dev --as-group=<squad>), so they are limited by RBAC.
# Scenario 3 uses --dry-run=server by default (nothing is persisted). Set LIVE=1 to run the attempts for real.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/.."
set -a; source .env; set +a

DIR="$HERE"
PLATFORM_NS=atlas-platform
CRED_SECRET=ownership-atlas-credentials
IMG="${MONGOSH_IMAGE:-mongodb/mongodb-community-server:latest}"
DRY="--dry-run=server"; [ "${LIVE:-0}" = "1" ] && DRY=""

need_ctx() {
  local want="${KUBE_CONTEXT:-docker-desktop}"
  [ "$(kubectl config current-context)" = "$want" ] || { echo "kubectl context is not $want, refusing. Set KUBE_CONTEXT to use another cluster on purpose." >&2; exit 1; }
}

as() {  # as <squad> <kubectl args...>: run kubectl as that squad's group
  local sq=$1; shift
  kubectl --as="${sq}-dev" --as-group="$sq" "$@"
}

banner() { echo; echo "=== $* ==="; }

show_file() { echo; echo "---- $1 ----"; cat "$DIR/$1"; echo "------------------"; }

show_dir() {  # show every YAML file in a folder, one by one
  local f; for f in "$DIR/$1"/*.yaml; do show_file "${f#$DIR/}"; done
}

credentials_path() {  # squad: make the project-secret path visible
  local ref
  ref=$(kubectl get atlasproject ownership-project -n "$PLATFORM_NS" -o jsonpath='{.spec.connectionSecretRef.name}' 2>/dev/null || true)
  banner "Which Atlas credentials will be used?"
  echo "AtlasProject ownership-project has spec.connectionSecretRef.name = ${ref:-<project not found>} (namespace $PLATFORM_NS)"
  echo "The manifests in $1/ contain no credentials. They inherit that Secret through projectRef."
  echo "Can $1 read that Secret? $(as "$1" auth can-i get "secret/$CRED_SECRET" -n "$PLATFORM_NS" 2>/dev/null || true)"
  echo "(The global operator secret, mongodb-atlas-operator-api-key, is not used by this project.)"
}

wait_ready() {  # kind name namespace timeout_seconds
  local s=""
  for _ in $(seq 1 $(( $4 / 10 ))); do
    s=$(kubectl get "$1" "$2" -n "$3" -o=jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    [ "$s" = "True" ] && { echo "$3/$1/$2 Ready"; return 0; }
    sleep 10
  done
  echo "$3/$1/$2 not Ready after $4 s (check: kubectl describe $1 $2 -n $3)" >&2; return 1
}

ensure_password_secret() {  # squad name  (created BY the squad, in its own namespace)
  if ! as "$1" get secret "$2" -n "$1" >/dev/null 2>&1; then
    as "$1" create secret generic "$2" -n "$1" --from-literal="password=$(openssl rand -hex 16)" >/dev/null
    as "$1" label secret "$2" -n "$1" atlas.mongodb.com/type=credentials --overwrite >/dev/null
    echo "squad $1 created secret $2 (random password)"
  fi
}

conn_secret() {  # namespace username -> name of the generated connection Secret
  kubectl get secrets -n "$1" -o json | jq -r --arg u "$2" \
    '.items[] | select(.data.connectionStringStandardSrv and ((.data.username|@base64d)==$u)) | .metadata.name' | head -1
}

squad_mongo() {  # squad username js: run mongosh as the squad with that user's generated Secret
  local sq=$1 user=$2 js=$3 sec uri
  sec=$(conn_secret "$sq" "$user"); [ -n "$sec" ] || { echo "no connection secret for $user yet" >&2; return 1; }
  uri=$(as "$sq" get secret "$sec" -n "$sq" -o jsonpath='{.data.connectionStringStandardSrv}' | base64 -d)
  as "$sq" run "mongosh-$RANDOM" -n "$sq" --rm -i --restart=Never --quiet --image="$IMG" \
    --command -- mongosh "$uri" --quiet --eval "$js"
}

rbac_matrix() {
  banner "What can squad1 do? (kubectl auth can-i, as squad1)"
  printf "%-48s %-8s %s\n" "ACTION" "ANSWER" "EXPECTED"
  while IFS='|' read -r verb res ns exp; do
    ans=$(as squad1 auth can-i "$verb" "$res" -n "$ns" 2>/dev/null || true)
    printf "%-48s %-8s %s\n" "$verb $res in $ns" "$ans" "$exp"
  done <<'EOF'
create|atlasdeployments|squad1|yes
create|atlasdatabaseusers|squad1|yes
get|secrets|squad1|yes
create|atlasdeployments|squad2|no
patch|atlasdeployments|squad2|no
get|secrets|squad2|no
get|secrets|atlas-platform|no
get|atlasprojects|atlas-platform|no
patch|atlasprojects|atlas-platform|no
create|atlasprojects|squad1|no
EOF
}

FAILS=0
attempt() {  # label expect(allow|deny) <kubectl args run as squad1...>
  local label=$1 expect=$2; shift 2
  banner "$label"
  echo "\$ kubectl --as=squad1-dev --as-group=squad1 ${*//$DIR\//}"
  local out rc=0
  out=$(as squad1 "$@" 2>&1) || rc=$?
  echo "$out" | grep -vE '^(Resource:|Name:|Error from server \(Forbidden\): error when)' | cut -c1-300
  if [ $rc -ne 0 ]; then
    if [ "$expect" = deny ]; then echo ">> DENIED, as intended"; else echo ">> UNEXPECTEDLY DENIED"; FAILS=$((FAILS+1)); fi
  else
    if [ "$expect" = allow ]; then echo ">> ALLOWED, as intended"; else echo ">> !! NOT BLOCKED. This is a gap in the guardrails."; FAILS=$((FAILS+1)); fi
  fi
}

case "${1:-}" in
  preflight)
    need_ctx
    kubectl -n mongodb-atlas-system rollout status deploy/mongodb-atlas-operator --timeout=60s
    kubectl api-resources --api-group=admissionregistration.k8s.io | grep -q validatingadmissionpolicies \
      && echo "admission policies: available" || { echo "ValidatingAdmissionPolicy not available (needs Kubernetes 1.30+)" >&2; exit 1; }
    [ "$(kubectl auth can-i impersonate users)" = yes ] && echo "impersonation: allowed" || { echo "need permission to impersonate users" >&2; exit 1; }
    for t in squad1 squad2 "$PLATFORM_NS"; do kubectl get ns "$t" >/dev/null 2>&1 && echo "note: namespace $t already exists"; done
    docker pull -q "$IMG" >/dev/null && echo "mongosh image: ok"
    ;;

  platform)
    need_ctx
    if [ -n "${ATLAS_CLIENT_ID:-}" ] && [ -n "${ATLAS_CLIENT_SECRET:-}" ]; then
      KIND=service-account
    elif [ -n "${ATLAS_PUBLIC_KEY:-}" ] && [ -n "${ATLAS_PRIVATE_KEY:-}" ]; then
      KIND=api-key
    else
      echo "Set ATLAS_CLIENT_ID/ATLAS_CLIENT_SECRET (service account) or ATLAS_PUBLIC_KEY/ATLAS_PRIVATE_KEY in .env" >&2; exit 1
    fi
    [ -n "${ATLAS_ORG_ID:-}" ] || { echo "ATLAS_ORG_ID missing in .env" >&2; exit 1; }

    banner "PLATFORM: namespaces, RBAC and guardrails"
    for f in 00-namespaces 01-rbac 02-guardrails; do show_file "platform/$f.yaml"; done
    kubectl apply -f "$DIR/platform/00-namespaces.yaml" -f "$DIR/platform/01-rbac.yaml" -f "$DIR/platform/02-guardrails.yaml"

    banner "PLATFORM: Atlas credentials ($KIND), stored only in $PLATFORM_NS"
    if [ "$KIND" = service-account ]; then
      kubectl create secret generic "$CRED_SECRET" -n "$PLATFORM_NS" \
        --from-literal="orgId=$ATLAS_ORG_ID" --from-literal="clientId=$ATLAS_CLIENT_ID" \
        --from-literal="clientSecret=$ATLAS_CLIENT_SECRET" --dry-run=client -o yaml | kubectl apply -f -
    else
      kubectl create secret generic "$CRED_SECRET" -n "$PLATFORM_NS" \
        --from-literal="orgId=$ATLAS_ORG_ID" --from-literal="publicApiKey=$ATLAS_PUBLIC_KEY" \
        --from-literal="privateApiKey=$ATLAS_PRIVATE_KEY" --dry-run=client -o yaml | kubectl apply -f -
    fi
    kubectl label secret "$CRED_SECRET" -n "$PLATFORM_NS" atlas.mongodb.com/type=credentials --overwrite

    banner "PLATFORM: the shared Atlas project and its network policy"
    show_file platform/03-project.yaml
    IP="${ATLAS_IP_ACCESS_LIST:-$(curl -s https://checkip.amazonaws.com)}"
    case "$IP" in */*) IPKEY=cidrBlock ;; *) IPKEY=ipAddress ;; esac
    sed -e "s#__IPKEY__#$IPKEY#" -e "s#__IP__#$IP#" "$DIR/platform/03-project.yaml" | kubectl apply -f -
    wait_ready atlasproject ownership-project "$PLATFORM_NS" 300
    rbac_matrix
    ;;

  1|2)
    need_ctx
    if [ "$1" = 1 ]; then SQ=squad1; CL=squad1-orders; USERS="orders-app orders-reporting"; PRIMARY=orders-app; DB=orders
    else                  SQ=squad2; CL=squad2-invoicing; USERS="invoicing-app"; PRIMARY=invoicing-app; DB=invoicing; fi
    banner "$SQ declares its cluster and assets (everything below runs as $SQ)"
    credentials_path "$SQ"
    banner "$SQ creates its password Secrets, then applies its folder"
    for u in $USERS; do ensure_password_secret "$SQ" "$u-password"; done
    show_dir "$SQ"
    as "$SQ" apply -f "$DIR/$SQ/"
    wait_ready atlasdeployment "$CL" "$SQ" 900
    for u in $USERS; do wait_ready atlasdatabaseuser "$u" "$SQ" 900; done
    banner "What $SQ ended up with"
    as "$SQ" get atlasdeployment,atlasdatabaseuser -n "$SQ"
    echo; echo "Connection secrets (in $SQ's namespace):"
    as "$SQ" get secrets -n "$SQ" -o json | jq -r '.items[] | select(.data.connectionStringStandardSrv) | "  " + .metadata.name'
    echo; echo "Ownership tags on the Atlas cluster:"
    kubectl get atlasdeployment "$CL" -n "$SQ" -o json | jq -r '(.spec.flexSpec.tags // .spec.deploymentSpec.tags // [])[] | "  \(.key)=\(.value)"'
    banner "$SQ uses its cluster with its own app user"
    squad_mongo "$SQ" "$PRIMARY" "db.getSiblingDB('$DB').items.insertOne({from:'$SQ', at:new Date()}); print('documents in $DB.items: ' + db.getSiblingDB('$DB').items.countDocuments())" \
      || echo "(connection test failed; see OWNERSHIP-DEMO.md, troubleshooting)"
    ;;

  3)
    need_ctx
    echo "squad1 now tries to reach into squad2's territory. Mode: ${DRY:-LIVE (changes are real)}"
    rbac_matrix
    attempt "CONTROL: squad1 edits its OWN cluster (adds a tag)" allow apply -f "$DIR/attempts/0-own-cluster-change.yaml" $DRY
    attempt "ATTEMPT 1: squad1 moves squad2's cluster to a Dedicated M10" deny apply -f "$DIR/attempts/1-squad2-tier-change.yaml" $DRY
    attempt "ATTEMPT 1b: the same thing with kubectl patch" deny patch atlasdeployment squad2-invoicing -n squad2 --type merge \
      -p '{"spec":{"upgradeToDedicated":true}}' $DRY
    attempt "ATTEMPT 2: squad1 declares an AtlasDeployment in its own namespace that names squad2's Atlas cluster" deny apply -f "$DIR/attempts/2-claim-squad2-cluster.yaml" $DRY
    attempt "ATTEMPT 3: squad1 creates a database user scoped to squad2's cluster" deny apply -f "$DIR/attempts/3-user-on-squad2-cluster.yaml" $DRY
    attempt "ATTEMPT 4: squad1 edits the platform's shared project" deny apply -f "$DIR/attempts/4-project-change.yaml" $DRY
    attempt "ATTEMPT 5: squad1 reads the Atlas credentials" deny get secret "$CRED_SECRET" -n "$PLATFORM_NS"
    attempt "ATTEMPT 6: squad1 reads squad2's database secrets" deny get secrets -n squad2
    banner "Summary"
    if [ "$FAILS" -eq 0 ]; then echo "All attempts behaved as intended."; else echo "$FAILS check(s) did not behave as intended. Review above."; exit 1; fi
    ;;

  tags)  # read each squad cluster's tags straight from Atlas (read-only) and compare with Kubernetes
    need_ctx
    PID=$(kubectl get atlasproject ownership-project -n "$PLATFORM_NS" -o jsonpath='{.status.id}')
    [ -n "$PID" ] || { echo "ownership-project has no Atlas id yet" >&2; exit 1; }
    api_get() {  # path accept-version -> JSON on stdout; uses the same credentials as the platform step
      local url="https://cloud.mongodb.com/api/atlas/v2/$1" accept="application/vnd.atlas.$2+json" token
      if [ -n "${ATLAS_CLIENT_ID:-}" ] && [ -n "${ATLAS_CLIENT_SECRET:-}" ]; then
        token=$(curl -s --config - -X POST https://cloud.mongodb.com/api/oauth/token -d grant_type=client_credentials <<CFG | jq -r '.access_token // empty'
user = "$ATLAS_CLIENT_ID:$ATLAS_CLIENT_SECRET"
CFG
)
        curl -s -H "Authorization: Bearer $token" -H "Accept: $accept" "$url"
      else
        curl -s --digest --config - -H "Accept: $accept" "$url" <<CFG
user = "$ATLAS_PUBLIC_KEY:$ATLAS_PRIVATE_KEY"
CFG
      fi
    }
    for n in squad1 squad2; do
      for c in $(kubectl get atlasdeployment -n "$n" -o json 2>/dev/null | jq -r '.items[] | (.spec.flexSpec.name // .spec.deploymentSpec.name)'); do
        echo "== $n / $c"
        echo "Kubernetes spec tags:"
        kubectl get atlasdeployment -n "$n" -o json | jq -r --arg c "$c" '.items[] | select((.spec.flexSpec.name // .spec.deploymentSpec.name)==$c) | (.spec.flexSpec.tags // .spec.deploymentSpec.tags // [])[] | "  \(.key)=\(.value)"'
        out=$(api_get "groups/$PID/flexClusters/$c" 2024-11-13)
        if ! echo "$out" | jq -e '.tags' >/dev/null 2>&1; then out=$(api_get "groups/$PID/clusters/$c" 2024-08-05); fi
        echo "Atlas tags:"
        echo "$out" | jq -r '(.tags // [])[] | "  \(.key)=\(.value)"'
        echo "$out" | jq -r 'select(.error) | "  Atlas error: \(.error) \(.detail)"'
      done
    done
    ;;

  rbac)
    need_ctx; rbac_matrix
    ;;

  status)
    need_ctx
    kubectl get atlasproject -n "$PLATFORM_NS"
    for n in squad1 squad2; do echo; echo "-- $n"; kubectl get atlasdeployment,atlasdatabaseuser -n "$n" 2>&1; done
    ;;

  reset)
    need_ctx
    echo "Resetting: this deletes the demo clusters and project in Atlas, not only in Kubernetes."
    for n in squad1 squad2; do
      kubectl annotate atlasdeployment,atlasdatabaseuser --all -n "$n" mongodb.com/atlas-resource-policy=delete --overwrite 2>/dev/null || true
    done
    kubectl annotate atlasproject --all -n "$PLATFORM_NS" mongodb.com/atlas-resource-policy=delete --overwrite 2>/dev/null || true
    for n in squad1 squad2; do kubectl delete atlasdeployment --all -n "$n" --ignore-not-found --timeout=1200s; done
    for n in squad1 squad2; do kubectl delete atlasdatabaseuser --all -n "$n" --ignore-not-found --timeout=300s; done
    kubectl delete atlasproject --all -n "$PLATFORM_NS" --ignore-not-found --timeout=300s
    # Namespaces last: the credentials Secret in atlas-platform must exist while the operator cleans up Atlas.
    kubectl delete namespace squad1 squad2 "$PLATFORM_NS" --ignore-not-found --timeout=300s
    kubectl delete -f "$DIR/platform/00-namespaces.yaml" -f "$DIR/platform/01-rbac.yaml" -f "$DIR/platform/02-guardrails.yaml" --ignore-not-found >/dev/null 2>&1 || true
    echo "Done. Confirm in the Atlas UI that 'Ownership Demo Project' is gone."
    ;;

  *)
    sed -n '2,6p' "$0"; exit 1 ;;
esac
