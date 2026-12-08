#!/usr/bin/env bash
# node.sh - scale EKS managed nodegroups down/up and create new nodegroups.
# Auto-detects the cluster and region (kubectl context -> env -> AWS config -> EC2 metadata).
set -euo pipefail

INSTANCE_TYPE="t3.medium"
DEFAULT_COUNT=2
STATE_DIR="${HOME}/.eks-node-state"

CLUSTER="${CLUSTER:-}"
REGION="${REGION:-}"
NODEGROUP=""
YES=0

usage() {
  cat <<'EOF'
Usage: ./node.sh <command> [N] [options]

Commands:
  delete            Scale ALL managed nodegroups to 0 (saves old sizes first)
  add               Restore nodegroups to the sizes saved by "delete"
                    (or 2 nodes if nothing was saved)
  add N             Scale nodegroup(s) to exactly N nodes      e.g. ./node.sh add 2
  create [N]        Create a NEW nodegroup of t3.medium nodes   (default N=2)
  status            Show nodegroups and their sizes

Options:
  -c, --cluster NAME    Use this cluster instead of auto-detecting
  -r, --region REGION   Use this region instead of auto-detecting
  -n, --nodegroup NAME  Only act on this nodegroup
  -y, --yes             Skip the confirmation prompt on "delete"
  -h, --help            Show this help

Optional env vars for "create" when the cluster has no nodegroup to copy from:
  NODE_ROLE_ARN=arn:aws:iam::123456789012:role/eks-node-role
  SUBNETS="subnet-aaa subnet-bbb"
(If eksctl is installed, "create" will use it automatically instead.)
EOF
}

log() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed"; }

# ---------- auto-detect cluster + region ----------
detect_target() {
  local ctx re_arn re_eksctl token out
  local -a arr

  if [[ -z "$CLUSTER" ]] && command -v kubectl >/dev/null 2>&1; then
    ctx=$(kubectl config current-context 2>/dev/null || true)
    re_arn='^arn:aws[a-z-]*:eks:([a-z0-9-]+):[0-9]+:cluster/(.+)$'
    re_eksctl='^.+@(.+)\.([a-z]{2}(-[a-z]+)+-[0-9]+)\.eksctl\.io$'
    if [[ "$ctx" =~ $re_arn ]]; then
      CLUSTER="${BASH_REMATCH[2]}"
      if [[ -z "$REGION" ]]; then REGION="${BASH_REMATCH[1]}"; fi
    elif [[ "$ctx" =~ $re_eksctl ]]; then
      CLUSTER="${BASH_REMATCH[1]}"
      if [[ -z "$REGION" ]]; then REGION="${BASH_REMATCH[2]}"; fi
    fi
  fi

  if [[ -z "$REGION" ]]; then REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"; fi
  if [[ -z "$REGION" ]]; then REGION=$(aws configure get region 2>/dev/null || true); fi
  if [[ -z "$REGION" ]]; then
    token=$(curl -s -m 2 -X PUT "http://169.254.169.254/latest/api/token" \
      -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
    if [[ -n "$token" ]]; then
      REGION=$(curl -s -m 2 -H "X-aws-ec2-metadata-token: $token" \
        "http://169.254.169.254/latest/meta-data/placement/region" 2>/dev/null || true)
    fi
  fi
  [[ -n "$REGION" ]] || die "Could not detect region. Use: -r <region>"

  if [[ -z "$CLUSTER" ]]; then
    out=$(aws eks list-clusters --region "$REGION" --query 'clusters[]' --output text)
    read -r -a arr <<< "$out" || true
    if [[ ${#arr[@]} -eq 0 ]]; then
      die "No EKS clusters found in $REGION. Use -c <cluster> -r <region>"
    elif [[ ${#arr[@]} -eq 1 ]]; then
      CLUSTER="${arr[0]}"
    elif [[ -t 0 ]]; then
      echo "Multiple clusters found in $REGION. Pick one:"
      select c in "${arr[@]}"; do
        if [[ -n "${c:-}" ]]; then CLUSTER="$c"; break; fi
      done
    else
      die "Multiple clusters in $REGION (${arr[*]}). Use -c <cluster>"
    fi
  fi

  aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
    --query 'cluster.status' --output text >/dev/null 2>&1 \
    || die "Cluster '$CLUSTER' not found in $REGION (check credentials/permissions)"

  log "Cluster: $CLUSTER | Region: $REGION"
}

# ---------- helpers ----------
list_ngs() {
  aws eks list-nodegroups --cluster-name "$CLUSTER" --region "$REGION" \
    --query 'nodegroups[]' --output text
}

get_scaling() {  # prints: min desired max
  aws eks describe-nodegroup --cluster-name "$CLUSTER" --region "$REGION" \
    --nodegroup-name "$1" \
    --query 'nodegroup.scalingConfig.[minSize,desiredSize,maxSize]' --output text
}

scale_ng() {  # name min desired max
  aws eks update-nodegroup-config --cluster-name "$CLUSTER" --region "$REGION" \
    --nodegroup-name "$1" \
    --scaling-config "minSize=$2,maxSize=$4,desiredSize=$3" \
    --query 'update.id' --output text >/dev/null
}

NGS=()
load_ngs() {
  local out
  if [[ -n "$NODEGROUP" ]]; then
    NGS=("$NODEGROUP")
  else
    out=$(list_ngs)
    read -r -a NGS <<< "$out" || true
  fi
  if [[ ${#NGS[@]} -eq 0 ]]; then
    die "No managed nodegroups found in cluster '$CLUSTER'. Run: ./node.sh create"
  fi
}

state_file() { echo "$STATE_DIR/${CLUSTER}_${REGION}.state"; }

is_count() { [[ "$1" =~ ^[0-9]+$ ]] && [[ "$1" -ge 1 ]]; }

# ---------- commands ----------
cmd_delete() {
  local sf ng min des max ans
  load_ngs

  if [[ "$YES" -ne 1 ]]; then
    read -r -p "Scale nodegroups (${NGS[*]}) to 0 in '$CLUSTER'? Pods will stop. [y/N] " ans
    if [[ ! "$ans" =~ ^[Yy] ]]; then die "Cancelled"; fi
  fi

  mkdir -p "$STATE_DIR"
  sf=$(state_file); touch "$sf"

  for ng in "${NGS[@]}"; do
    read -r min des max <<< "$(get_scaling "$ng")"
    if [[ "$des" -eq 0 ]]; then
      log "$ng is already at 0"
      continue
    fi
    awk -v n="$ng" '$1 != n' "$sf" > "$sf.tmp"
    echo "$ng $min $des $max" >> "$sf.tmp"
    mv "$sf.tmp" "$sf"
    scale_ng "$ng" 0 0 "$max"
    log "$ng: $des -> 0 nodes (old sizes saved)"
  done
  log "Done. Nodes terminate in a minute or two. Bring them back with: ./node.sh add"
}

cmd_add() {
  local want="${1:-}" sf ng cmin cdes cmax nmin nd nmax saved
  if [[ -n "$want" ]] && ! is_count "$want"; then
    die "N must be a number >= 1 (use 'delete' to scale to 0)"
  fi
  load_ngs
  mkdir -p "$STATE_DIR"
  sf=$(state_file); touch "$sf"

  for ng in "${NGS[@]}"; do
    read -r cmin cdes cmax <<< "$(get_scaling "$ng")"

    if [[ -n "$want" ]]; then
      nd=$want
      nmin=$(( cmin < want ? cmin : want ))
      nmax=$(( cmax > want ? cmax : want ))
    else
      if [[ "$cdes" -gt 0 ]]; then
        log "$ng already running with $cdes node(s) - skipping (use './node.sh add N' to resize)"
        continue
      fi
      saved=$(awk -v n="$ng" '$1 == n {print $2, $3, $4}' "$sf")
      if [[ -n "$saved" ]]; then
        read -r nmin nd nmax <<< "$saved"
        if [[ "$nmax" -lt "$cmax" ]]; then nmax=$cmax; fi
      else
        nd=$DEFAULT_COUNT
        nmin=$(( cmin < nd ? cmin : nd ))
        nmax=$(( cmax > nd ? cmax : nd ))
      fi
    fi

    scale_ng "$ng" "$nmin" "$nd" "$nmax"
    awk -v n="$ng" '$1 != n' "$sf" > "$sf.tmp"; mv "$sf.tmp" "$sf"
    log "$ng: $cdes -> $nd nodes (min=$nmin max=$nmax)"
  done
  log "Done. Nodes take ~2-4 minutes to join. Check with: ./node.sh status"
}

cmd_create() {
  local n="${1:-$DEFAULT_COUNT}" name role subnets first max
  local -a sub
  is_count "$n" || die "N must be a number >= 1"

  name="ng-${INSTANCE_TYPE//./-}-$(date +%m%d%H%M)"
  max=$(( n > 3 ? n : 3 ))
  role="${NODE_ROLE_ARN:-}"
  subnets="${SUBNETS:-}"

  # Copy IAM role + subnets from an existing nodegroup (even one scaled to 0)
  if [[ -z "$role" || -z "$subnets" ]]; then
    first=$(list_ngs | awk '{print $1}')
    if [[ -n "$first" ]]; then
      if [[ -z "$role" ]]; then
        role=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --region "$REGION" \
          --nodegroup-name "$first" --query 'nodegroup.nodeRole' --output text)
      fi
      if [[ -z "$subnets" ]]; then
        subnets=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --region "$REGION" \
          --nodegroup-name "$first" --query 'nodegroup.subnets[]' --output text)
      fi
      log "Using IAM role and subnets from existing nodegroup '$first'"
    fi
  fi

  # No nodegroup to copy from: let eksctl create the role/subnets
  if [[ -z "$role" || -z "$subnets" ]]; then
    if command -v eksctl >/dev/null 2>&1; then
      log "Creating nodegroup '$name' with eksctl ($n x $INSTANCE_TYPE)"
      eksctl create nodegroup --cluster "$CLUSTER" --region "$REGION" --name "$name" \
        --managed --node-type "$INSTANCE_TYPE" --nodes "$n" --nodes-min 1 --nodes-max "$max"
      return
    fi
    die "No existing nodegroup to copy from. Install eksctl, or set NODE_ROLE_ARN and SUBNETS env vars."
  fi

  subnets="${subnets//,/ }"
  read -r -a sub <<< "$subnets"

  log "Creating nodegroup '$name' ($n x $INSTANCE_TYPE)"
  aws eks create-nodegroup --cluster-name "$CLUSTER" --region "$REGION" \
    --nodegroup-name "$name" \
    --node-role "$role" \
    --subnets "${sub[@]}" \
    --instance-types "$INSTANCE_TYPE" \
    --ami-type AL2023_x86_64_STANDARD \
    --capacity-type ON_DEMAND \
    --scaling-config "minSize=1,maxSize=$max,desiredSize=$n" \
    --query 'nodegroup.status' --output text
  log "Creation started. Takes ~3-5 minutes. Check with: ./node.sh status"
}

cmd_status() {
  local ng out
  local -a all
  out=$(list_ngs)
  read -r -a all <<< "$out" || true
  if [[ ${#all[@]} -eq 0 ]]; then log "No managed nodegroups"; return; fi
  printf '%-34s %-10s %-4s %-7s %-4s %s\n' NODEGROUP STATUS MIN DESIRED MAX TYPES
  for ng in "${all[@]}"; do
    aws eks describe-nodegroup --cluster-name "$CLUSTER" --region "$REGION" \
      --nodegroup-name "$ng" \
      --query 'nodegroup.[nodegroupName,status,scalingConfig.minSize,scalingConfig.desiredSize,scalingConfig.maxSize,join(`,`,instanceTypes)]' \
      --output text | awk -F'\t' '{printf "%-34s %-10s %-4s %-7s %-4s %s\n",$1,$2,$3,$4,$5,$6}'
  done
}

# ---------- main ----------
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--cluster)   CLUSTER="${2:?missing value}"; shift 2 ;;
    -r|--region)    REGION="${2:?missing value}"; shift 2 ;;
    -n|--nodegroup) NODEGROUP="${2:?missing value}"; shift 2 ;;
    -y|--yes)       YES=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              ARGS+=("$1"); shift ;;
  esac
done

CMD="${ARGS[0]:-}"
ARG1="${ARGS[1]:-}"

if [[ -z "$CMD" ]]; then usage; exit 1; fi

need aws
aws sts get-caller-identity >/dev/null 2>&1 || die "AWS credentials not configured (run 'aws configure' or set a profile)"
detect_target

case "$CMD" in
  delete|down|scale-down) cmd_delete ;;
  add|up|scale-up)        cmd_add "$ARG1" ;;
  create|new)             cmd_create "$ARG1" ;;
  status|list)            cmd_status ;;
  *) usage; die "Unknown command: $CMD" ;;
esac
