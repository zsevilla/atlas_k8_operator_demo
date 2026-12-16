#!/usr/bin/env bash
# Installs the Atlas Kubernetes Operator and creates a project, free cluster and DB user.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/.."   # repository root, where .env lives
set -a; source .env; set +a

for v in ATLAS_ORG_ID ATLAS_PUBLIC_KEY ATLAS_PRIVATE_KEY DB_USER_PASSWORD OPERATOR_VERSION; do
  [ -n "${!v:-}" ] || { echo "Missing $v in .env" >&2; exit 1; }
done

CTX=$(kubectl config current-context)
echo "Using kubectl context: $CTX"
WANT="${KUBE_CONTEXT:-docker-desktop}"
[ "$CTX" = "$WANT" ] || { echo "Expected context $WANT, refusing to continue. Set KUBE_CONTEXT to use another cluster on purpose." >&2; exit 1; }

IP="${ATLAS_IP_ACCESS_LIST:-$(curl -s https://checkip.amazonaws.com)}"
# Single IPs go in ipAddress; CIDR ranges must go in cidrBlock.
case "$IP" in */*) IPKEY=cidrBlock ;; *) IPKEY=ipAddress ;; esac
echo "Atlas access list entry: $IPKEY=$IP"

echo "== Installing operator v$OPERATOR_VERSION =="
kubectl apply -f "https://raw.githubusercontent.com/mongodb/mongodb-atlas-kubernetes/refs/heads/main/releases/v${OPERATOR_VERSION}/deploy/all-in-one.yaml"
kubectl -n mongodb-atlas-system rollout status deploy/mongodb-atlas-operator --timeout=180s

echo "== Connection secret =="
kubectl create secret generic mongodb-atlas-operator-api-key \
  --from-literal="orgId=$ATLAS_ORG_ID" \
  --from-literal="publicApiKey=$ATLAS_PUBLIC_KEY" \
  --from-literal="privateApiKey=$ATLAS_PRIVATE_KEY" \
  -n mongodb-atlas-system --dry-run=client -o yaml | kubectl apply -f -
kubectl label secret mongodb-atlas-operator-api-key atlas.mongodb.com/type=credentials -n mongodb-atlas-system --overwrite

echo "== DB user password secret =="
kubectl create secret generic the-user-password \
  --from-literal="password=$DB_USER_PASSWORD" --dry-run=client -o yaml | kubectl apply -f -
kubectl label secret the-user-password atlas.mongodb.com/type=credentials --overwrite

echo "== Project, deployment, user =="
sed -e "s#__IPKEY__#$IPKEY#" -e "s#__IP__#$IP#" "$HERE/manifests.yaml" | kubectl apply -f -

echo "== Waiting for database user to be Ready (up to 10 min) =="
for i in $(seq 1 60); do
  s=$(kubectl get atlasdatabaseusers my-database-user -o=jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$s" = "True" ] && break
  sleep 10
done
echo "Ready: ${s:-unknown}"

echo "== Connection secret =="
kubectl get secret test-atlas-operator-project-test-cluster-theuser -o json \
  | jq -r '.data | with_entries(.value |= @base64d) | {connectionStringStandardSrv, username}'
