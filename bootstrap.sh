#!/usr/bin/env bash
# CLO835 Project 12 - bootstrap.sh (Task 9)
# Deploys EVERYTHING onto an existing kubeadm cluster (1 control-plane + workers on EC2):
#   checks -> clean old run -> storage -> namespace -> Secrets (v1) -> MySQL -> seed -> web app -> smoke test
# Passwords are generated here with openssl and written ONLY into the cluster (Task 11).
# Run it on the control-plane node, from the repo root.
set -euo pipefail

SID=105823249
NS="rotation-$SID"
PV="mysql-pv-$SID"
LABEL="storage-$SID"

cd "$(dirname "$0")"
START=$(date +%s)
say() { echo; echo "[$(date +%T)] $*"; }

say "1/8 Checking the cluster: every node must be Ready"
kubectl get nodes -o wide
kubectl wait --for=condition=Ready nodes --all --timeout=120s

say "2/8 Removing any previous run (namespace + volume)"
kubectl delete namespace "$NS" --ignore-not-found --wait=true
kubectl delete pv "$PV" --ignore-not-found --wait=true

say "3/8 Choosing a worker for MySQL's disk and creating the PersistentVolume"
WORKER=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].metadata.name}')
kubectl label node "$WORKER" "$LABEL=mysql" --overwrite
DATA_DIR="/data/mysql-$SID/run-$(date +%Y%m%d-%H%M%S)"   # fresh folder every run
sed "s|HOSTPATH_PLACEHOLDER|$DATA_DIR|" manifests/mysql-pv.yaml | kubectl apply -f -
echo "MySQL data will live on node $WORKER in $DATA_DIR"

say "4/8 Creating namespace $NS"
kubectl apply -f manifests/namespace.yaml

say "5/8 Creating Secrets with freshly generated passwords"
kubectl -n "$NS" create secret generic "mysql-root-$SID" \
  --from-literal=password="$(openssl rand -hex 12)" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NS" create secret generic "db-cred-$SID" \
  --from-literal=username="appuser_v1_$SID" \
  --from-literal=password="$(openssl rand -hex 12)" \
  --dry-run=client -o yaml | kubectl apply -f -

say "6/8 Deploying MySQL (PVC, Deployment, ClusterIP Service) and seeding it"
kubectl apply -f manifests/mysql.yaml
kubectl -n "$NS" rollout status "deployment/mysql-$SID" --timeout=600s
kubectl apply -f manifests/mysql-seed-job.yaml
kubectl -n "$NS" wait --for=condition=complete "job/mysql-seed-$SID" --timeout=300s
kubectl -n "$NS" logs "job/mysql-seed-$SID" | tail -n 1

say "7/8 Deploying web app (2 replicas) and NodePort 30080"
kubectl apply -f manifests/webapp.yaml
kubectl -n "$NS" rollout status "deployment/webapp-$SID" --timeout=300s

NODE_IP=$(kubectl get node "$WORKER" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
URL="http://$NODE_IP:30080/"
say "8/8 Smoke test: curl $URL"
for i in $(seq 1 30); do
  if out=$(curl -sf --max-time 2 "$URL"); then
    echo "$out"
    say "DONE in $(( $(date +%s) - START )) seconds"
    kubectl -n "$NS" get pods -o wide
    echo
    echo "Website URL for this cluster:  $URL"
    exit 0
  fi
  sleep 2
done
echo "Smoke test FAILED: $URL did not answer"
exit 1
