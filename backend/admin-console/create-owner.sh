#!/usr/bin/env bash
# Creates an email + password OWNER login for the admin console.
#
#   bash create-owner.sh staging    admin@example.com
#   bash create-owner.sh production admin@example.com
#
# Cognito emails a temporary password to that address; on first sign-in at
# admin(-staging).meksova.com the page asks for a new password. Nobody else
# sees either password. Safe to re-run.
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1
ENV_NAME="${1:-}"; EMAIL="$(echo "${2:-}" | tr '[:upper:]' '[:lower:]')"
case "$ENV_NAME" in
  staging)    POOL="us-east-1_LLKrPQAEc"; SITE="https://admin-staging.meksova.com" ;;
  production) POOL="us-east-1_avAIOjCOE"; SITE="https://admin.meksova.com" ;;
  *) echo "Usage: bash $0 staging|production email@example.com"; exit 1 ;;
esac
[[ "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { echo "Give a valid email address."; exit 1; }

# The console backend knows the Users table for this environment.
ENVJSON=$(aws lambda get-function-configuration --function-name "mesob-admin-${ENV_NAME}" --query Environment.Variables --output json 2>/dev/null) \
  || { echo "mesob-admin-${ENV_NAME} doesn't exist yet. Run: bash setup.sh ${ENV_NAME} your@email"; exit 1; }
USERS_TABLE=$(echo "$ENVJSON" | python3 -c "import json,sys;print(json.load(sys.stdin)['USERS_TABLE'])")
USERS_KEY=$(echo "$ENVJSON" | python3 -c "import json,sys;print(json.load(sys.stdin).get('USERS_KEY') or 'id')")
echo "Environment: $ENV_NAME   pool: $POOL   users table: $USERS_TABLE"

if [ "$ENV_NAME" = "production" ]; then
  read -r -p "This creates an OWNER login on the live app for ${EMAIL}. Type production to continue: " OK
  [ "$OK" = "production" ] || { echo "Stopped. Nothing was changed."; exit 1; }
fi

# 1. Cognito login (an email/password one, not a Google one)
EXISTING=$(aws cognito-idp list-users --user-pool-id "$POOL" --filter "email = \"${EMAIL}\"" --output json | python3 -c "
import json,sys
for u in json.load(sys.stdin)['Users']:
    if u['UserStatus'] != 'EXTERNAL_PROVIDER':
        print(u['Username'], u['UserStatus'], next(a['Value'] for a in u['Attributes'] if a['Name']=='sub')); break")
if [ -n "$EXISTING" ]; then
  read -r USERNAME STATUS SUB <<<"$EXISTING"
  echo "Login already exists ($STATUS)."
  if [ "$STATUS" = "FORCE_CHANGE_PASSWORD" ]; then
    aws cognito-idp admin-create-user --user-pool-id "$POOL" --username "$USERNAME" --message-action RESEND --desired-delivery-mediums EMAIL >/dev/null
    echo "Re-sent the temporary-password email."
  fi
else
  SUB=$(aws cognito-idp admin-create-user --user-pool-id "$POOL" --username "$EMAIL" \
    --user-attributes Name=email,Value="$EMAIL" Name=email_verified,Value=true \
    --desired-delivery-mediums EMAIL \
    --query "User.Attributes[?Name=='sub'].Value | [0]" --output text)
  echo "Created the login. Cognito emailed a temporary password to ${EMAIL}."
fi

# 2. Owner record (role 0) in the Users table
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
if [ "$(aws dynamodb get-item --table-name "$USERS_TABLE" --key "{\"${USERS_KEY}\":{\"S\":\"${SUB}\"}}" --query Item --output json)" != "null" ]; then
  aws dynamodb update-item --table-name "$USERS_TABLE" --key "{\"${USERS_KEY}\":{\"S\":\"${SUB}\"}}" \
    --update-expression "SET #r = :zero, email = if_not_exists(email, :e)" --expression-attribute-names '{"#r":"role"}' \
    --expression-attribute-values "{\":zero\":{\"N\":\"0\"},\":e\":{\"S\":\"${EMAIL}\"}}" >/dev/null
  echo "Existing account record set to owner (role 0)."
else
  aws dynamodb put-item --table-name "$USERS_TABLE" --condition-expression "attribute_not_exists(#k)" \
    --expression-attribute-names "{\"#k\":\"${USERS_KEY}\"}" \
    --item "{\"${USERS_KEY}\":{\"S\":\"${SUB}\"},\"email\":{\"S\":\"${EMAIL}\"},\"name\":{\"S\":\"Owner\"},\"role\":{\"N\":\"0\"},\"provider\":{\"S\":\"Email\"},\"createdAt\":{\"S\":\"${NOW}\"},\"adminLogin\":{\"BOOL\":true}}" >/dev/null
  echo "Owner record created (role 0)."
fi

echo
echo "Next: open ${SITE}, sign in with ${EMAIL} and the temporary password from the email,"
echo "then choose your own password."
