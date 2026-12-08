#!/usr/bin/env bash
# cert-manager.
#
# config.enableGatewayAPI=true is the whole reason for the custom values. Without
# it cert-manager ignores Gateway resources entirely: the HTTP-01 solver never
# creates its HTTPRoute, and every Order sits "pending" forever with no error on
# the Certificate. That failure ate an afternoon on test-chat and devportal.
source "$(dirname "$0")/lib/common.sh"
guard_context

# THE GATEWAY API CRDs MUST EXIST BEFORE cert-manager STARTS.
#
# With enableGatewayAPI=true, cert-manager's gateway-shim controller checks for
# gateway.networking.k8s.io ONCE, at startup. On a fresh cluster nothing has
# installed it yet -- 03-envoy-gateway.sh does, and that is the NEXT script --
# so the pod exits and CrashLoopBackOffs, and the `--wait` below burns its full
# 10-minute timeout before failing on what reads like a broken chart.
#
# Taken from the Envoy Gateway chart 03 uses, so there is one Gateway API
# version on the cluster rather than two. --server-side because 03 applies the
# same CRDs server-side: a client-side apply here leaves a last-applied
# annotation that collides with it. The experimental channel carries
# BackendTLSPolicy v1alpha3, which 15-ai-gateway-quota.sh needs and the
# standard channel does not have.
#
# --force-conflicts --field-manager=helm, and BOTH matter:
#
#   Without --force-conflicts, re-running this on a cluster where Envoy Gateway
#   is already installed fails on the two admission policies its Helm release
#   owns (.spec.matchConstraints / .spec.matchResources) -- and under `set -e`
#   that kills the script before cert-manager is ever installed.
#
#   Without --field-manager=helm, forcing makes "kubectl" the owner of those
#   fields, and every later `helm upgrade` of Envoy Gateway then fails with
#   "conflict with kubectl" until ownership is handed back. Claiming the fields
#   AS helm keeps the release able to manage them.
log "gateway API CRDs (${ENVOY_GATEWAY_VERSION}) -- before cert-manager, not after"
helm template gwapi-crds oci://docker.io/envoyproxy/gateway-crds-helm \
  --version "${ENVOY_GATEWAY_VERSION}" \
  --set crds.gatewayAPI.enabled=true \
  --set crds.gatewayAPI.channel=experimental \
  --set crds.envoyGateway.enabled=false \
  | kubectl apply --server-side --force-conflicts --field-manager=helm -f -

log "cert-manager ${CERT_MANAGER_VERSION}"
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version "${CERT_MANAGER_VERSION}" \
  --namespace cert-manager --create-namespace \
  --set crds.enabled=true \
  --set config.apiVersion="controller.config.cert-manager.io/v1alpha1" \
  --set config.kind="ControllerConfiguration" \
  --set config.enableGatewayAPI=true \
  --wait --timeout 10m

wait_rollout deploy cert-manager cert-manager
wait_rollout deploy cert-manager-webhook cert-manager
ok "cert-manager ready"

# The webhook takes a few seconds past Ready to actually admit resources.
# Applying a ClusterIssuer immediately after gets "connection refused" from the
# webhook, which looks like a broken install.
log "waiting for the webhook to admit resources"
for i in $(seq 1 30); do
  if kubectl get clusterissuers.cert-manager.io >/dev/null 2>&1; then ok "API responding"; break; fi
  sleep 5
done
