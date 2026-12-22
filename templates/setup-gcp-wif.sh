#!/usr/bin/env bash
# One-shot GCP Cloud Shell setup for GitHub Actions -> Google Cloud Build (Workload Identity Federation OIDC).
# Zero long-lived static GCP JSON keys required.
#
# Usage (run in GCP Cloud Shell or wherever `gcloud` is authenticated):
#   GCP_PROJECT_ID="<your-project-id>" \
#   GITHUB_OWNER="<your-github-owner>" \
#   GCP_REGION="asia-southeast1" \
#   bash templates/setup-gcp-wif.sh
set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:?Set GCP_PROJECT_ID}"
GH_OWNER="${GITHUB_OWNER:?Set GITHUB_OWNER}"
REGION="${GCP_REGION:-asia-southeast1}"
POOL_ID="${WIF_POOL_ID:-github-actions-pool}"
PROVIDER_ID="${WIF_PROVIDER_ID:-github-oidc}"
SA_NAME="${CLOUDBUILD_SA_NAME:-ci-router-cloudbuild}"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

gcloud config set project "${PROJECT_ID}"
PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)')"

echo "=== 1. Enable required GCP APIs ==="
gcloud services enable \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  secretmanager.googleapis.com \
  iam.googleapis.com \
  iamcredentials.googleapis.com \
  sts.googleapis.com

echo "=== 2. Create least-privilege Service Account (${SA_EMAIL}) ==="
gcloud iam service-accounts describe "${SA_EMAIL}" >/dev/null 2>&1 || \
  gcloud iam service-accounts create "${SA_NAME}" --display-name="CI Router Cloud Build Dispatcher"

for role in \
  roles/cloudbuild.builds.editor \
  roles/storage.admin \
  roles/iam.serviceAccountUser \
  roles/viewer; do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="${role}" >/dev/null
done

echo "=== 3. Create Workload Identity Pool & GitHub OIDC Provider ==="
gcloud iam workload-identity-pools describe "${POOL_ID}" --location="global" >/dev/null 2>&1 || \
  gcloud iam workload-identity-pools create "${POOL_ID}" \
    --location="global" \
    --display-name="GitHub Actions Pool"

gcloud iam workload-identity-pools providers describe "${PROVIDER_ID}" \
  --location="global" --workload-identity-pool="${POOL_ID}" >/dev/null 2>&1 || \
  gcloud iam workload-identity-pools providers create-oidc "${PROVIDER_ID}" \
    --location="global" \
    --workload-identity-pool="${POOL_ID}" \
    --display-name="GitHub Actions OIDC" \
    --issuer-uri="https://token.actions.githubusercontent.com" \
    --attribute-mapping="google.subject=assertion.sub,attribute.repository_owner=assertion.repository_owner,attribute.repository=assertion.repository" \
    --attribute-condition="assertion.repository_owner == '${GH_OWNER}'"

gcloud iam service-accounts add-iam-policy-binding "${SA_EMAIL}" \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/attribute.repository_owner/${GH_OWNER}" >/dev/null

WIF_PROVIDER_FULL="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/providers/${PROVIDER_ID}"

echo ""
echo "=== Setup Complete ==="
echo "Set these GitHub Repository Variables (no static GCP key needed!):"
echo "  GCP_CLOUDBUILD_PROJECT=${PROJECT_ID}"
echo "  GCP_CLOUDBUILD_REGION=${REGION}"
echo "  GCP_WIF_PROVIDER=${WIF_PROVIDER_FULL}"
echo "  GCP_CLOUDBUILD_SA=${SA_EMAIL}"
echo ""
echo "Optional: store your GitHub PAT once in Secret Manager (${REGION} single-region):"
echo "  printf '%s' \"\$GH_PAT\" | gcloud secrets create github-pat --replication-policy=user-managed --locations=${REGION} --data-file=-"
