#!/usr/bin/env bash
set -Eeuo pipefail

echo "Finding all LoadBalancer Services..."

services=$(kubectl get svc -A \
  --field-selector='spec.type=LoadBalancer' \
  -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}')

if [[ -z "${services//[[:space:]]/}" ]]; then
  echo "No LoadBalancer Services found."
  exit 0
fi

printf '%s\n' "$services"
echo
read -r -p "This can interrupt traffic. Continue? (yes/no): " confirm
[[ "$confirm" == "yes" ]] || exit 0

while IFS= read -r svc; do
  [[ -z "$svc" ]] && continue
  namespace="${svc%%/*}"
  name="${svc##*/}"

  echo "Processing $namespace/$name..."
  kubectl get svc "$name" -n "$namespace" -o yaml \
    > "${namespace}-${name}-before-recreate.yaml"

  kubectl patch svc "$name" -n "$namespace" \
    --type=merge -p '{"spec":{"type":"ClusterIP"}}'
  sleep 5
  kubectl patch svc "$name" -n "$namespace" \
    --type=merge -p '{"spec":{"type":"LoadBalancer"}}'

  echo "Waiting for address..."
  address=""
  for attempt in {1..30}; do
    address=$(kubectl get svc "$name" -n "$namespace" \
      -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{.status.loadBalancer.ingress[0].ip}')
    [[ -n "$address" ]] && break
    sleep 10
  done

  if [[ -n "$address" ]]; then
    echo "$namespace/$name -> $address"
  else
    echo "WARNING: No address yet for $namespace/$name"
  fi
done <<< "$services"

echo "Finished."
kubectl get svc -A
kubectl get gtw -A
