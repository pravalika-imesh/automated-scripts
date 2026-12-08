#!/usr/bin/env bash
# Make every LoadBalancer in the current cluster work again.
#
#   ./fix-lbs.sh                 # check everything, fix what is broken
#   ./fix-lbs.sh --dry-run       # say what is wrong, change nothing
#
# Run it after someone deletes load balancers in the AWS console, after nodes
# are replaced, or any time curl against a service stops answering.
#
# ---------------------------------------------------------------------------
# The four ways a LoadBalancer Service stops serving
# ---------------------------------------------------------------------------
#
#  1. THE ELB WAS DELETED IN AWS. The Service keeps the old hostname in
#     .status forever. The service controller reconciles on EVENTS, and a
#     deletion made outside Kubernetes is not an event it sees -- so nothing
#     ever rebuilds it. Any update to the Service IS an event, so a throwaway
#     annotation makes the controller call EnsureLoadBalancer, find no ELB, and
#     build one. The ELB NAME is derived from the Service UID, so it comes back
#     with the same name; only the DNS suffix is new. That is why this script
#     nudges rather than deleting and re-creating the Service -- a recreate
#     changes the UID, changes the ELB name, and takes the workload offline
#     while it happens.
#
#  2. THE NEW HOSTNAME BROKE DNS. A rebuild gives a new DNS suffix, so every
#     Route 53 record pointing at the old hostname now points at nothing and
#     the name stops resolving entirely -- NXDOMAIN, which reads like the
#     record itself was deleted. This script finds records that pointed at the
#     old hostname and repoints them. It only ever touches a record that was
#     already pointing at this exact Service.
#
#  3. NO TARGET PASSES THE HEALTH CHECK. Usually externalTrafficPolicy: Local
#     (only nodes running a backend pod can pass), a healthcheck-port naming
#     the container port instead of traffic-port (the ELB probes the NODEPORT),
#     or an LB placed in AZs where no node runs.
#
#  4. CROSS-ZONE IS OFF ON AN NLB. The NLB has an ENI in every subnet it was
#     given and DNS round-robins across all of them, but without cross-zone an
#     ENI in an AZ with no registered target refuses every connection. The
#     result is a service that fails perhaps a third of the time and works on
#     retry -- which reads as an application fault, not a load balancer setting.
#
# NOT one of the four, and the most common false alarm: curling a port the LB
# does not listen on. A Gateway on port 1975 has nothing on port 80, so
# `curl http://<host>` hangs until it times out. The report at the end prints
# each LB's real ports for exactly this reason.
set -euo pipefail
SCRIPT_NAME="fix-lbs"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

DRY_RUN=false; FIX_DNS=true; FIX_POLICY=false; PROBE=true; ONLY=""

usage() {
  cat <<'USAGE'
Usage:
  ./fix-lbs.sh [options]

Options:
  --dry-run             report problems, change nothing
  --only NS/NAME        just this one Service (default: every LB in the cluster)
  --fix-traffic-policy  also switch externalTrafficPolicy Local -> Cluster when
                        that is what is failing the health check. Off by
                        default: it SNATs the client source IP, which some
                        applications log or authorise against.
  --no-dns              do not repoint Route 53 records after a rebuild
  --no-probe            skip the end-to-end TCP probe
  -h, --help
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --only) ONLY="$2"; shift ;;
    --fix-traffic-policy) FIX_POLICY=true ;;
    --no-dns) FIX_DNS=false ;;
    --no-probe) PROBE=false ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option $1" ;;
  esac
  shift
done

require_tools
detect_cluster
$DRY_RUN && warn "dry run -- nothing will be changed"

# ---------------------------------------------------------------------------
# Tags first. They decide WHERE a rebuilt LB lands.
# ---------------------------------------------------------------------------
# Subnet discovery runs when the LB is created, so a rebuild is the one moment
# the tags matter. Right now means the new LB lands in AZs that have nodes;
# right afterwards would mean rebuilding a second time.
log "subnet tags"
if $DRY_RUN; then
  ok "skipped (dry run)"
else
  ensure_subnet_tags
fi

# ---------------------------------------------------------------------------
# One inventory call each, not one per Service
# ---------------------------------------------------------------------------
# On Windows every aws invocation costs the best part of ten seconds, so a
# per-Service lookup turns a six-service cluster into minutes of waiting.
log "inventory of load balancers in $REGION"
CLB_LIST="$(aws elb describe-load-balancers --region "$REGION" \
              --query 'LoadBalancerDescriptions[].DNSName' --output text 2>/dev/null || true)"
NLB_LIST="$(aws elbv2 describe-load-balancers --region "$REGION" \
              --query 'LoadBalancers[].DNSName' --output text 2>/dev/null || true)"
ALL_LBS=" $(echo "$CLB_LIST $NLB_LIST" | tr 'A-Z' 'a-z' | tr '\t' ' ') "
ok "$(echo $CLB_LIST | wc -w) classic, $(echo $NLB_LIST | wc -w) NLB/ALB"

lb_exists() {
  local h
  h="$(echo "$1" | tr 'A-Z' 'a-z')"
  case "$ALL_LBS" in
    *" $h "*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# Which Services are we looking at
# ---------------------------------------------------------------------------
if [ -n "$ONLY" ]; then
  case "$ONLY" in
    */*) ;;
    *) die "--only takes <namespace>/<name>, got '$ONLY'" ;;
  esac
  SERVICES="$ONLY"
else
  SERVICES="$(kubectl get svc -A -o json |
    jqr '.items[] | select(.spec.type=="LoadBalancer")
         | "\(.metadata.namespace)/\(.metadata.name)"')"
fi
[ -n "$SERVICES" ] || { ok "this cluster has no LoadBalancer Services"; exit 0; }
log "$(echo "$SERVICES" | wc -l) LoadBalancer Service(s)"

REPORT=""
REBUILT=""
PROBLEMS=0

# ---------------------------------------------------------------------------
# Repoint Route 53 records that pointed at a hostname we just replaced
# ---------------------------------------------------------------------------
# Scoped deliberately narrowly: only records whose CURRENT value is the exact
# old hostname of the Service being rebuilt. That makes this a repair of a
# pointer the user already created, never the creation of new DNS.
repoint_dns() {
  local old="$1" new="$2" zid zone name rrtype ttl found=0
  [ -n "$old" ] && [ -n "$new" ] || return 0
  for zid in $(aws route53 list-hosted-zones --query 'HostedZones[].Id' --output text 2>/dev/null); do
    zone="${zid##*/}"
    while read -r name rrtype ttl; do
      [ -n "$name" ] || continue
      found=1
      if $DRY_RUN; then
        warn "would repoint $name -> $new"
        continue
      fi
      if aws route53 change-resource-record-sets --hosted-zone-id "$zone" \
           --change-batch "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"$name\",\"Type\":\"$rrtype\",\"TTL\":${ttl:-60},\"ResourceRecords\":[{\"Value\":\"$new\"}]}}]}" >/dev/null 2>&1; then
        ok "repointed $name -> $new"
      else
        warn "could not repoint $name (need route53:ChangeResourceRecordSets)"
      fi
    done < <(aws route53 list-resource-record-sets --hosted-zone-id "$zone" \
               --query "ResourceRecordSets[?ResourceRecords[?Value=='$old']].[Name,Type,TTL]" \
               --output text 2>/dev/null || true)
  done
  [ "$found" = 0 ] && ok "no DNS record pointed at the old hostname"
  return 0
}

for S in $SERVICES; do
  NS="${S%%/*}"
  NAME="${S##*/}"
  echo
  log "$NS/$NAME"

  SVC_JSON="$(kubectl -n "$NS" get svc "$NAME" -o json 2>/dev/null || true)"
  if [ -z "$SVC_JSON" ]; then
    warn "no such Service"
    PROBLEMS=$((PROBLEMS + 1))
    continue
  fi

  HOST="$(echo "$SVC_JSON" | jqr '.status.loadBalancer.ingress[0].hostname // ""')"
  PORTS="$(echo "$SVC_JSON" | jqr '[.spec.ports[].port] | join(",")')"
  ETP="$(echo "$SVC_JSON" | jqr '.spec.externalTrafficPolicy // "Cluster"')"
  SCHEME="$(echo "$SVC_JSON" | jqr '.metadata.annotations["service.beta.kubernetes.io/aws-load-balancer-scheme"] // "internet-facing"')"
  IS_NLB=false
  case "$(echo "$SVC_JSON" | jqr '.metadata.annotations["service.beta.kubernetes.io/aws-load-balancer-type"] // ""')" in
    nlb|external) IS_NLB=true ;;
  esac

  # -- 1. does the ELB still exist? ---------------------------------------
  NEEDS_REBUILD=false
  if [ -z "$HOST" ]; then
    warn "no address at all -- the LB was never provisioned"
    NEEDS_REBUILD=true
  elif lb_exists "$HOST"; then
    ok "ELB exists: $HOST"
  else
    warn "recorded address does not exist in AWS any more:"
    echo "      $HOST"
    echo "      (deleted outside Kubernetes -- nothing rebuilds it on its own)"
    NEEDS_REBUILD=true
  fi

  if $NEEDS_REBUILD; then
    PROBLEMS=$((PROBLEMS + 1))
    if $DRY_RUN; then
      warn "would nudge the Service to rebuild it"
    else
      OLD="$HOST"
      if ! kubectl -n "$NS" annotate svc "$NAME" \
             "imesh.ai/lb-resync=$(date +%s)" --overwrite >/dev/null; then
        warn "could not annotate -- skipping"
        continue
      fi
      log "nudged; waiting for a new address"
      NEW=""
      for _ in $(seq 1 40); do
        NEW="$(kubectl -n "$NS" get svc "$NAME" \
                 -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
        if [ -n "$NEW" ] && [ "$NEW" != "$OLD" ]; then break; fi
        # An empty .status is progress too: the controller cleared it and is
        # building. Keep waiting rather than declaring failure.
        sleep 10
      done
      if [ -n "$NEW" ] && [ "$NEW" != "$OLD" ]; then
        ok "rebuilt: $NEW"
        HOST="$NEW"
        REBUILT="$REBUILT $NS/$NAME"
        if $FIX_DNS; then
          log "checking Route 53 for records that pointed at the old address"
          repoint_dns "$OLD" "$NEW"
        fi
      elif [ -n "$NEW" ]; then
        # Same hostname back means AWS reused it. Fine, and no DNS to fix.
        ok "rebuilt with the same address: $NEW"
        HOST="$NEW"
      else
        warn "no address after ~7 minutes.  kubectl -n $NS describe svc $NAME"
        continue
      fi
    fi
  fi

  [ -n "$HOST" ] || continue
  ELB="$(elb_name_from_hostname "$HOST")"

  # -- 2. health ----------------------------------------------------------
  if $IS_NLB; then
    ARN="$(aws elbv2 describe-load-balancers --region "$REGION" --names "$ELB" \
             --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"
    if [ -n "$ARN" ] && [ "$ARN" != "None" ]; then
      # Cross-zone. See header note 4 -- this one fails INTERMITTENTLY, which
      # is why it survives casual testing.
      CZ="$(aws elbv2 describe-load-balancer-attributes --region "$REGION" \
              --load-balancer-arn "$ARN" \
              --query "Attributes[?Key=='load_balancing.cross_zone.enabled'].Value" \
              --output text 2>/dev/null || true)"
      if [ "$CZ" != "true" ]; then
        warn "cross-zone load balancing is OFF -- connections landing on an AZ
       with no target are refused, so this fails intermittently and works
       on retry"
        PROBLEMS=$((PROBLEMS + 1))
        if $DRY_RUN; then
          warn "would enable cross-zone"
        elif aws elbv2 modify-load-balancer-attributes --region "$REGION" \
               --load-balancer-arn "$ARN" \
               --attributes Key=load_balancing.cross_zone.enabled,Value=true >/dev/null 2>&1; then
          ok "cross-zone enabled"
        else
          warn "could not enable cross-zone"
        fi
      else
        ok "cross-zone on"
      fi

      HEALTHY=0
      for TG in $(aws elbv2 describe-target-groups --region "$REGION" \
                    --load-balancer-arn "$ARN" \
                    --query 'TargetGroups[].TargetGroupArn' --output text 2>/dev/null); do
        N="$(aws elbv2 describe-target-health --region "$REGION" --target-group-arn "$TG" \
               --query 'length(TargetHealthDescriptions[?TargetHealth.State==`healthy`])' \
               --output text 2>/dev/null || echo 0)"
        HEALTHY=$((HEALTHY + ${N:-0}))
      done
      if [ "$HEALTHY" -gt 0 ]; then
        ok "$HEALTHY healthy target(s)"
      else
        warn "no healthy targets"
        PROBLEMS=$((PROBLEMS + 1))
      fi
    fi
  else
    STATES="$(aws elb describe-instance-health --region "$REGION" \
                --load-balancer-name "$ELB" \
                --query 'InstanceStates[].State' --output text 2>/dev/null || true)"
    IN="$(echo "$STATES" | tr '\t' '\n' | grep -c InService || true)"
    TOT="$(echo "$STATES" | wc -w)"
    if [ "${IN:-0}" -gt 0 ]; then
      ok "$IN/$TOT instance(s) InService"
    else
      warn "no instance is InService"
      PROBLEMS=$((PROBLEMS + 1))
      LB_AZ="$(aws elb describe-load-balancers --region "$REGION" --load-balancer-names "$ELB" \
                 --query 'LoadBalancerDescriptions[0].AvailabilityZones' \
                 --output text 2>/dev/null | tr '\t' ' ')"
      echo "      LB AZs:   $LB_AZ"
      echo "      node AZs: $(node_azs)"
      HCP="$(echo "$SVC_JSON" | jqr '.metadata.annotations["service.beta.kubernetes.io/aws-load-balancer-healthcheck-port"] // ""')"
      if [ -n "$HCP" ] && [ "$HCP" != "traffic-port" ]; then
        warn "healthcheck-port is '$HCP'. The ELB probes the NODEPORT, so a
       container port here fails for every healthy pod. Set it to traffic-port."
      fi
      if [ "$ETP" = "Local" ]; then
        warn "externalTrafficPolicy is Local -- only nodes running a backend
       pod can pass the health check."
        if $FIX_POLICY && ! $DRY_RUN; then
          kubectl -n "$NS" patch svc "$NAME" --type=merge \
            -p '{"spec":{"externalTrafficPolicy":"Cluster"}}' >/dev/null &&
            ok "switched to Cluster (client source IPs are now SNATed)"
        else
          warn "re-run with --fix-traffic-policy to switch it to Cluster"
        fi
      fi
    fi
  fi

  # -- 3. prove it, on a port it actually listens on -----------------------
  PROBE_RESULT="not probed"
  if $PROBE; then
    if [ "$SCHEME" = "internal" ]; then
      PROBE_RESULT="internal LB (not reachable from here)"
      ok "internal scheme -- skipping the probe"
    else
      FIRST="${PORTS%%,*}"
      if timeout 12 bash -c "exec 3<>/dev/tcp/$HOST/$FIRST" 2>/dev/null; then
        PROBE_RESULT="port $FIRST open"
        ok "TCP connect to :$FIRST succeeded"
      else
        PROBE_RESULT="port $FIRST NOT answering"
        warn "TCP connect to :$FIRST failed"
        PROBLEMS=$((PROBLEMS + 1))
      fi
    fi
  fi

  REPORT="${REPORT}${NS}/${NAME}|${HOST}|${PORTS}|${PROBE_RESULT}
"
done

# ---------------------------------------------------------------------------
echo
log "summary"
printf '%s' "$REPORT" | while IFS='|' read -r s h p r; do
  [ -n "$s" ] || continue
  printf '  %-46s %s\n' "$s" "$h"
  printf '  %-46s ports %s  --  %s\n\n' "" "$p" "$r"
done

if [ -n "$REBUILT" ]; then
  warn "rebuilt:$REBUILT"
  warn "their DNS suffix changed. Records that pointed at the old hostnames
       were repointed; anything hard-coded in a config file, a browser
       bookmark or another cluster's manifest was not."
fi

echo
if [ "$PROBLEMS" = 0 ]; then
  ok "all load balancers healthy"
else
  warn "$PROBLEMS problem(s) seen -- see above"
fi
warn "curl the PORTS listed above. A Gateway on 1975 has nothing on port 80,
       and curling 80 hangs until it times out, which looks identical to a
       broken load balancer."
