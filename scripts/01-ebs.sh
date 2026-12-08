#!/usr/bin/env bash
# EBS CSI driver + the default StorageClass.
#
# Without the driver every PVC stays Pending and each stateful pod sits in
# ContainerCreating forever, which looks like a scheduling problem.
source "$(dirname "$0")/lib/common.sh"
guard_context

# ---------------------------------------------------------------------------
# 1. Addon
# ---------------------------------------------------------------------------
log "EBS CSI addon"
if kubectl -n kube-system get deploy ebs-csi-controller >/dev/null 2>&1; then
  ok "already installed"
else
  aws eks create-addon --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
    --addon-name aws-ebs-csi-driver >/dev/null 2>&1 || warn "create-addon failed (may already exist)"
  # Wait for the Deployment to EXIST. Do not `rollout status` here: it errors with
  # NotFound until the addon has created it, and the controller cannot become
  # Ready yet anyway (no AWS credentials until pod identity is set up below).
  log "waiting for the controller deployment to be created"
  for _ in $(seq 1 40); do
    kubectl -n kube-system get deploy ebs-csi-controller >/dev/null 2>&1 && break
    sleep 5
  done
  kubectl -n kube-system get deploy ebs-csi-controller >/dev/null 2>&1 \
    || { echo "[FATAL] ebs-csi-controller was not created. Check: aws eks describe-addon --cluster-name $CLUSTER_NAME --addon-name aws-ebs-csi-driver"; exit 1; }
fi

# ---------------------------------------------------------------------------
# 2. Node role policy (kept as a baseline)
# ---------------------------------------------------------------------------
# The addon alone is not enough -- it needs IAM to call the EC2 volume APIs.
# Missing this, PVCs stay Pending with an AccessDenied buried in the
# ebs-csi-controller log rather than on the PVC itself.
log "checking node role has EBS permissions"
ROLE=$(aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --nodegroup-name "$(aws eks list-nodegroups --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
     --query 'nodegroups[0]' --output text)" \
  --query 'nodegroup.nodeRole' --output text 2>/dev/null | awk -F/ '{print $NF}') || true
if [ -n "${ROLE:-}" ]; then
  if aws iam list-attached-role-policies --role-name "$ROLE" \
       --query "AttachedPolicies[?contains(PolicyName,'EBSCSIDriver')]" --output text | grep -q .; then
    ok "$ROLE has AmazonEBSCSIDriverPolicy"
  else
    warn "$ROLE lacks AmazonEBSCSIDriverPolicy -- attaching"
    aws iam attach-role-policy --role-name "$ROLE" \
      --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy
  fi
fi

# ---------------------------------------------------------------------------
# 3. Pod Identity
# ---------------------------------------------------------------------------
# THE NODE ROLE POLICY IS NOT ENOUGH. This is the single most misleading failure
# in the whole setup, and it cost hours before it was understood.
#
# EKS sets the instance metadata hop limit to 1, so a POD cannot reach IMDS at
# all. The driver therefore starts with no AWS credentials whatsoever and
# crash-loops on:
#
#   no EC2 IMDS role found ... context deadline exceeded
#
# which reads like a missing IAM policy -- and stays broken no matter what you
# attach to the node role, because the node role was never the problem. Every
# PVC then sits Pending and every stateful component never starts.
#
# Pod Identity gives the pod its own credentials, bypassing IMDS entirely.
log "EBS CSI pod identity (the node role alone does NOT work)"
aws eks create-addon --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --addon-name eks-pod-identity-agent >/dev/null 2>&1 && ok "pod-identity agent installed" \
  || ok "pod-identity agent present"

# The agent must be running on the nodes before the association can take effect.
for _ in $(seq 1 24); do
  kubectl -n kube-system get ds eks-pod-identity-agent >/dev/null 2>&1 && break
  sleep 5
done
kubectl -n kube-system rollout status ds/eks-pod-identity-agent --timeout=180s >/dev/null 2>&1 \
  && ok "pod-identity agent running" || warn "pod-identity agent not confirmed running yet"

PI_ROLE="EKSPodIdentityEBSCSI-${CLUSTER_NAME}"
TRUST='{
  "Version":"2012-10-17",
  "Statement":[{"Effect":"Allow",
    "Principal":{"Service":"pods.eks.amazonaws.com"},
    "Action":["sts:AssumeRole","sts:TagSession"]}]}'

# The trust policy is rewritten on EVERY run. A role left behind by an earlier
# attempt can have a wrong or missing trust policy, and EKS then rejects the
# association with "Role provided in the request does not exist".
if aws iam get-role --role-name "$PI_ROLE" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$PI_ROLE" --policy-document "$TRUST"
  ok "role $PI_ROLE present (trust policy refreshed)"
else
  aws iam create-role --role-name "$PI_ROLE" --assume-role-policy-document "$TRUST" >/dev/null
  ok "role $PI_ROLE created"
  sleep 10   # IAM propagation
fi
aws iam attach-role-policy --role-name "$PI_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy

# Use the ARN IAM itself reports. An ARN built by hand breaks when the role has
# an IAM path (e.g. /service-role/) -- EKS then says the role does not exist.
PI_ROLE_ARN="$(aws iam get-role --role-name "$PI_ROLE" --query 'Role.Arn' --output text)"
ok "role arn $PI_ROLE_ARN"

# length(associations), NOT associations[0]: the latter prints the literal
# string "None" for an empty list, and `grep -q .` matches "None" happily -- so
# the check concludes an association exists, skips creating it, and reports
# success while the driver crash-loops.
#
# Role and association are checked separately on purpose: the role is
# account-scoped and survives a cluster rebuild, the association is
# cluster-scoped and does not.
ASSOC_COUNT="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" \
  --region "$AWS_REGION" --namespace kube-system --service-account ebs-csi-controller-sa \
  --query 'length(associations)' --output text 2>/dev/null || echo 0)"
if [ "${ASSOC_COUNT:-0}" = "0" ]; then
  aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" \
    --region "$AWS_REGION" --namespace kube-system \
    --service-account ebs-csi-controller-sa \
    --role-arn "$PI_ROLE_ARN" >/dev/null
  ok "pod identity association created"
  # The driver caches its (absent) credentials at startup, so it needs a kick.
  kubectl -n kube-system rollout restart deploy/ebs-csi-controller >/dev/null 2>&1 || true
else
  ok "pod identity association present"
fi

log "waiting for the controller to become Ready"
kubectl -n kube-system rollout status deploy/ebs-csi-controller --timeout=300s \
  || { warn "controller not Ready - check: kubectl -n kube-system logs deploy/ebs-csi-controller -c ebs-plugin --tail=30"; }

# ---------------------------------------------------------------------------
# 4. Subnet tags -- or every ELB fails to provision
# ---------------------------------------------------------------------------
# The in-tree AWS cloud provider discovers subnets by tag and EXCLUDES any
# subnet tagged for a DIFFERENT cluster. In a shared VPC, where the same subnets
# already carry kubernetes.io/cluster/<other> for several clusters, that leaves
# zero suitable subnets and every LoadBalancer Service sits at EXTERNAL-IP
# <pending> forever. The reason appears only in the Service's events:
#
#   could not find any suitable subnets for creating the ELB
#
# The Gateway then reports Programmed=False, which reads like an Envoy Gateway
# problem rather than an AWS tagging one.
#
# 00-preflight.sh only WARNS about this. Doing it here means it is actually
# fixed rather than merely reported.
log "subnet tags"
for S in $(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
    --query 'cluster.resourcesVpcConfig.subnetIds' --output text); do
  aws ec2 create-tags --resources "$S" --region "$AWS_REGION" \
    --tags "Key=kubernetes.io/cluster/${CLUSTER_NAME},Value=shared" \
           "Key=kubernetes.io/role/elb,Value=1" >/dev/null
  ok "$S"
done

# ---------------------------------------------------------------------------
# 5. StorageClass
# ---------------------------------------------------------------------------
# reclaimPolicy: Retain is the point of this class.
#
# With Delete, removing a PVC DESTROYS the underlying EBS volume. Every data
# loss on this cluster came from exactly that: a pod stuck Pending after a node
# event, someone deletes the PVC to "fix" it, and the volume goes too.
# Prometheus was wiped three times this way.
#
# volumeBindingMode: WaitForFirstConsumer so the volume is created in the same
# AZ as the pod that first claims it. Immediate binding pins the volume to an
# arbitrary AZ and the pod may never be schedulable there.
log "StorageClass $SC"
kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${SC}
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
reclaimPolicy: Retain
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
parameters:
  type: gp3
  encrypted: "true"
EOF

# EKS ships gp2 as default. Two defaults makes PVC binding non-deterministic.
if kubectl get sc gp2 >/dev/null 2>&1; then
  kubectl patch sc gp2 -p \
    '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}' >/dev/null
  ok "gp2 demoted (two default StorageClasses makes binding non-deterministic)"
fi

kubectl get sc
