#!/bin/bash

set -e

USER_NAME="mahesh"
POLICY_NAME="Mahesh-EKS-EC2-ELB-FullAccess"
POLICY_FILE="/tmp/${POLICY_NAME}.json"

echo "==> Creating IAM policy..."

cat > "$POLICY_FILE" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "ec2:*"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "eks:*"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "elasticloadbalancing:*"
      ],
      "Resource": "*"
    }
  ]
}
EOF

# --------------------------------------------------
# 1. Create IAM user if it doesn't exist
# --------------------------------------------------

if aws iam get-user --user-name "$USER_NAME" >/dev/null 2>&1; then
    echo "==> IAM user '$USER_NAME' already exists"
else
    echo "==> Creating IAM user '$USER_NAME'..."
    aws iam create-user --user-name "$USER_NAME"
fi

# --------------------------------------------------
# 2. Create policy if it doesn't exist
# --------------------------------------------------

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"

if aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
    echo "==> Policy already exists: $POLICY_NAME"
else
    echo "==> Creating policy: $POLICY_NAME"

    aws iam create-policy \
        --policy-name "$POLICY_NAME" \
        --policy-document "file://$POLICY_FILE"
fi

# --------------------------------------------------
# 3. Attach policy to mahesh
# --------------------------------------------------

echo "==> Attaching policy to $USER_NAME..."

aws iam attach-user-policy \
    --user-name "$USER_NAME" \
    --policy-arn "$POLICY_ARN"

# --------------------------------------------------
# 4. Verify
# --------------------------------------------------

echo
echo "=========================================="
echo " Mahesh IAM User Setup Complete"
echo "=========================================="

echo
echo "User:"
aws iam get-user \
    --user-name "$USER_NAME" \
    --query 'User.Arn' \
    --output text

echo
echo "Attached policies:"
aws iam list-attached-user-policies \
    --user-name "$USER_NAME"

echo
echo "Permissions:"
echo "  EC2                  : FULL"
echo "  EKS                  : FULL"
echo "  Elastic Load Balancer: FULL"

echo
echo "Policy ARN:"
echo "$POLICY_ARN"

rm -f "$POLICY_FILE"
