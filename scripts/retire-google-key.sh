#!/usr/bin/env bash
set -euo pipefail

# One-time cleanup: deletes the budget service account's key in Google and in
# 1Password. Refuses until Wicek's current pod has read and edited the budget
# sheet without it. There is no way back afterwards, short of a new key.
#
#   $ ./scripts/retire-google-key.sh <personal Google account>

GOOGLE_ACCOUNT="wicek-budget@wicek-511922.iam.gserviceaccount.com"
GOOGLE_ACCOUNT_PROJECT="wicek-511922"
VAULT="4to3l755ao33le6mi4fm5prirq"
ITEM="a6q2ol755y3673mwvb4fndnwqi"

stop() {
  echo "Stopped: $*" >&2
  exit 1
}

k() {
  kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} -n wicek "$@"
}

list_keys() {
  gcloud iam service-accounts keys list --iam-account "$GOOGLE_ACCOUNT" \
    --managed-by user --format 'value(name.basename())'
}

[ $# -eq 1 ] || stop "Usage: $0 <personal Google account>"
export CLOUDSDK_CORE_ACCOUNT="$1"
export CLOUDSDK_CORE_PROJECT="$GOOGLE_ACCOUNT_PROJECT"

auth_type="$(k get configmap wicek-chart-broker -o jsonpath='{.data.config\.json}' |
  jq -r '.hosts[] | select(.host == "sheets.googleapis.com") | .auth.type')"
[ "$auth_type" = google-workload-identity ] ||
  stop "Wicek still signs in to Google with $auth_type"

log="$(k logs deployment/wicek-chart -c broker --tail=-1)"
grep -qE 'broker sheets\.googleapis\.com GET .* 200' <<<"$log" ||
  stop "Wicek hasn't read the budget since its last restart. Ask it about the budget first"
grep -qE 'broker sheets\.googleapis\.com (POST|PUT) .* 200' <<<"$log" ||
  stop "Wicek hasn't edited the budget since its last restart. Ask it for a small edit first"
echo "- Wicek reads and edits the budget without the key"

keys="$(list_keys)" || stop "$1 can't list the keys of $GOOGLE_ACCOUNT"
key_id="$(op read "op://$VAULT/$ITEM/credential" |
  jq -r --arg account "$GOOGLE_ACCOUNT" 'select(.client_email == $account) | .private_key_id')" ||
  stop "couldn't read the google-budget item from 1Password. Keys left in Google: ${keys:-none}"
[ -n "$key_id" ] || stop "the google-budget item doesn't hold a key of $GOOGLE_ACCOUNT"

echo
echo "This deletes the key $key_id in Google, then the google-budget item in 1Password."
read -r -p "Type delete to continue: " answer
[ "$answer" = delete ] || stop "nothing was changed"

if grep -qxF "$key_id" <<<"$keys"; then
  gcloud iam service-accounts keys delete "$key_id" --iam-account "$GOOGLE_ACCOUNT" --quiet
else
  echo "- The key is already gone in Google"
fi
op item delete "$ITEM" --vault "$VAULT"
echo "- Deleted the google-budget item in 1Password"

keys="$(list_keys)"
[ -z "$keys" ] || stop "$GOOGLE_ACCOUNT still has other keys. Check whether anything uses them: $keys"
echo "- No keys are left for $GOOGLE_ACCOUNT"
