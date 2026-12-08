#!/usr/bin/env bash
# gateway-setup.sh
# Step 1 of 2: makes the app reachable inside the cluster on NodePort 32080.
# Step 2 is ./alb-nodeport-setup.sh (ALB -> NodePort 32080).
#
# Creates: GatewayClass + EnvoyProxy (NodePort 32080), Gateway, HTTPRoute.
#
# Usage:
#   ./gateway-setup.sh <namespace> <service> [port]
#   DOMAIN=demo2.dev.imesh.ai ./gateway-setup.sh my-ns my-svc
#
# Env vars (optional):
#   DOMAIN        hostname for the HTTPRoute   (default: aria-platfrom.dev.imesh.ai)
#   GATEWAY_NAME  Gateway name                 (default: demo-gateway)
#   PORT          Service port (or pass as 3rd arg; auto-detected if the Service has one port)

set -euo pipefail

NS="${1:-}"
SVC="${2:-}"
PORT="${3:-${PORT:-}}"
DOMAIN="${DOMAIN:-aria-platfrom.dev.imesh.ai}"
GATEWAY_NAME="${GATEWAY_NAME:-demo-gateway}"
NODEPORT=32080

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[warn] %s\033[0m\n' "$*"; }
die() { printf '\033[1;31m[error] %s\033[0m\n' "$*"; exit 1; }

[ -n "$NS" ] && [ -n "$SVC" ] || die "Usage: $0 <namespace> <service> [port]"
command -v kubectl >/dev/null || die "kubectl not found"

echo "Context: $(kubectl config current-context)"
echo "Namespace: $NS | Service: $SVC | Domain: $DOMAIN | Gateway: $GATEWAY_NAME"

# ---------------------------------------------------------------- checks
log "1/5  Checking prerequisites"
kubectl get crd envoyproxies.gateway.envoyproxy.io >/dev/null 2>&1 \
  || die "Envoy Gateway is not installed on this cluster (CRDs missing). Install it first."
kubectl get ns "$NS" >/dev/null 2>&1 || die "Namespace '$NS' not found"
kubectl get svc "$SVC" -n "$NS" >/dev/null 2>&1 || die "Service '$SVC' not found in namespace '$NS'"

if [ -z "$PORT" ]; then
  PORTS=$(kubectl get svc "$SVC" -n "$NS" -o jsonpath='{.spec.ports[*].port}')
  if [ "$(echo "$PORTS" | wc -w)" -eq 1 ]; then
    PORT="$PORTS"
    echo "Auto-detected service port: $PORT"
  else
    die "Service has multiple ports ($PORTS). Pass one as the 3rd argument."
  fi
fi

# ---------------------------------------------------------------- gatewayclass + envoyproxy
log "2/5  GatewayClass + EnvoyProxy (NodePort $NODEPORT)"
kubectl create namespace envoy-gateway-system --dry-run=client -o yaml | kubectl apply -f - 2>/dev/null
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

# ---------------------------------------------------------------- conflict check
log "3/5  Checking for other Gateways on this class"
OTHERS=$(kubectl get gateways -A \
  -o jsonpath='{range .items[?(@.spec.gatewayClassName=="envoy-gateway")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' \
  2>/dev/null | grep -v "^${NS}/${GATEWAY_NAME}$" || true)
if [ -n "$OTHERS" ]; then
  warn "Other Gateways already use class envoy-gateway (only one can own NodePort $NODEPORT):"
  echo "$OTHERS"
fi

# ---------------------------------------------------------------- gateway + httproute
log "4/5  Gateway + HTTPRoute"
kubectl apply -f - <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: ${GATEWAY_NAME}
  namespace: ${NS}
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
  namespace: ${NS}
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
        - name: ${SVC}
          port: ${PORT}
EOF

# ---------------------------------------------------------------- verify
log "5/5  Waiting for Gateway to be ready"
kubectl wait --for=condition=Programmed "gateway/${GATEWAY_NAME}" -n "$NS" --timeout=180s \
  || warn "Gateway not Programmed yet - check: kubectl describe gateway ${GATEWAY_NAME} -n ${NS}"

echo
kubectl get gateway,httproute -n "$NS"
echo
echo "Envoy service (should show 80:${NODEPORT}/TCP):"
kubectl get svc -n envoy-gateway-system | grep -E "NAME|${NODEPORT}" || warn "No Envoy service with nodePort ${NODEPORT} yet"
echo
echo "Next: ./alb-nodeport-setup.sh   (DOMAIN=${DOMAIN})"
