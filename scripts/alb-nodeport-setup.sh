#!/usr/bin/env bash
# alb-nodeport-setup.sh
# Recreates the "reliable demo" load-balancing setup in one go:
#   ALB (HTTPS 443, ACM cert) -> Target Group (HTTP :32080, health 200-499)
#     -> worker nodes (SG allows 32080) -> Envoy Gateway Service (NodePort 32080)
#     -> Gateway + HTTPRoute (no annotations)
#
# Idempotent: safe to re-run after scaling nodes or deleting the ALB.
#
# Usage:
#   ./alb-nodeport-setup.sh
#   DOMAIN=aria-platfrom.dev.imesh.ai APP_NS=imesh APP_SVC=imesh-ui APP_PORT=3080 ./alb-nodeport-setup.sh
#
# Env vars (all optional unless noted):
#   REGION        AWS region                      (default: us-east-1)
#   CLUSTER       EKS cluster name                (default: from current kubectl context)
#   DOMAIN        hostname served by the ALB      (default: aria-platfrom.dev.imesh.ai)
#   CERT_ARN      ACM cert ARN                    (default: auto-detect ISSUED cert covering DOMAIN)
#   APP_NS / APP_SVC / APP_PORT   backend Service for the HTTPRoute. If APP_SVC is unset,
#                 Gateway/HTTPRoute creation is skipped (only GatewayClass/EnvoyProxy applied).
#   GATEWAY_NAME  Gateway name                    (default: demo-gateway)
#   OPEN_NODEPORT_TO_WORLD=1   open 32080 to 0.0.0.0/0 instead of only the ALB SG
#   HOSTED_ZONE_ID  Route53 zone to UPSERT an alias record for DOMAIN (default: auto-detect, else just prints)
#   SKIP_DNS=1    never touch Route53

set -euo pipefail

REGION="${REGION:-us-east-1}"
CLUSTER="${CLUSTER:-$(kubectl config current-context | sed 's#.*/##; s#.*@##; s#\..*##')}"
DOMAIN="${DOMAIN:-aria-platfrom.dev.imesh.ai}"
NODEPORT=32080
GATEWAY_NAME="${GATEWAY_NAME:-demo-gateway}"
ALB_NAME="$(echo "demo-alb-${CLUSTER}" | cut -c1-32)"
TG_NAME="$(echo "demo-tg-${CLUSTER}" | cut -c1-32)"
ALB_SG_NAME="${ALB_NAME}-sg"
export AWS_DEFAULT_REGION="$REGION"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[warn] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[error] %s\033[0m\n' "$*"; exit 1; }

command -v aws >/dev/null     || die "aws CLI not found"
command -v kubectl >/dev/null || die "kubectl not found"
[ -n "$CLUSTER" ] || die "Could not detect cluster name; set CLUSTER=<name>"

echo "Cluster: $CLUSTER | Region: $REGION | Domain: $DOMAIN | ALB: $ALB_NAME"

# ---------------------------------------------------------------- 1. Gateway API objects
log "1/8  GatewayClass + EnvoyProxy (NodePort $NODEPORT)"
kubectl get crd envoyproxies.gateway.envoyproxy.io >/dev/null 2>&1 \
  || die "Envoy Gateway CRDs not found - install Envoy Gateway first"

kubectl create namespace envoy-gateway-system --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f - <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: envoy-gateway
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: eg
    namespace: envoy-gateway-system
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: eg
  namespace: envoy-gateway-system
spec:
  routingType: Service
  provider:
    type: Kubernetes
    kubernetes:
      envoyService:
        type: NodePort
        patch:
          value:
            spec:
              ports:
                - name: http-80
                  protocol: TCP
                  port: 80
                  nodePort: ${NODEPORT}
  telemetry:
    accessLog:
      settings:
        - sinks:
            - type: File
              file:
                path: /dev/stdout
EOF

# ---------------------------------------------------------------- 2. Gateway + HTTPRoute
log "2/8  Gateway + HTTPRoute"
if [ -n "${APP_SVC:-}" ]; then
  APP_NS="${APP_NS:-default}"
  APP_PORT="${APP_PORT:-80}"
  kubectl apply -f - <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: ${GATEWAY_NAME}
  namespace: ${APP_NS}
spec:
  gatewayClassName: envoy-gateway
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Same
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${GATEWAY_NAME}-route
  namespace: ${APP_NS}
spec:
  parentRefs:
    - name: ${GATEWAY_NAME}
  hostnames:
    - ${DOMAIN}
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      backendRefs:
        - name: ${APP_SVC}
          port: ${APP_PORT}
EOF
else
  warn "APP_SVC not set - skipping Gateway/HTTPRoute (assuming they already exist)"
fi

# ---------------------------------------------------------------- 3. Discover network + nodes
log "3/8  Discovering VPC, subnets, nodes"
VPC=$(aws eks describe-cluster --name "$CLUSTER" --query 'cluster.resourcesVpcConfig.vpcId' --output text)
[ -n "$VPC" ] && [ "$VPC" != "None" ] || die "Could not find VPC for cluster $CLUSTER"
echo "VPC: $VPC"

INSTANCE_IDS=$(kubectl get nodes -o jsonpath='{range .items[*]}{.spec.providerID}{"\n"}{end}' \
  | sed 's#.*/##' | grep '^i-' | tr '\n' ' ' || true)
[ -n "$INSTANCE_IDS" ] || die "No EC2 worker nodes found in the cluster"
echo "Nodes: $INSTANCE_IDS"

# One public subnet per AZ so the ALB covers every AZ the nodes can land in
SUBNET_LINES=$(aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC" "Name=tag:kubernetes.io/role/elb,Values=1" \
  --query 'Subnets[].[AvailabilityZone,SubnetId]' --output text)
if [ -z "$SUBNET_LINES" ]; then
  warn "No subnets tagged kubernetes.io/role/elb=1; falling back to map-public-ip subnets"
  SUBNET_LINES=$(aws ec2 describe-subnets \
    --filters "Name=vpc-id,Values=$VPC" "Name=map-public-ip-on-launch,Values=true" \
    --query 'Subnets[].[AvailabilityZone,SubnetId]' --output text)
fi
SUBNETS=$(echo "$SUBNET_LINES" | sort -k1,1 -u | awk '{print $2}' | tr '\n' ' ')
[ "$(echo "$SUBNETS" | wc -w)" -ge 2 ] || die "Need public subnets in at least 2 AZs (found: $SUBNETS)"
echo "ALB subnets: $SUBNETS"

# ---------------------------------------------------------------- 4. Security groups
log "4/8  Security groups"
ALB_SG=$(aws ec2 describe-security-groups \
  --filters "Name=group-name,Values=$ALB_SG_NAME" "Name=vpc-id,Values=$VPC" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [ -z "$ALB_SG" ] || [ "$ALB_SG" = "None" ]; then
  ALB_SG=$(aws ec2 create-security-group --group-name "$ALB_SG_NAME" \
    --description "ALB for $CLUSTER demos" --vpc-id "$VPC" --query GroupId --output text)
  echo "Created ALB SG $ALB_SG"
else
  echo "Reusing ALB SG $ALB_SG"
fi
for p in 80 443; do
  aws ec2 authorize-security-group-ingress --group-id "$ALB_SG" --protocol tcp --port "$p" \
    --cidr 0.0.0.0/0 >/dev/null 2>&1 || true
done

NODE_SGS=$(aws ec2 describe-instances --instance-ids $INSTANCE_IDS \
  --query 'Reservations[].Instances[].SecurityGroups[].GroupId' --output text | tr '\t' '\n' | sort -u)
for sg in $NODE_SGS; do
  if [ "${OPEN_NODEPORT_TO_WORLD:-0}" = "1" ]; then
    aws ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port $NODEPORT \
      --cidr 0.0.0.0/0 >/dev/null 2>&1 || true
  else
    aws ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port $NODEPORT \
      --source-group "$ALB_SG" >/dev/null 2>&1 || true
  fi
  echo "Node SG $sg: port $NODEPORT allowed"
done

# ---------------------------------------------------------------- 5. Certificate
log "5/8  ACM certificate"
cert_covers() {  # $1=cert arn  $2=domain
  local names n
  names=$(aws acm describe-certificate --certificate-arn "$1" \
    --query 'Certificate.SubjectAlternativeNames' --output text)
  for n in $names; do
    case "$n" in
      "$2") return 0 ;;
      \*.*) [ "${2#*.}" = "${n#\*.}" ] && return 0 ;;
    esac
  done
  return 1
}
if [ -z "${CERT_ARN:-}" ]; then
  for arn in $(aws acm list-certificates --certificate-statuses ISSUED \
      --query 'CertificateSummaryList[].CertificateArn' --output text); do
    if cert_covers "$arn" "$DOMAIN"; then CERT_ARN="$arn"; break; fi
  done
fi
[ -n "${CERT_ARN:-}" ] || die "No ISSUED ACM cert in $REGION covers $DOMAIN; pass CERT_ARN=..."
echo "Cert: $CERT_ARN"

# ---------------------------------------------------------------- 6. Target group
log "6/8  Target group (HTTP :$NODEPORT, health 200-499)"
TG_ARN=$(aws elbv2 describe-target-groups --names "$TG_NAME" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)
if [ -z "$TG_ARN" ] || [ "$TG_ARN" = "None" ]; then
  TG_ARN=$(aws elbv2 create-target-group --name "$TG_NAME" --protocol HTTP --port $NODEPORT \
    --vpc-id "$VPC" --target-type instance \
    --health-check-protocol HTTP --health-check-port traffic-port --health-check-path / \
    --matcher HttpCode=200-499 \
    --query 'TargetGroups[0].TargetGroupArn' --output text)
  echo "Created TG"
else
  aws elbv2 modify-target-group --target-group-arn "$TG_ARN" --matcher HttpCode=200-499 >/dev/null
  echo "Reusing TG"
fi

# Register current nodes, drop stale ones (nodes that were scaled away)
CURRENT=$(aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].Target.Id' --output text || true)
for id in $CURRENT; do
  case " $INSTANCE_IDS " in *" $id "*) ;; *)
    aws elbv2 deregister-targets --target-group-arn "$TG_ARN" --targets Id="$id" >/dev/null || true ;;
  esac
done
aws elbv2 register-targets --target-group-arn "$TG_ARN" \
  --targets $(for i in $INSTANCE_IDS; do printf 'Id=%s ' "$i"; done)

# Attach TG to the node ASG(s) so future scale-ups/downs register automatically
ASGS=$(aws ec2 describe-instances --instance-ids $INSTANCE_IDS \
  --query 'Reservations[].Instances[].Tags[?Key==`aws:autoscaling:groupName`].Value[]' \
  --output text | tr '\t' '\n' | sort -u)
for asg in $ASGS; do
  aws autoscaling attach-load-balancer-target-groups --auto-scaling-group-name "$asg" \
    --target-group-arns "$TG_ARN" >/dev/null 2>&1 \
    && echo "Attached TG to ASG $asg (nodes auto-register on scaling)" \
    || warn "Could not attach TG to ASG $asg (nodes registered manually only)"
done

# ---------------------------------------------------------------- 7. ALB + listeners
log "7/8  ALB + listeners"
ALB_ARN=$(aws elbv2 describe-load-balancers --names "$ALB_NAME" \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)
if [ -z "$ALB_ARN" ] || [ "$ALB_ARN" = "None" ]; then
  ALB_ARN=$(aws elbv2 create-load-balancer --name "$ALB_NAME" --type application \
    --scheme internet-facing --security-groups "$ALB_SG" --subnets $SUBNETS \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  echo "Created ALB"
else
  aws elbv2 set-subnets --load-balancer-arn "$ALB_ARN" --subnets $SUBNETS >/dev/null
  aws elbv2 set-security-groups --load-balancer-arn "$ALB_ARN" --security-groups "$ALB_SG" >/dev/null
  echo "Reusing ALB"
fi
aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB_ARN"
ALB_DNS=$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'LoadBalancers[0].DNSName' --output text)
ALB_ZONE=$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)

L443=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[?Port==`443`].ListenerArn' --output text)
if [ -z "$L443" ]; then
  aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTPS --port 443 \
    --certificates CertificateArn="$CERT_ARN" --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06 \
    --default-actions Type=forward,TargetGroupArn="$TG_ARN" >/dev/null
else
  aws elbv2 modify-listener --listener-arn "$L443" --certificates CertificateArn="$CERT_ARN" \
    --default-actions Type=forward,TargetGroupArn="$TG_ARN" >/dev/null
fi
L80=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[?Port==`80`].ListenerArn' --output text)
if [ -z "$L80" ]; then
  aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTP --port 80 \
    --default-actions 'Type=redirect,RedirectConfig={Protocol=HTTPS,Port=443,StatusCode=HTTP_301}' >/dev/null
fi
echo "ALB DNS: $ALB_DNS"

# ---------------------------------------------------------------- 8. DNS + verification
log "8/8  DNS + verification"
if [ "${SKIP_DNS:-0}" != "1" ]; then
  ZONE="${HOSTED_ZONE_ID:-}"
  if [ -z "$ZONE" ]; then
    ROOT=$(echo "$DOMAIN" | awk -F. '{print $(NF-1)"."$NF}')
    ZONE=$(aws route53 list-hosted-zones-by-name --dns-name "$ROOT" --max-items 1 \
      --query "HostedZones[?Name=='${ROOT}.'].Id" --output text 2>/dev/null | sed 's#/hostedzone/##' || true)
  fi
  if [ -n "$ZONE" ]; then
    aws route53 change-resource-record-sets --hosted-zone-id "$ZONE" --change-batch "{
      \"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{
        \"Name\":\"$DOMAIN\",\"Type\":\"A\",
        \"AliasTarget\":{\"HostedZoneId\":\"$ALB_ZONE\",\"DNSName\":\"$ALB_DNS\",\"EvaluateTargetHealth\":true}}}]}" >/dev/null
    echo "Route53 alias updated: $DOMAIN -> $ALB_DNS"
  else
    warn "No Route53 zone found. Point $DOMAIN (CNAME) at: $ALB_DNS"
  fi
fi

echo "Waiting for targets to become healthy (up to ~3 min)..."
for i in $(seq 1 18); do
  HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query 'length(TargetHealthDescriptions[?TargetHealth.State==`healthy`])' --output text)
  echo "  healthy targets: $HEALTHY"
  [ "$HEALTHY" != "0" ] && break
  sleep 10
done
[ "$HEALTHY" != "0" ] || warn "No healthy targets - check: kubectl get svc -n envoy-gateway-system (nodePort must be $NODEPORT) and node SG rules"

kubectl get svc -n envoy-gateway-system 2>/dev/null | grep -E "NAME|$NODEPORT" || true
echo
echo "Test:  curl -I --resolve ${DOMAIN}:443:\$(dig +short ${ALB_DNS} | head -1) https://${DOMAIN}/"
echo "Done:  https://${DOMAIN}/"
