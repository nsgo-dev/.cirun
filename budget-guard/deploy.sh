#!/bin/bash
# Deploys budget-guard (see main.go) to Cloud Run in nsgo-ci-runners-hz and connects the two projects' "gross" budgets to it. Safe to run again: every step creates what is missing and updates what is there.
#
#   budget-guard/deploy.sh    # needs gcloud signed in as each project's owner, named below
#
# The GitHub token is a fine-grained token owned by nsgo-dev with Variables read and write on all repositories. It lives only in Secret Manager; add or rotate it with:
#
#   pbpaste | gcloud secrets versions add budget-guard-github-token --data-file=- --project=nsgo-ci-runners-hz --account=suzukaze.hazuki2020@gmail.com
set -euo pipefail

project=nsgo-ci-runners-hz
account=suzukaze.hazuki2020@gmail.com
region=us-central1
topic=budget-alerts
dir=$(cd "$(dirname "$0")" && pwd)
gc() { gcloud "$@" --project=$project --account=$account --quiet; }

# project:account:billing account:budget ID:labels of every runner .cirun.global.yml puts in the project, joined by +
# The amounts are set on the budgets themselves, about 100 US dollars a month each, in the billing account's currency: US dollars for qq, yen for hz. budget-guard compares each budget with its spend in that same currency.
budgets=(
  "nsgo-ci-runners-qq:qq1217950746@gmail.com:01AAFB-90BCA6-847C94:28c41999-1b01-417c-97f2-4683f98ccc51:cirun-windows+cirun-linux-qq"
  "nsgo-ci-runners-hz:suzukaze.hazuki2020@gmail.com:01621C-8AB012-23F979:68857104-0a25-404d-953c-ceee9704143d:cirun-android+cirun-linux-hz"
)

gc services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com pubsub.googleapis.com secretmanager.googleapis.com

sa() { gc iam service-accounts describe "$1@$project.iam.gserviceaccount.com" >/dev/null 2>&1 || gc iam service-accounts create "$1" --display-name="$2"; }
sa budget-guard "budget-guard runtime"
sa budget-guard-push "Pub/Sub push to budget-guard"
sa budget-guard-build "Cloud Build for budget-guard"
runtime=budget-guard@$project.iam.gserviceaccount.com
pusher=budget-guard-push@$project.iam.gserviceaccount.com
builder=budget-guard-build@$project.iam.gserviceaccount.com
# The project's default compute service account has no roles, so the source build runs as its own account with just what a build needs: read the uploaded source, push the image, write its log.
for role in roles/storage.objectViewer roles/artifactregistry.writer roles/logging.logWriter; do
  gc projects add-iam-policy-binding $project --member="serviceAccount:$builder" --role=$role --condition=None >/dev/null
done

gc secrets describe budget-guard-github-token >/dev/null 2>&1 || gc secrets create budget-guard-github-token --replication-policy=automatic
gc secrets add-iam-policy-binding budget-guard-github-token --member="serviceAccount:$runtime" --role=roles/secretmanager.secretAccessor >/dev/null

# BUDGET_RUNNERS holds commas, gcloud's default separator between variables, so the list is given with ^;^ as the separator instead.
runners=$(for b in "${budgets[@]}"; do IFS=: read -r _ _ _ id labels <<<"$b"; printf '%s=%s,' "$id" "$labels"; done)
# One instance handling one message at a time keeps two budgets' notifications from renaming the same variables at once; Pub/Sub redelivers whatever gets turned away.
gc run deploy budget-guard --source="$dir" --region=$region --service-account="$runtime" --build-service-account="projects/$project/serviceAccounts/$builder" \
  --no-allow-unauthenticated --max-instances=1 --concurrency=1 --cpu=1 --memory=256Mi --timeout=300 \
  --set-env-vars="^;^GITHUB_ORG=nsgo-dev;BUDGET_RUNNERS=${runners%,}" \
  --set-secrets=GITHUB_TOKEN=budget-guard-github-token:latest
gc run services add-iam-policy-binding budget-guard --region=$region --member="serviceAccount:$pusher" --role=roles/run.invoker >/dev/null
url=$(gc run services describe budget-guard --region=$region --format='value(status.url)')

gc pubsub topics describe $topic >/dev/null 2>&1 || gc pubsub topics create $topic
if gc pubsub subscriptions describe budget-guard >/dev/null 2>&1; then
  gc pubsub subscriptions update budget-guard --push-endpoint="$url" --push-auth-service-account="$pusher"
else
  gc pubsub subscriptions create budget-guard --topic=$topic --push-endpoint="$url" --push-auth-service-account="$pusher" \
    --ack-deadline=300 --min-retry-delay=60s --max-retry-delay=600s --message-retention-duration=1d
fi

for b in "${budgets[@]}"; do
  IFS=: read -r p a billing id _ <<<"$b"
  # Linking a budget to a topic needs permission to set the topic's IAM policy, which the other project's owner gets on this one topic only.
  [ "$a" = "$account" ] || gc pubsub topics add-iam-policy-binding $topic --member="user:$a" --role=roles/pubsub.admin >/dev/null
  gcloud billing budgets update "$id" --billing-account="$billing" --notifications-rule-pubsub-topic="projects/$project/topics/$topic" \
    --account="$a" --billing-project="$p" --quiet >/dev/null
done
echo "budget-guard: $url"
