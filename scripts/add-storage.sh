#!/usr/bin/env bash
# add-storage.sh
# Creates (or expands) an EBS-backed PVC on EKS, asking for the size.
#
# Interactive:      ./add-storage.sh
# Non-interactive:  SIZE_GI=150 PVC_NAME=data NAMESPACE=default BIND_NOW=y ./add-storage.sh
#
# Env vars (optional - skip the prompt for any you set):
#   SIZE_GI        size in GiB            (default prompt: 150)
#   PVC_NAME       PVC name               (default prompt: app-data)
#   NAMESPACE      namespace              (default prompt: default)
#   STORAGE_CLASS  StorageClass           (default: gp3)
#   BIND_NOW       y/n - create a temporary pod so the EBS volume is created now (default prompt: y)

set -euo pipefail

STORAGE_CLASS="${STORAGE_CLASS:-gp3}"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[warn] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[error] %s\033[0m\n' "$*"; exit 1; }

command -v kubectl >/dev/null || die "kubectl not found"
kubectl get sc "$STORAGE_CLASS" >/dev/null 2>&1 \
  || die "StorageClass '$STORAGE_CLASS' not found - run the EBS CSI setup script first"

ask() {  # $1=var name  $2=prompt  $3=default
  local var="$1" prompt="$2" def="$3" val
  if [ -z "${!var:-}" ]; then
    read -r -p "$prompt [$def]: " val
    printf -v "$var" '%s' "${val:-$def}"
  fi
}

ask SIZE_GI   "Storage size in GiB" "150"
ask PVC_NAME  "PVC name" "app-data"
ask NAMESPACE "Namespace" "default"
ask BIND_NOW  "Create a temporary pod so the volume is provisioned now? (y/n)" "y"

[[ "$SIZE_GI" =~ ^[0-9]+$ ]] && [ "$SIZE_GI" -ge 1 ] || die "Size must be a whole number of GiB (got '$SIZE_GI')"
[ "$SIZE_GI" -le 16384 ] || die "gp3 max is 16384 GiB"

echo
echo "Plan: PVC '$PVC_NAME' in namespace '$NAMESPACE' | ${SIZE_GI}Gi | class $STORAGE_CLASS"
if [ "${CONFIRM:-y}" = "y" ] && [ -t 0 ]; then
  read -r -p "Proceed? (y/n) [y]: " go
  [[ "${go:-y}" =~ ^[Yy] ]] || die "Aborted"
fi

# ---------------------------------------------------------------- namespace
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

# ---------------------------------------------------------------- create or expand PVC
if kubectl -n "$NAMESPACE" get pvc "$PVC_NAME" >/dev/null 2>&1; then
  CURRENT=$(kubectl -n "$NAMESPACE" get pvc "$PVC_NAME" -o jsonpath='{.spec.resources.requests.storage}')
  CUR_GI=${CURRENT%Gi}
  log "PVC already exists (${CURRENT})"
  if ! [[ "$CUR_GI" =~ ^[0-9]+$ ]]; then
    die "Existing size '$CURRENT' is not in Gi; resize manually"
  elif [ "$SIZE_GI" -gt "$CUR_GI" ]; then
    echo "Expanding ${CUR_GI}Gi -> ${SIZE_GI}Gi"
    kubectl -n "$NAMESPACE" patch pvc "$PVC_NAME" --type merge \
      -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"${SIZE_GI}Gi\"}}}}"
    echo "Note: EBS allows only one resize per volume every 6 hours."
  elif [ "$SIZE_GI" -eq "$CUR_GI" ]; then
    echo "Already ${CUR_GI}Gi - nothing to change"
  else
    die "Cannot shrink a volume (${CUR_GI}Gi -> ${SIZE_GI}Gi)"
  fi
else
  log "Creating PVC"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${PVC_NAME}
  namespace: ${NAMESPACE}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ${STORAGE_CLASS}
  resources:
    requests:
      storage: ${SIZE_GI}Gi
EOF
fi

# ---------------------------------------------------------------- bind now (optional)
if [[ "$BIND_NOW" =~ ^[Yy] ]]; then
  BINDER="${PVC_NAME}-binder"
  log "Creating temporary pod '$BINDER' to trigger provisioning"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${BINDER}
  namespace: ${NAMESPACE}
spec:
  containers:
    - name: holder
      image: busybox:1.36
      command: ["sh","-c","sleep 3600"]
      volumeMounts:
        - { name: vol, mountPath: /data }
  volumes:
    - name: vol
      persistentVolumeClaim:
        claimName: ${PVC_NAME}
EOF
  kubectl -n "$NAMESPACE" wait --for=condition=Ready pod/"$BINDER" --timeout=300s \
    || warn "Pod not ready - check: kubectl -n $NAMESPACE describe pod $BINDER"
  echo "Filesystem inside the pod:"
  kubectl -n "$NAMESPACE" exec "$BINDER" -- df -h /data || true
else
  warn "PVC will stay Pending until a pod uses it ($STORAGE_CLASS uses WaitForFirstConsumer) - this is normal"
fi

# ---------------------------------------------------------------- result
log "Result"
kubectl -n "$NAMESPACE" get pvc "$PVC_NAME"
PV=$(kubectl -n "$NAMESPACE" get pvc "$PVC_NAME" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
if [ -n "$PV" ]; then
  VOL=$(kubectl get pv "$PV" -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null || true)
  echo "PV: $PV | EBS volume: ${VOL:-n/a}"
fi

cat <<EOF

Use it in a pod/deployment:
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: ${PVC_NAME}

EOF
if [[ "$BIND_NOW" =~ ^[Yy] ]]; then
  echo "When your real app is ready, delete the temporary pod first (EBS is ReadWriteOnce):"
  echo "  kubectl -n ${NAMESPACE} delete pod ${PVC_NAME}-binder"
fi
