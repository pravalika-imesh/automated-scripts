#!/usr/bin/env bash
#
# fix-missing-ebs-pvcs.sh
#
# Detects PersistentVolumes whose backing EBS volume no longer exists in AWS
# (e.g. deleted manually while the node group was scaled to 0) and recreates
# the PVCs so workloads can start again.
#
# For every broken PVC it will:
#   1. Back up the PVC / PV / bare-pod manifests to a local folder
#   2. Delete the pods that use the PVC (so the PVC can be released)
#   3. Delete the PVC, the stale PV and any stale VolumeAttachments
#      (stuck finalizers are cleared if they do not go away on their own)
#   4. Recreate the PVC with the same name, size, access modes and StorageClass
#      -> the EBS CSI driver provisions a brand-new (EMPTY) volume
#   5. Re-create any bare pods (pods with no controller) from the backup
#
# !! The old volume is gone, so the NEW volume is EMPTY. Data is only
# !! recoverable if you have an EBS snapshot / backup to restore from.
#
# Requirements: kubectl, aws CLI (v1 or v2), jq, bash >= 4
# AWS permission needed: ec2:DescribeVolumes
#
# Usage:
#   ./fix-missing-ebs-pvcs.sh --dry-run                 # just show what is broken
#   ./fix-missing-ebs-pvcs.sh                           # fix, asks for confirmation
#   ./fix-missing-ebs-pvcs.sh -n my-ns --yes            # one namespace, no prompt
#   ./fix-missing-ebs-pvcs.sh --region ap-south-1 --context my-eks-cluster
#
# Recommended order: add at least one node first and make sure the
# ebs-csi-controller pods are Running, then run this script. (It also works
# with 0 nodes, but the new PVCs will stay Pending until nodes join.)

set -uo pipefail

# ----------------------------- defaults -------------------------------------
NAMESPACE=""
DRY_RUN=false
ASSUME_YES=false
FORCE_ALL=false
CONTEXT=""
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
BACKUP_DIR="./pvc-recovery-$(date +%Y%m%d-%H%M%S)"
POD_TIMEOUT=60      # seconds to wait for pods to terminate before force delete
OBJ_TIMEOUT=60      # seconds to wait for PVC / PV deletion before clearing finalizers
BOUND_TIMEOUT=90    # seconds to wait for the recreated PVC to bind

if [[ -t 1 ]]; then
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLU=$'\033[34m'; RST=$'\033[0m'
else
  RED=""; GRN=""; YEL=""; BLU=""; RST=""
fi
info() { printf '%s[INFO]%s  %s\n' "$BLU" "$RST" "$*"; }
ok()   { printf '%s[ OK ]%s  %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '%s[WARN]%s  %s\n' "$YEL" "$RST" "$*" >&2; }
err()  { printf '%s[FAIL]%s  %s\n' "$RED" "$RST" "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
  sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Options:
  -n, --namespace NS    Only look at PVCs in this namespace (default: all)
      --context CTX     kubectl context to use
      --region REGION   AWS region of the cluster (default: $AWS_REGION / aws config)
      --backup-dir DIR  Where to save manifests (default: ./pvc-recovery-<timestamp>)
      --dry-run         Detect and report only, change nothing
  -y, --yes             Do not ask for confirmation
      --force           Proceed even if EVERY volume looks missing
                        (normally treated as wrong region/account and aborted)
  -h, --help            Show this help
EOF
}

# ----------------------------- arguments ------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--namespace) NAMESPACE="${2:?missing value}"; shift 2 ;;
    --context)      CONTEXT="${2:?missing value}"; shift 2 ;;
    --region)       REGION="${2:?missing value}"; shift 2 ;;
    --backup-dir)   BACKUP_DIR="${2:?missing value}"; shift 2 ;;
    --dry-run)      DRY_RUN=true; shift ;;
    -y|--yes)       ASSUME_YES=true; shift ;;
    --force)        FORCE_ALL=true; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) err "Unknown option: $1"; usage; exit 2 ;;
  esac
done

# ----------------------------- preflight ------------------------------------
for bin in kubectl aws jq; do
  command -v "$bin" >/dev/null 2>&1 || die "'$bin' not found in PATH"
done

K=(kubectl)
[[ -n "$CONTEXT" ]] && K+=(--context "$CONTEXT")

"${K[@]}" version --request-timeout=15s >/dev/null 2>&1 \
  || die "Cannot reach the cluster with kubectl (check context / kubeconfig / VPN)"

if [[ -z "$REGION" ]]; then
  REGION="$(aws configure get region 2>/dev/null || true)"
fi
[[ -n "$REGION" ]] || die "AWS region not set. Use --region or export AWS_REGION"

aws sts get-caller-identity --region "$REGION" >/dev/null 2>&1 \
  || die "AWS CLI is not authenticated (aws sts get-caller-identity failed)"

CTX_NAME="${CONTEXT:-$("${K[@]}" config current-context 2>/dev/null || echo unknown)}"
info "Cluster context : $CTX_NAME"
info "AWS region      : $REGION"
info "Namespace scope : ${NAMESPACE:-<all>}"
$DRY_RUN && info "Mode            : DRY-RUN (nothing will be changed)"

READY_NODES="$("${K[@]}" get nodes --no-headers 2>/dev/null | awk '$2 ~ /^Ready/ {c++} END {print c+0}')"
if [[ "$READY_NODES" -eq 0 ]]; then
  warn "No Ready nodes right now. Cleanup will work, but recreated PVCs need the"
  warn "ebs-csi-controller (runs on nodes) to provision volumes - add a node soon."
fi

# helpers that mutate the cluster honour --dry-run
run() {
  if $DRY_RUN; then
    printf '%s[DRY ]%s  %s\n' "$YEL" "$RST" "$*" >&2
    return 0
  fi
  "$@"
}

exists() { [[ -n "$("${K[@]}" get "$@" --ignore-not-found -o name 2>/dev/null)" ]]; }

wait_gone() {  # wait_gone <seconds> <kubectl get args...>
  local t=$1; shift
  local end=$((SECONDS + t))
  while exists "$@"; do
    (( SECONDS >= end )) && return 1
    sleep 2
  done
  return 0
}

clear_finalizers() {  # clear_finalizers <kind> <name> [-n ns]
  run "${K[@]}" patch "$@" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
}

# ----------------------------- step 1: PVs on EBS ---------------------------
info "Collecting EBS-backed PersistentVolumes..."
PV_JSON="$("${K[@]}" get pv -o json)" || die "kubectl get pv failed"

# columns: pv  namespace  pvc  vol-id   (only PVs claimed by a PVC)
PV_ROWS="$(jq -r --arg ns "$NAMESPACE" '
  .items[]
  | select(.spec.claimRef != null)
  | select($ns == "" or .spec.claimRef.namespace == $ns)
  | (
      (.spec.csi // empty | select(.driver == "ebs.csi.aws.com") | .volumeHandle)
      // (.spec.awsElasticBlockStore.volumeID // empty
          | (try capture("(?<v>vol-[0-9a-f]+)").v catch empty))
    ) as $vol
  | select($vol != null and $vol != "")
  | [.metadata.name, .spec.claimRef.namespace, .spec.claimRef.name, $vol]
  | @tsv' <<<"$PV_JSON")"

if [[ -z "$PV_ROWS" ]]; then
  ok "No EBS-backed PVs with a claim found. Nothing to do."
  exit 0
fi

mapfile -t ALL_VOLS < <(cut -f4 <<<"$PV_ROWS" | sort -u)
info "Found ${#ALL_VOLS[@]} EBS volume(s) referenced by PVs. Checking AWS..."

# ----------------------------- step 2: which exist in AWS -------------------
declare -A EXISTS_IN_AWS=()
for ((i = 0; i < ${#ALL_VOLS[@]}; i += 100)); do
  chunk=("${ALL_VOLS[@]:i:100}")
  csv="$(IFS=,; echo "${chunk[*]}")"
  if ! out="$(aws ec2 describe-volumes --region "$REGION" \
        --filters "Name=volume-id,Values=${csv}" \
        --query 'Volumes[?State!=`deleting` && State!=`deleted`].VolumeId' \
        --output text 2>&1)"; then
    die "aws ec2 describe-volumes failed (refusing to guess): $out"
  fi
  for v in $out; do EXISTS_IN_AWS[$v]=1; done
done

BROKEN=()   # each entry: pv<TAB>ns<TAB>pvc<TAB>vol
while IFS=$'\t' read -r pv ns pvc vol; do
  [[ -n "${EXISTS_IN_AWS[$vol]:-}" ]] || BROKEN+=("$pv"$'\t'"$ns"$'\t'"$pvc"$'\t'"$vol")
done <<<"$PV_ROWS"

if [[ ${#BROKEN[@]} -eq 0 ]]; then
  ok "All EBS volumes exist in AWS. Nothing to fix."
  exit 0
fi

if [[ ${#BROKEN[@]} -eq $(wc -l <<<"$PV_ROWS") && "$FORCE_ALL" != true ]]; then
  err "EVERY volume looks missing. That usually means wrong AWS region/account,"
  err "not deleted volumes. Verify --region ($REGION) and your AWS credentials,"
  err "or re-run with --force if you are sure."
  exit 1
fi

echo
printf '%-22s %-30s %-22s %s\n' "NAMESPACE" "PVC" "VOLUME (missing)" "PV"
for row in "${BROKEN[@]}"; do
  IFS=$'\t' read -r pv ns pvc vol <<<"$row"
  printf '%-22s %-30s %-22s %s\n' "$ns" "$pvc" "$vol" "$pv"
done
echo
warn "${#BROKEN[@]} PVC(s) point at EBS volumes that no longer exist in AWS."

if $DRY_RUN; then
  info "Dry-run: showing the actions that WOULD be taken."
elif ! $ASSUME_YES; then
  warn "Recreated volumes will be EMPTY. Pods using these PVCs will be deleted."
  read -r -p "Type 'yes' to continue: " answer
  [[ "$answer" == "yes" ]] || die "Aborted by user."
fi

$DRY_RUN || mkdir -p "$BACKUP_DIR"
if $DRY_RUN; then info "Backups: none written in dry-run"; else info "Backups: $BACKUP_DIR"; fi

# ----------------------------- step 3: pod -> pvc map -----------------------
PODS_JSON="$("${K[@]}" get pods -A -o json)" || die "kubectl get pods failed"
# columns: namespace  pvc  pod  hasOwner(true/false)
POD_MAP="$(jq -r '
  .items[] | . as $p
  | (.spec.volumes // [])[] | select(.persistentVolumeClaim != null)
  | [$p.metadata.namespace, .persistentVolumeClaim.claimName, $p.metadata.name,
     (($p.metadata.ownerReferences // []) | length > 0 | tostring)]
  | @tsv' <<<"$PODS_JSON")"

# ----------------------------- jq cleaners ----------------------------------
CLEAN_PVC_JQ='
  del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
      .metadata.deletionTimestamp, .metadata.deletionGracePeriodSeconds,
      .metadata.finalizers, .metadata.managedFields, .metadata.selfLink,
      .spec.volumeName)
  | .metadata.annotations |= (if . == null then null else
      del(."pv.kubernetes.io/bind-completed",
          ."pv.kubernetes.io/bound-by-controller",
          ."volume.kubernetes.io/selected-node",
          ."volume.kubernetes.io/storage-provisioner",
          ."volume.beta.kubernetes.io/storage-provisioner",
          ."kubectl.kubernetes.io/last-applied-configuration") end)
  | if (.metadata.annotations // {}) == {} then del(.metadata.annotations) else . end'

CLEAN_POD_JQ='
  def strip: if . == null then null
             else map(select((.name | startswith("kube-api-access-")) | not)) end;
  del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
      .metadata.deletionTimestamp, .metadata.deletionGracePeriodSeconds,
      .metadata.managedFields, .metadata.selfLink, .spec.nodeName)
  | .spec.volumes |= strip
  | .spec.containers |= map(.volumeMounts |= strip)
  | (if .spec.initContainers then .spec.initContainers |= map(.volumeMounts |= strip) else . end)
  | walk(if type == "object" then with_entries(select(.value != null)) else . end)'

# ----------------------------- step 4: repair loop --------------------------
FIXED=(); FAILED=(); PENDING=(); BARE_FILES=()

repair() {
  local pv="$1" ns="$2" pvc="$3" vol="$4"
  local tag="${ns}/${pvc}"
  echo
  info "=== $tag  (pv=$pv, missing volume=$vol) ==="

  # --- capture & back up BEFORE touching anything
  local pvc_json
  if ! pvc_json="$("${K[@]}" -n "$ns" get pvc "$pvc" -o json 2>/dev/null)"; then
    warn "PVC $tag no longer exists - skipping"; return 1
  fi
  local new_manifest="$BACKUP_DIR/${ns}__${pvc}.recreate.json"
  if ! $DRY_RUN; then
    "${K[@]}" -n "$ns" get pvc "$pvc" -o yaml > "$BACKUP_DIR/${ns}__${pvc}.pvc.original.yaml"
    "${K[@]}" get pv "$pv" -o yaml            > "$BACKUP_DIR/${ns}__${pvc}.pv.original.yaml"
    jq "$CLEAN_PVC_JQ" <<<"$pvc_json" > "$new_manifest" || { err "could not build manifest"; return 1; }
  fi
  local size sc
  size="$(jq -r '.spec.resources.requests.storage' <<<"$pvc_json")"
  sc="$(jq -r '.spec.storageClassName // "<default>"' <<<"$pvc_json")"
  info "Will recreate: size=$size storageClass=$sc"

  # --- pods that use this PVC
  local pods_owned=() pods_bare=() p own
  while IFS=$'\t' read -r _ns _pvc pod own; do
    [[ "$_ns" == "$ns" && "$_pvc" == "$pvc" ]] || continue
    if [[ "$own" == "true" ]]; then pods_owned+=("$pod"); else pods_bare+=("$pod"); fi
  done <<<"$POD_MAP"

  for p in "${pods_bare[@]:-}"; do
    [[ -n "$p" ]] || continue
    warn "Pod $ns/$p has no controller - saving manifest and recreating it afterwards"
    if ! $DRY_RUN; then
      local pf="$BACKUP_DIR/${ns}__${p}.pod.recreate.json"
      "${K[@]}" -n "$ns" get pod "$p" -o json | jq "$CLEAN_POD_JQ" > "$pf" \
        && BARE_FILES+=("$pf")
    fi
  done

  # --- delete pods
  for p in "${pods_owned[@]:-}" "${pods_bare[@]:-}"; do
    [[ -n "$p" ]] || continue
    info "Deleting pod $ns/$p"
    run "${K[@]}" -n "$ns" delete pod "$p" --wait=false --ignore-not-found >/dev/null
  done
  if ! $DRY_RUN; then
    for p in "${pods_owned[@]:-}" "${pods_bare[@]:-}"; do
      [[ -n "$p" ]] || continue
      if ! wait_gone "$POD_TIMEOUT" pod "$p" -n "$ns"; then
        warn "Pod $ns/$p still terminating - force deleting (its volume no longer exists)"
        "${K[@]}" -n "$ns" delete pod "$p" --grace-period=0 --force --ignore-not-found >/dev/null 2>&1
      fi
    done
  fi

  # --- delete PVC
  info "Deleting PVC $tag"
  run "${K[@]}" -n "$ns" delete pvc "$pvc" --wait=false --ignore-not-found >/dev/null
  if ! $DRY_RUN && ! wait_gone "$OBJ_TIMEOUT" pvc "$pvc" -n "$ns"; then
    warn "PVC stuck terminating (pvc-protection finalizer) - clearing finalizers"
    clear_finalizers pvc "$pvc" -n "$ns"
    wait_gone 30 pvc "$pvc" -n "$ns" || { err "PVC $tag could not be deleted"; return 1; }
  fi

  # --- stale VolumeAttachments for this PV
  local vas va
  vas="$("${K[@]}" get volumeattachment -o json 2>/dev/null \
        | jq -r --arg pv "$pv" '.items[] | select(.spec.source.persistentVolumeName == $pv) | .metadata.name')"
  for va in $vas; do
    info "Deleting stale VolumeAttachment $va"
    run "${K[@]}" delete volumeattachment "$va" --wait=false --ignore-not-found >/dev/null
    if ! $DRY_RUN && ! wait_gone 20 volumeattachment "$va"; then
      clear_finalizers volumeattachment "$va"
    fi
  done

  # --- stale PV
  if $DRY_RUN || exists pv "$pv"; then
    info "Deleting stale PV $pv"
    run "${K[@]}" delete pv "$pv" --wait=false --ignore-not-found >/dev/null
    if ! $DRY_RUN && ! wait_gone "$OBJ_TIMEOUT" pv "$pv"; then
      warn "PV $pv stuck terminating (CSI finalizer, controller may be down) - clearing finalizers"
      clear_finalizers pv "$pv"
      wait_gone 30 pv "$pv" || warn "PV $pv still present - delete it manually"
    fi
  fi

  # --- recreate PVC (a StatefulSet controller may already have done it)
  info "Recreating PVC $tag"
  if $DRY_RUN; then
    printf '%s[DRY ]%s  kubectl create -f <cleaned PVC manifest for %s>\n' "$YEL" "$RST" "$tag"
    return 0
  fi
  if exists pvc "$pvc" -n "$ns"; then
    info "PVC $tag was already recreated by its controller"
  elif ! "${K[@]}" create -f "$new_manifest" >/dev/null; then
    err "Failed to recreate PVC $tag. Manifest saved at $new_manifest"
    return 1
  fi

  # --- wait for bind (WaitForFirstConsumer classes stay Pending until a pod starts)
  local end=$((SECONDS + BOUND_TIMEOUT)) phase=""
  while (( SECONDS < end )); do
    phase="$("${K[@]}" -n "$ns" get pvc "$pvc" -o jsonpath='{.status.phase}' 2>/dev/null)"
    [[ "$phase" == "Bound" ]] && break
    sleep 3
  done
  if [[ "$phase" == "Bound" ]]; then
    ok "PVC $tag is Bound to a new volume"
  else
    warn "PVC $tag is '$phase' - expected for WaitForFirstConsumer until a pod is scheduled"
    PENDING+=("$tag")
  fi
  return 0
}

for row in "${BROKEN[@]}"; do
  IFS=$'\t' read -r pv ns pvc vol <<<"$row"
  if repair "$pv" "$ns" "$pvc" "$vol"; then FIXED+=("$ns/$pvc"); else FAILED+=("$ns/$pvc"); fi
done

# ----------------------------- step 5: bare pods ----------------------------
if [[ ${#BARE_FILES[@]} -gt 0 ]]; then
  echo
  for f in "${BARE_FILES[@]}"; do
    info "Recreating bare pod from $f"
    "${K[@]}" create -f "$f" >/dev/null || err "Failed to recreate pod from $f"
  done
fi

# ----------------------------- summary --------------------------------------
echo
echo "================ SUMMARY ================"
echo "Processed : ${#BROKEN[@]}"
echo "Fixed     : ${#FIXED[@]}"
echo "Failed    : ${#FAILED[@]}"
[[ ${#FAILED[@]} -gt 0 ]]  && printf '  failed : %s\n' "${FAILED[@]}"
[[ ${#PENDING[@]} -gt 0 ]] && printf '  pending: %s (binds when a pod is scheduled)\n' "${PENDING[@]}"
$DRY_RUN || echo "Backups   : $BACKUP_DIR"
echo "Next      : kubectl get pvc,pods -A | grep -v Running   # confirm everything recovers"
echo "NOTE      : recreated volumes are empty - restore data from snapshots/backups if needed."

[[ ${#FAILED[@]} -eq 0 ]]
