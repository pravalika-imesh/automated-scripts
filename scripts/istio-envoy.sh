#!/usr/bin/env bash
# Istio 1.31.4 + Bookinfo + Envoy Gateway v1.9.4 (NodePort) + ALB (ACM TLS) for bookinfo.dev.imesh.ai
# Needs: kubectl, helm, curl, tar, and a working kube context.
set -euo pipefail

ISTIO_VERSION="${ISTIO_VERSION:-1.31.4}"
EG_VERSION="${EG_VERSION:-v1.9.4}"
NS="${NS:-default}"
DOMAIN="${DOMAIN:-bookinfo.dev.imesh.ai}"
CERT_ARN="${CERT_ARN:-arn:aws:acm:us-east-1:015896286334:certificate/5fef7917-1d7b-4165-94df-3ec307d95f7a}"
NODEPORT="${NODEPORT:-30080}"
EG_NS="envoy-gateway-system"
EG_SVC="envoy-bookinfo"          # fixed name for the Envoy proxy Service
CREATE_ALB="${CREATE_ALB:-true}" # set false if you create the ALB/NodePort exposure yourself

for c in kubectl helm curl tar; do
  command -v "$c" >/dev/null || { echo "ERROR: $c not found"; exit 1; }
done
ISTIO_MINOR=$(echo "$ISTIO_VERSION" | cut -d. -f1,2)
echo ">> Istio $ISTIO_VERSION | Envoy Gateway $EG_VERSION | $DOMAIN | NodePort $NODEPORT"

# ---------- 1. istioctl + Istio ----------
OS=$(uname -s | tr '[:upper:]' '[:lower:]'); ARCH=$(uname -m)
case "$OS-$ARCH" in
  linux-x86_64)  PKG="linux-amd64" ;;
  linux-aarch64|linux-arm64) PKG="linux-arm64" ;;
  darwin-arm64)  PKG="osx-arm64" ;;
  darwin-x86_64) PKG="osx" ;;
  *) echo "Unsupported platform $OS-$ARCH"; exit 1 ;;
esac
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
echo ">> Downloading istioctl $ISTIO_VERSION..."
curl -fsSL "https://github.com/istio/istio/releases/download/${ISTIO_VERSION}/istioctl-${ISTIO_VERSION}-${PKG}.tar.gz" \
  | tar -xz -C "$WORK"

echo ">> Installing Istio (profile=default)..."
"$WORK/istioctl" install --set profile=default -y
kubectl -n istio-system rollout status deploy/istiod --timeout=300s

# ---------- 2. Bookinfo ----------
echo ">> Deploying Bookinfo in '$NS'..."
kubectl create ns "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl label ns "$NS" istio-injection=enabled --overwrite
kubectl apply -n "$NS" -f \
  "https://raw.githubusercontent.com/istio/istio/release-${ISTIO_MINOR}/samples/bookinfo/platform/kube/bookinfo.yaml"
for d in productpage-v1 details-v1 reviews-v1 reviews-v2 reviews-v3 ratings-v1; do
  kubectl -n "$NS" rollout status deploy/$d --timeout=300s
done

# ---------- 3. Envoy Gateway ----------
echo ">> Installing Envoy Gateway $EG_VERSION..."
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --version "$EG_VERSION" -n "$EG_NS" --create-namespace --wait --timeout 5m
kubectl -n "$EG_NS" wait --for=condition=Available deploy/envoy-gateway --timeout=300s

# ---------- 4. NodePort EnvoyProxy + GatewayClass + Gateway + HTTPRoute ----------
echo ">> Applying EnvoyProxy (NodePort $NODEPORT), GatewayClass, Gateway, HTTPRoute..."
kubectl apply -f - <<EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: nodeport-proxy
  namespace: ${EG_NS}
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyService:
        name: ${EG_SVC}
        type: NodePort
        externalTrafficPolicy: Cluster
        patch:
          type: StrategicMerge
          value:
            spec:
              ports:
                - port: 80
                  nodePort: ${NODEPORT}
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: nodeport-proxy
    namespace: ${EG_NS}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: bookinfo-gw
  namespace: ${NS}
spec:
  gatewayClassName: eg
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      hostname: ${DOMAIN}
      allowedRoutes:
        namespaces:
          from: Same
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: bookinfo
  namespace: ${NS}
spec:
  parentRefs:
    - name: bookinfo-gw
  hostnames:
    - ${DOMAIN}
  rules:
    - matches:
        - path: { type: Exact,      value: /productpage }
        - path: { type: PathPrefix, value: /static }
        - path: { type: Exact,      value: /login }
        - path: { type: Exact,      value: /logout }
        - path: { type: PathPrefix, value: /api/v1/products }
      backendRefs:
        - name: productpage
          port: 9080
EOF
kubectl -n "$NS" wait --for=condition=Programmed gateway/bookinfo-gw --timeout=300s

# ---------- 5. ALB (TLS via ACM) -> NodePort ----------
ALB_HOST=""
if [[ "$CREATE_ALB" == "true" ]]; then
  if ! kubectl get ingressclass alb >/dev/null 2>&1; then
    echo "WARN: IngressClass 'alb' not found (AWS Load Balancer Controller missing?). Skipping ALB."
  else
    echo ">> Creating ALB Ingress with ACM cert..."
    kubectl apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: bookinfo-alb
  namespace: ${EG_NS}
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: instance
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80},{"HTTPS":443}]'
    alb.ingress.kubernetes.io/ssl-redirect: "443"
    alb.ingress.kubernetes.io/certificate-arn: ${CERT_ARN}
    alb.ingress.kubernetes.io/healthcheck-path: /productpage
    alb.ingress.kubernetes.io/success-codes: "200-404"
spec:
  ingressClassName: alb
  rules:
    - host: ${DOMAIN}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ${EG_SVC}
                port:
                  number: 80
EOF
    echo ">> Waiting for ALB hostname..."
    for i in $(seq 1 40); do
      ALB_HOST=$(kubectl -n "$EG_NS" get ingress bookinfo-alb \
        -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
      [[ -n "$ALB_HOST" ]] && break
      sleep 10
    done
  fi
fi

# ---------- 6. Summary ----------
NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
echo
echo "=============================================================="
echo " Istio $ISTIO_VERSION | Envoy Gateway $EG_VERSION"
echo " Envoy Service : $EG_NS/$EG_SVC  (NodePort $NODEPORT)"
echo " Test via node : curl -H 'Host: $DOMAIN' http://$NODE_IP:$NODEPORT/productpage"
if [[ -n "$ALB_HOST" ]]; then
  echo " ALB hostname  : $ALB_HOST"
  echo " Route53       : CNAME (or alias) $DOMAIN -> $ALB_HOST"
  echo " URL           : https://$DOMAIN/productpage"
fi
echo "=============================================================="
