#!/usr/bin/env bash
set -euo pipefail

# Lets the cluster's pods sign in to Google without a stored key (Workload
# Identity Federation). Google checks a pod's token against the cluster's public
# signing keys and swaps it for a short-lived one of its own. For now only
# Wicek's broker may do that, to act as the service account that edits the
# budget sheet.
#
# Needs admin access to the cluster. Safe to run again. Do that after rotating
# the k3s service account signing key, because Google keeps its own copy of the
# public keys (see update-oidc-jwks.sh).
#
#   $ ./scripts/google-identity.sh <personal Google account>
#
# It uses that account without making it gcloud's active one. If kubectl points
# at another cluster, set KUBE_CONTEXT.

# Pools live in their own project, apart from the projects of the apps
IDENTITY_PROJECT="xxczaki-homelab"
POOL="homelab-k3s"
PROVIDER="homelab-k3s"

ISSUER="https://xxczaki.github.io/homelab"
NAMESPACE="wicek"
KUBERNETES_ACCOUNT="wicek-chart"
SUBJECT="system:serviceaccount:$NAMESPACE:$KUBERNETES_ACCOUNT"

GOOGLE_ACCOUNT="wicek-budget@wicek-511922.iam.gserviceaccount.com"
GOOGLE_ACCOUNT_PROJECT="wicek-511922"
OLD_KEY="op://4to3l755ao33le6mi4fm5prirq/a6q2ol755y3673mwvb4fndnwqi/credential"
BUDGET_SHEET="1YLMFgg_fBi-t_tg0g4fZW4AKvX8LB-yeCjA4O77W2k8"

TEST_ATTEMPTS=20
TEST_WAIT_SECONDS=15

umask 077
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

main() {
  [ $# -eq 1 ] || stop "Usage: $0 <personal Google account>"
  for tool in gcloud kubectl jq curl op; do
    command -v "$tool" >/dev/null || stop "$tool is not installed"
  done

  ACCOUNT="$1"
  # Beats the active account and project, for this script only
  export CLOUDSDK_CORE_ACCOUNT="$ACCOUNT"
  export CLOUDSDK_CORE_PROJECT="$GOOGLE_ACCOUNT_PROJECT"

  check_google_account
  check_cluster_keys
  confirm

  create_identity_project
  trust_cluster
  allow_wicek
  test_sign_in

  cat <<RESULT

Done. Nothing below is secret:

  Project number: $PROJECT_NUMBER
  Provider:       ${AUDIENCE#https:}
RESULT
}

stop() {
  echo "Stopped: $*" >&2
  exit 1
}

step() {
  echo "- $*"
}

k() {
  kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"
}

check_google_account() {
  grep -qixF "$ACCOUNT" <<<"$(gcloud auth list --format='value(account)' 2>/dev/null)" ||
    stop "gcloud isn't signed in as $ACCOUNT. Run: gcloud auth login $ACCOUNT --no-activate"

  local key_account
  key_account="$(op read "$OLD_KEY" | jq -r .client_email)" ||
    stop "couldn't read the google-budget item from 1Password"
  [ "$key_account" = "$GOOGLE_ACCOUNT" ] ||
    stop "the key in 1Password belongs to $key_account, not to $GOOGLE_ACCOUNT"

  check_personal_project "$GOOGLE_ACCOUNT_PROJECT" ||
    stop "$ACCOUNT can't see $GOOGLE_ACCOUNT_PROJECT, so it may belong to another account"
  gcloud iam service-accounts describe "$GOOGLE_ACCOUNT" \
    --project "$GOOGLE_ACCOUNT_PROJECT" --format=none ||
    stop "$GOOGLE_ACCOUNT doesn't exist"
  step "$ACCOUNT owns $GOOGLE_ACCOUNT_PROJECT, which belongs to no organization"
}

# Fails if the account can't see the project, and stops if it isn't a personal one
check_personal_project() {
  local project="$1" parent
  gcloud projects describe "$project" --format=json >"$WORK_DIR/project.json" 2>/dev/null ||
    return 1

  parent="$(jq -r '.parent // empty | "\(.type) \(.id)"' "$WORK_DIR/project.json")"
  [ -z "$parent" ] || stop "$project belongs to $parent, so it looks like a work project"
  [ "$(jq -r .lifecycleState "$WORK_DIR/project.json")" = ACTIVE ] ||
    stop "$project is being deleted"

  gcloud projects get-iam-policy "$project" --format=json |
    jq -e --arg member "user:$ACCOUNT" '
      any(.bindings[]; .role == "roles/owner"
        and any(.members[]; ascii_downcase == ($member | ascii_downcase)))
    ' >/dev/null || stop "$ACCOUNT isn't an owner of $project"
}

check_cluster_keys() {
  local issuer
  issuer="$(k get --raw /.well-known/openid-configuration | jq -r .issuer)" ||
    stop "couldn't reach the cluster with kubectl"
  [ "$issuer" = "$ISSUER" ] ||
    stop "kubectl points at a cluster with the issuer $issuer. Set KUBE_CONTEXT to the homelab's"

  local fields='[.keys[] | {kid, kty, alg, use, n, e}] | sort_by(.kid) | if . == [] then error("no keys") else . end'
  k get --raw /openid/v1/jwks >"$WORK_DIR/jwks.json"
  jq -S "$fields" "$WORK_DIR/jwks.json" >"$WORK_DIR/cluster-keys.json"
  curl -fsS "$ISSUER/openid/v1/jwks.json" | jq -S "$fields" >"$WORK_DIR/published-keys.json"
  cmp -s "$WORK_DIR/cluster-keys.json" "$WORK_DIR/published-keys.json" ||
    stop "the cluster's public keys differ from the ones at $ISSUER. If you just rotated them, run update-oidc-jwks.sh and merge the result first"
  step "The cluster's public keys match the published ones"
}

confirm() {
  cat <<PLAN

As $ACCOUNT, this will:
  1. Create the project $IDENTITY_PROJECT, if it doesn't exist
  2. Make it trust tokens from $ISSUER,
     but only for $SUBJECT
  3. Let that one act as $GOOGLE_ACCOUNT
  4. Test it by opening the budget sheet, without changing it

PLAN
  local answer
  read -r -p "Continue? [y/N] " answer
  [ "$answer" = y ] || [ "$answer" = Y ] || stop "nothing was changed"
}

create_identity_project() {
  if ! check_personal_project "$IDENTITY_PROJECT"; then
    step "Creating the project $IDENTITY_PROJECT"
    gcloud projects create "$IDENTITY_PROJECT" --name=Homelab --no-enable-cloud-apis --quiet
  fi
  PROJECT_NUMBER="$(gcloud projects describe "$IDENTITY_PROJECT" --format='value(projectNumber)')"
  [ -n "$PROJECT_NUMBER" ] || stop "couldn't read the project number of $IDENTITY_PROJECT"
  POOL_NAME="iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/$POOL"
  AUDIENCE="https://$POOL_NAME/providers/$PROVIDER"

  step "Turning on the APIs"
  gcloud services enable iam.googleapis.com cloudresourcemanager.googleapis.com \
    iamcredentials.googleapis.com sts.googleapis.com --project "$IDENTITY_PROJECT" --quiet
  gcloud services enable iam.googleapis.com iamcredentials.googleapis.com \
    --project "$GOOGLE_ACCOUNT_PROJECT" --quiet
}

trust_cluster() {
  local pools=(gcloud iam workload-identity-pools)
  local in_project=(--project "$IDENTITY_PROJECT" --location global --quiet)
  local in_pool=("${in_project[@]}" --workload-identity-pool "$POOL")
  local state

  # A new project can refuse calls for a moment after its APIs are turned on
  retry "${pools[@]}" list "${in_project[@]}" --format=none

  state="$("${pools[@]}" describe "$POOL" "${in_project[@]}" --format='value(state)' 2>/dev/null || true)"
  if [ "$state" = DELETED ]; then
    "${pools[@]}" undelete "$POOL" "${in_project[@]}"
  elif [ -z "$state" ]; then
    "${pools[@]}" create "$POOL" "${in_project[@]}" --display-name="Homelab K3s"
  fi

  local action=update-oidc
  state="$("${pools[@]}" providers describe "$PROVIDER" "${in_pool[@]}" --format='value(state)' 2>/dev/null || true)"
  if [ "$state" = DELETED ]; then
    "${pools[@]}" providers undelete "$PROVIDER" "${in_pool[@]}"
  elif [ -z "$state" ]; then
    action=create-oidc
  fi

  step "Uploading the cluster's public keys"
  "${pools[@]}" providers "$action" "$PROVIDER" "${in_pool[@]}" \
    --display-name="Homelab K3s" \
    --issuer-uri="$ISSUER" \
    --jwk-json-path="$WORK_DIR/jwks.json" \
    --allowed-audiences="$AUDIENCE" \
    --attribute-mapping="google.subject=assertion.sub" \
    --attribute-condition="assertion.sub == '$SUBJECT'"
}

allow_wicek() {
  step "Letting $SUBJECT act as $GOOGLE_ACCOUNT"
  retry gcloud iam service-accounts add-iam-policy-binding "$GOOGLE_ACCOUNT" \
    --project "$GOOGLE_ACCOUNT_PROJECT" \
    --role roles/iam.workloadIdentityUser \
    --member "principal://$POOL_NAME/subject/$SUBJECT" \
    --condition=None --format=none --quiet
}

retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    "$@" 2>"$WORK_DIR/error" && return
    sleep "$((attempt * 5))"
  done
  cat "$WORK_DIR/error" >&2
  return 1
}

# Does what the broker does, with the same kind of token
test_sign_in() {
  step "Testing the sign-in. New permissions can take a few minutes to work"
  local attempt
  for ((attempt = 1; ; attempt++)); do
    if swap_pod_token "$KUBERNETES_ACCOUNT" && open_budget_sheet; then
      break
    fi
    if [ "$attempt" -eq "$TEST_ATTEMPTS" ]; then
      jq -c '.error_description // .error.message // .error // "no reason given"' "$WORK_DIR/response.json" >&2 || true
      stop "Google still refuses. Everything is set up, so you can run this again later"
    fi
    sleep "$TEST_WAIT_SECONDS"
  done
  step "$SUBJECT can open the budget sheet"

  if swap_pod_token default; then
    stop "another service account in $NAMESPACE got in too. Don't use this until that is fixed"
  fi
  [ "$(jq -r '.error // empty' "$WORK_DIR/response.json")" != "" ] ||
    stop "couldn't test that other service accounts are refused. Run this again"
  step "Another service account in $NAMESPACE is refused: $(jq -r '.error_description // .error' "$WORK_DIR/response.json")"
}

# Tokens go through files that only this user can read, because arguments show up in `ps`
swap_pod_token() {
  k -n "$NAMESPACE" create token "$1" --audience "$AUDIENCE" --duration 10m >"$WORK_DIR/pod-token" ||
    stop "couldn't create a token for $NAMESPACE/$1"
  jq -n --rawfile token "$WORK_DIR/pod-token" --arg audience "${AUDIENCE#https:}" '{
    grantType: "urn:ietf:params:oauth:grant-type:token-exchange",
    audience: $audience,
    scope: "https://www.googleapis.com/auth/iam",
    requestedTokenType: "urn:ietf:params:oauth:token-type:access_token",
    subjectTokenType: "urn:ietf:params:oauth:token-type:jwt",
    subjectToken: ($token | rtrimstr("\n"))
  }' >"$WORK_DIR/request.json"
  request https://sts.googleapis.com/v1/token --data-binary "@$WORK_DIR/request.json" &&
    save_bearer .access_token
}

open_budget_sheet() {
  echo '{"scope": ["https://www.googleapis.com/auth/spreadsheets"], "lifetime": "600s"}' >"$WORK_DIR/request.json"
  request "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/$GOOGLE_ACCOUNT:generateAccessToken" \
    -H "@$WORK_DIR/bearer" --data-binary "@$WORK_DIR/request.json" &&
    save_bearer .accessToken &&
    request "https://sheets.googleapis.com/v4/spreadsheets/$BUDGET_SHEET?fields=spreadsheetId" -H "@$WORK_DIR/bearer"
}

request() {
  local status
  echo '{}' >"$WORK_DIR/response.json"
  status="$(curl -sS -m 30 -o "$WORK_DIR/response.json" -w '%{http_code}' -H 'content-type: application/json' "$@")" || return 1
  [ "$status" = 200 ]
}

save_bearer() {
  jq -er "\"authorization: Bearer \\($1 // error(\"no token\"))\"" "$WORK_DIR/response.json" >"$WORK_DIR/bearer"
}

main "$@"
