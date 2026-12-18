#!/usr/bin/env bash
set -euo pipefail

# Configuration
ACTION="${1:-up}"
AWS_REGION="${AWS_REGION:-ap-south-1}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-assignment-eks}"
ECR_REPOSITORY="${ECR_REPOSITORY:-flask-app}"
K8S_NAMESPACE="${K8S_NAMESPACE:-assignment}"
TF_STATE_BUCKET="${TF_STATE_BUCKET:-ishu-terraform-state-bucket}"
TF_LOCK_TABLE="${TF_LOCK_TABLE:-terraform-lock}"

ensure_backend() {
  echo "=== Ensuring Terraform S3 Backend & DynamoDB Lock Table Exist ==="
  if ! aws s3api head-bucket --bucket "$TF_STATE_BUCKET" 2>/dev/null; then
    aws s3api create-bucket \
      --bucket "$TF_STATE_BUCKET" \
      --region "$AWS_REGION" \
      --create-bucket-configuration LocationConstraint="$AWS_REGION"
    aws s3api put-bucket-versioning \
      --bucket "$TF_STATE_BUCKET" \
      --versioning-configuration Status=Enabled
  fi

  if ! aws dynamodb describe-table --table-name "$TF_LOCK_TABLE" --region "$AWS_REGION" >/dev/null 2>&1; then
    aws dynamodb create-table \
      --table-name "$TF_LOCK_TABLE" \
      --attribute-definitions AttributeName=LockID,AttributeType=S \
      --key-schema AttributeName=LockID,KeyType=HASH \
      --billing-mode PAY_PER_REQUEST \
      --region "$AWS_REGION" >/dev/null
    aws dynamodb wait table-exists --table-name "$TF_LOCK_TABLE" --region "$AWS_REGION"
  fi
}

deploy_up() {
  echo "=== 1. Verifying AWS CLI & Credentials ==="
  aws sts get-caller-identity --region "$AWS_REGION"

  AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
  ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  IMAGE_TAG="${GITHUB_SHA:-$(git rev-parse --short HEAD 2>/dev/null || echo latest)}"
  FULL_IMAGE="${ECR_REGISTRY}/${ECR_REPOSITORY}:${IMAGE_TAG}"

  ensure_backend

  echo "=== 2. Provisioning Infrastructure with Terraform ==="
  pushd terraform > /dev/null
  terraform init
  terraform apply -auto-approve
  popd > /dev/null

  echo "=== 3. Ensuring ECR Repository Exists ==="
  aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" --region "$AWS_REGION" >/dev/null 2>&1 || \
    aws ecr create-repository --repository-name "$ECR_REPOSITORY" --region "$AWS_REGION" >/dev/null

  echo "=== 4. Building & Pushing Docker Image to ECR ==="
  aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$ECR_REGISTRY"
  docker buildx build --platform linux/amd64 -t "$FULL_IMAGE" -t "${ECR_REGISTRY}/${ECR_REPOSITORY}:latest" --push ./app

  echo "=== 5. Configuring kubectl for EKS ==="
  aws eks update-kubeconfig --region "$AWS_REGION" --name "$EKS_CLUSTER_NAME"

  echo "=== 6. Deploying Application to Kubernetes ==="
  kubectl apply -f k8s/namespace.yaml
  kubectl apply -f k8s/secrets.yaml
  kubectl apply -f k8s/deployment.yaml
  kubectl apply -f k8s/service.yaml
  kubectl apply -f k8s/ingress.yaml

  kubectl set image deployment/assignment-app flask-app="$FULL_IMAGE" -n "$K8S_NAMESPACE"
  kubectl rollout status deployment/assignment-app -n "$K8S_NAMESPACE" --timeout=180s

  echo "=== Deployment Complete ==="
  kubectl get pods,svc,ingress -n "$K8S_NAMESPACE"
}

destroy_down() {
  echo "=== 1. Verifying AWS CLI & Credentials ==="
  aws sts get-caller-identity --region "$AWS_REGION"

  echo "=== 2. Cleaning Up Kubernetes Resources ==="
  if aws eks update-kubeconfig --region "$AWS_REGION" --name "$EKS_CLUSTER_NAME" >/dev/null 2>&1; then
    kubectl delete -f k8s/ingress.yaml --ignore-not-found=true || true
    kubectl delete -f k8s/service.yaml --ignore-not-found=true || true
    kubectl delete -f k8s/deployment.yaml --ignore-not-found=true || true
    kubectl delete -f k8s/secrets.yaml --ignore-not-found=true || true
    kubectl delete -f k8s/namespace.yaml --ignore-not-found=true || true
  fi

  echo "=== 3. Destroying Infrastructure with Terraform ==="
  pushd terraform > /dev/null
  terraform init
  terraform destroy -auto-approve
  popd > /dev/null

  echo "=== 4. Deleting ECR Repository ==="
  aws ecr delete-repository --repository-name "$ECR_REPOSITORY" --region "$AWS_REGION" --force >/dev/null 2>&1 || true

  echo "=== Teardown Complete ==="
}

case "$ACTION" in
  up)
    deploy_up
    ;;
  down)
    destroy_down
    ;;
  *)
    echo "Usage: $0 {up|down}"
    exit 1
    ;;
esac
