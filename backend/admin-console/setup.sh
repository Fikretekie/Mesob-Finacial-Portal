#!/usr/bin/env bash
# Meksova owner console backend — one-shot setup for AWS CloudShell.
#
#   Upload this file in CloudShell (Actions → Upload file), then:
#     bash setup.sh staging    you@your-login-email.com
#     bash setup.sh production you@your-login-email.com   (after staging checks out)
#
# Safe to run more than once: it creates what's missing and updates the rest.
# Touches only the environment you name. Does not modify the MesobFinance Lambda.
set -euo pipefail

ENV_NAME="${1:-}"
OWNER_EMAIL="${2:-}"
case "$ENV_NAME" in
  staging)    POOL_ID="us-east-1_LLKrPQAEc" ;;
  production) POOL_ID="us-east-1_avAIOjCOE" ;;
  *) echo "Usage: bash $0 staging|production your-login@email.com"; exit 1 ;;
esac
REGION="us-east-1"
API_ID="iaqwrjhk4f"
AUTHORIZER_ID="apjxbd"
MONOLITH="MesobFinance:${ENV_NAME}"
FN="mesob-admin-${ENV_NAME}"
ROLE="mesob-admin-lambda-role"
ADMIN_TABLE="MesobAdminData_${ENV_NAME}"
SES_FROM="${SES_FROM:-Meksova Support <support@meksova.com>}"
MAIL_DOMAIN="meksova.com"
ZONE_ID="Z2FDTNDATAQYW2"

export AWS_DEFAULT_REGION="$REGION"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
say() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }

if [ "$ENV_NAME" = "production" ]; then
  # Production only after the same code is running on staging.
  if ! aws lambda get-function --function-name mesob-admin-staging >/dev/null 2>&1; then
    echo "Set up staging first:  bash $0 staging your-login@email.com"; exit 1
  fi
fi

# ---------------------------------------------------------------------------
say "1/10 Finding the app's tables and payment keys from ${MONOLITH}"
ENVJSON=$(aws lambda get-function-configuration --function-name "$MONOLITH" --query 'Environment.Variables' --output json)
# Staging tables carry "stag" in the setting name or table name; production ones don't.
pick() { echo "$ENVJSON" | python3 -c "
import json,sys,re
d=json.load(sys.stdin); want_stag=sys.argv[2]=='staging'
m=[v for k,v in d.items() if re.search(sys.argv[1],k,re.I) and re.search('table',k,re.I) and bool(re.search('stag',k+v,re.I))==want_stag]
print(m[0] if m else '')" "$1" "$ENV_NAME"; }
USERS_TABLE="${USERS_TABLE:-$(pick 'user')}"
TX_TABLE="${TX_TABLE:-$(pick 'transaction')}"
SUBS_TABLE="${SUBS_TABLE:-$(pick 'subscri')}"
echo "Users table:        ${USERS_TABLE:-NOT FOUND}"
echo "Transactions table: ${TX_TABLE:-NOT FOUND}"
echo "Subscriptions table:${SUBS_TABLE:- (none — subscription list will be empty)}"
if [ -z "$USERS_TABLE" ] || [ -z "$TX_TABLE" ]; then
  echo "Couldn't find the tables automatically. Re-run with USERS_TABLE=... TX_TABLE=... bash $0"
  echo "$ENVJSON"
  exit 1
fi
USERS_KEY=$(aws dynamodb describe-table --table-name "$USERS_TABLE" --query 'Table.KeySchema[?KeyType==`HASH`].AttributeName' --output text)
TX_USER_INDEX=$(aws dynamodb describe-table --table-name "$TX_TABLE" --query 'Table.GlobalSecondaryIndexes[?KeySchema[?AttributeName==`userId` && KeyType==`HASH`]].IndexName | [0]' --output text 2>/dev/null || true)
[ "$TX_USER_INDEX" = "None" ] && TX_USER_INDEX=""
echo "Users key: $USERS_KEY   Transactions userId index: ${TX_USER_INDEX:-none (will scan)}"

# Every app table for this environment: purged of a deleted customer's rows (userId) after the 30-day hold.
ALL_TABLES=$(echo "$ENVJSON" | python3 -c "
import json,sys,re
d=json.load(sys.stdin); want_stag=sys.argv[1]=='staging'
seen=[]
for k,v in d.items():
    if re.search('table',k,re.I) and isinstance(v,str) and re.fullmatch(r'[A-Za-z0-9_.-]{3,255}',v) and bool(re.search('stag',k+v,re.I))==want_stag and v not in seen: seen.append(v)
print(' '.join(seen))" "$ENV_NAME")
PURGE_TABLES=""
for T_NAME in $ALL_TABLES; do
  KEYS=$(aws dynamodb describe-table --table-name "$T_NAME" --query 'Table.KeySchema[].AttributeName' --output text 2>/dev/null | tr '\t' ':') || continue
  [ -n "$KEYS" ] && PURGE_TABLES="${PURGE_TABLES:+$PURGE_TABLES,}${T_NAME}:${KEYS}"
done
echo "App tables (deleted accounts are purged from these): ${PURGE_TABLES//,/ }"

# Stripe / PayPal keys the app already uses, so refunds, cancels and revenue work from the console.
secret() { echo "$ENVJSON" | python3 -c "
import json,sys,re
d=json.load(sys.stdin); kind=sys.argv[1]; prod=sys.argv[2]=='production'
vals=[(k,v) for k,v in d.items() if isinstance(v,str)]
if kind=='stripe':
    m=[v for k,v in vals if re.match(r'(sk|rk)_(live|test)_',v)]
    m.sort(key=lambda v: ('_live_' in v)!=prod)
    print(m[0] if m else '')
elif kind=='ppid':
    m=[v for k,v in vals if re.search('paypal',k,re.I) and re.search('client.?id',k,re.I)]
    print(m[0] if m else '')
elif kind=='ppsecret':
    m=[v for k,v in vals if re.search('paypal',k,re.I) and re.search('secret',k,re.I)]
    print(m[0] if m else '')
elif kind=='ppmode':
    m=[v for k,v in vals if re.search('paypal',k,re.I) and (re.search('mode|env|base|url',k,re.I))]
    v=(m[0] if m else '').lower()
    print('sandbox' if 'sandbox' in v else 'live' if ('live' in v or 'api-m.paypal' in v or 'api.paypal' in v) else '')
" "$1" "$ENV_NAME"; }
STRIPE_KEY="${STRIPE_KEY:-$(secret stripe)}"
PAYPAL_CLIENT_ID="${PAYPAL_CLIENT_ID:-$(secret ppid)}"
PAYPAL_SECRET="${PAYPAL_SECRET:-$(secret ppsecret)}"
PAYPAL_MODE="${PAYPAL_MODE:-$(secret ppmode)}"
[ -z "$PAYPAL_MODE" ] && { [ "$ENV_NAME" = "production" ] && PAYPAL_MODE=live || PAYPAL_MODE=sandbox; }
mask() { [ -n "$1" ] && echo "${1:0:8}…${1: -4}" || echo "not found"; }
echo "Stripe key:  $(mask "$STRIPE_KEY")"
echo "PayPal keys: $(mask "$PAYPAL_CLIENT_ID") (${PAYPAL_MODE})"
API_NAME=$(aws apigateway get-rest-api --rest-api-id "$API_ID" --query name --output text)

if [ "$ENV_NAME" = "production" ]; then
  echo
  echo "You're about to add the owner console to the LIVE app (app.meksova.com)."
  echo "Check the three table names above are the production ones."
  read -r -p "Type production to continue: " CONFIRM
  [ "$CONFIRM" = "production" ] || { echo "Stopped. Nothing was changed."; exit 1; }
fi

# ---------------------------------------------------------------------------
say "2/10 Admin data table ${ADMIN_TABLE}"
if ! aws dynamodb describe-table --table-name "$ADMIN_TABLE" >/dev/null 2>&1; then
  aws dynamodb create-table --table-name "$ADMIN_TABLE" \
    --attribute-definitions AttributeName=collection,AttributeType=S AttributeName=id,AttributeType=S \
    --key-schema AttributeName=collection,KeyType=HASH AttributeName=id,KeyType=RANGE \
    --billing-mode PAY_PER_REQUEST >/dev/null
  aws dynamodb wait table-exists --table-name "$ADMIN_TABLE"
  aws dynamodb update-continuous-backups --table-name "$ADMIN_TABLE" --point-in-time-recovery-specification PointInTimeRecoveryEnabled=true >/dev/null
  echo "created (with point-in-time recovery)"
else
  echo "already exists"
fi

# ---------------------------------------------------------------------------
say "3/10 IAM role ${ROLE}"
if ! aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$ROLE" --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  aws iam attach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
  echo "created — waiting for IAM to propagate"
  sleep 12
fi
T="arn:aws:dynamodb:${REGION}:${ACCOUNT}:table"
SUBS_ARN=""
[ -n "$SUBS_TABLE" ] && SUBS_ARN=",\"${T}/${SUBS_TABLE}\""
PURGE_ARNS=$(python3 -c "import sys,json; print(json.dumps(['$T/'+x.split(':')[0] for x in sys.argv[1].split(',') if x] or ['$T/${ADMIN_TABLE}']))" "$PURGE_TABLES")
cat > /tmp/admin-policy.json <<POLICY
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow",
      "Action": ["dynamodb:GetItem","dynamodb:PutItem","dynamodb:UpdateItem","dynamodb:DeleteItem","dynamodb:Query","dynamodb:Scan"],
      "Resource": ["${T}/${ADMIN_TABLE}","${T}/${USERS_TABLE}","${T}/${TX_TABLE}","${T}/${TX_TABLE}/index/*"${SUBS_ARN}] },
    { "Effect": "Allow",
      "Action": ["cognito-idp:AdminCreateUser","cognito-idp:AdminDisableUser","cognito-idp:AdminEnableUser","cognito-idp:AdminDeleteUser","cognito-idp:ListUsers"],
      "Resource": "arn:aws:cognito-idp:${REGION}:${ACCOUNT}:userpool/${POOL_ID}" },
    { "Effect": "Allow",
      "Action": ["dynamodb:Scan","dynamodb:DeleteItem"],
      "Resource": ${PURGE_ARNS} },
    { "Effect": "Allow", "Action": ["ses:SendEmail","ses:GetSendStatistics"], "Resource": "*" },
    { "Effect": "Allow", "Action": ["cloudwatch:GetMetricData"], "Resource": "*" }
  ]
}
POLICY
aws iam put-role-policy --role-name "$ROLE" --policy-name "mesob-admin-${ENV_NAME}" --policy-document file:///tmp/admin-policy.json
echo "permissions set"

# ---------------------------------------------------------------------------
say "4/10 Lambda ${FN}"
mkdir -p /tmp/mesob-admin && cd /tmp/mesob-admin
cat > index.mjs <<'LAMBDA_EOF'
// Meksova owner console backend — Lambda `mesob-admin-<env>` (Node.js 20).
//
// One function behind these API Gateway routes (Cognito authorizer on all
// except GET /SiteConfig and OPTIONS):
//   GET  /SiteConfig                 public: banner, maintenance, features, policies
//   PUT  /SiteConfig                 owner / staff with site.manage or policies.publish
//   ANY  /AdminData/{proxy+}         console collections, plus:
//          subscriptions · invoices · billing   live from Stripe + PayPal
//          revenue · usage · health             computed (Stripe, activity, CloudWatch)
//          me/ticket · me/tickets · me/delete · me/seen   for any signed-in customer
//   ANY  /AdminStaff[/{id}]          owner only: staff logins (Cognito) + permissions
//   GET|POST /AdminMessages          broadcasts, emailed via SES
//   GET|POST /AdminAudit             activity log
// And every 15 minutes (EventBridge, {"job":"tick"}): scheduled messages,
// automations, time-based rules, alerts, daily summary, and purging accounts
// whose 30-day deletion hold is over.
//
// Who may do what is decided HERE from the caller's Users record (role 0 =
// owner, role 3 = staff with staffPermissions) — the console's own hiding of
// buttons is only a convenience.
//
// Env: ADMIN_TABLE, USERS_TABLE, USERS_KEY (default "id"), TX_TABLE,
//      TX_USER_INDEX (optional), SUBS_TABLE (optional), POOL_ID, SES_FROM,
//      ENV_NAME, API_NAME (CloudWatch), PURGE_TABLES ("Table:key[:range],..."),
//      STRIPE_KEY, PAYPAL_CLIENT_ID, PAYPAL_SECRET, PAYPAL_MODE (live|sandbox).

import { DynamoDBClient } from "@aws-sdk/client-dynamodb";
import { DynamoDBDocumentClient, GetCommand, PutCommand, DeleteCommand, QueryCommand, ScanCommand, UpdateCommand } from "@aws-sdk/lib-dynamodb";
import {
  CognitoIdentityProviderClient,
  AdminCreateUserCommand,
  AdminDisableUserCommand,
  AdminEnableUserCommand,
  AdminDeleteUserCommand,
  ListUsersCommand,
} from "@aws-sdk/client-cognito-identity-provider";
import { SESClient, SendEmailCommand, GetSendStatisticsCommand } from "@aws-sdk/client-ses";
import { CloudWatchClient, GetMetricDataCommand } from "@aws-sdk/client-cloudwatch";

const ddb = DynamoDBDocumentClient.from(new DynamoDBClient({}), { marshallOptions: { removeUndefinedValues: true } });
const cognito = new CognitoIdentityProviderClient({});
const ses = new SESClient({});
const cw = new CloudWatchClient({});

const E = process.env;
const ADMIN = E.ADMIN_TABLE;
const USERS = E.USERS_TABLE;
const USERS_KEY = E.USERS_KEY || "id";
const DAY = 86400000;
const IS_PROD = E.ENV_NAME === "production";
const APP_URL = IS_PROD ? "https://app.meksova.com" : "https://staging.meksova.com";
const ADMIN_URL = IS_PROD ? "https://admin.meksova.com" : "https://admin-staging.meksova.com";

/* ------------------------------------------------------------ helpers -- */

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "Content-Type,Authorization",
  "Access-Control-Allow-Methods": "GET,POST,PUT,DELETE,OPTIONS",
};
const reply = (status, body) => ({ statusCode: status, headers: { ...CORS, "Content-Type": "application/json" }, body: body === undefined ? "" : JSON.stringify(body) });
class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}
const deny = (msg = "You don't have permission to do that") => {
  throw new HttpError(403, msg);
};

async function scanAll(params) {
  const out = [];
  let ExclusiveStartKey;
  do {
    const r = await ddb.send(new ScanCommand({ ...params, ExclusiveStartKey }));
    out.push(...(r.Items || []));
    ExclusiveStartKey = r.LastEvaluatedKey;
  } while (ExclusiveStartKey);
  return out;
}

// Admin data lives in ADMIN_TABLE as { collection, id, doc }.
const getDoc = async (collection, id) => (await ddb.send(new GetCommand({ TableName: ADMIN, Key: { collection, id } }))).Item?.doc;
const putDoc = (collection, id, doc) => ddb.send(new PutCommand({ TableName: ADMIN, Item: { collection, id, doc, updatedAt: new Date().toISOString() } }));
const delDoc = (collection, id) => ddb.send(new DeleteCommand({ TableName: ADMIN, Key: { collection, id } }));
async function listDocs(collection, { newestFirst = false, limit } = {}) {
  const out = [];
  let ExclusiveStartKey;
  do {
    const r = await ddb.send(new QueryCommand({ TableName: ADMIN, KeyConditionExpression: "#c = :c", ExpressionAttributeNames: { "#c": "collection" }, ExpressionAttributeValues: { ":c": collection }, ScanIndexForward: !newestFirst, ExclusiveStartKey, Limit: limit }));
    out.push(...(r.Items || []).map((i) => i.doc));
    ExclusiveStartKey = limit && out.length >= limit ? undefined : r.LastEvaluatedKey;
  } while (ExclusiveStartKey);
  return out;
}

const getUser = async (id) => (await ddb.send(new GetCommand({ TableName: USERS, Key: { [USERS_KEY]: id } }))).Item;

/* --------------------------------------------------------- the caller -- */

async function caller(event) {
  const claims = event.requestContext?.authorizer?.claims;
  if (!claims?.sub) throw new HttpError(401, "Sign in first");
  const me = await getUser(claims.sub);
  const role = Number(me?.role);
  const perms = new Set(Array.isArray(me?.staffPermissions) ? me.staffPermissions : []);
  return {
    sub: claims.sub,
    email: claims.email || me?.email || claims.sub,
    role,
    isOwner: role === 0,
    isStaff: role === 3 && !me?.disabled,
    can: (...keys) => role === 0 || (role === 3 && !me?.disabled && keys.some((k) => perms.has(k))),
  };
}
const requireConsole = (c) => {
  if (!c.isOwner && !c.isStaff) deny("Console access is for the owner and staff");
};

async function audit(c, action, target, detail = "") {
  const at = new Date().toISOString();
  await putDoc("audit", `${at}#${Math.random().toString(36).slice(2, 8)}`, { id: at, at, by: c.email, action, target, detail });
}

// Staff edits that the owner said need approval are refused server-side too.
async function staffMayPublish(c, kind) {
  if (c.isOwner) return true;
  const policy = await getDoc("approvalPolicy", "_doc");
  return policy?.required?.[kind] === false;
}

/* ------------------------------------------------- collection access -- */

// collection -> [read perms, write perms]. null write = owner only.
const COLLECTIONS = {
  tickets: [["support.reply"], ["support.reply"]],
  requests: [["requests.handle"], ["requests.handle"]],
  recycle: [["data.restore"], ["data.restore"]],
  automations: [["automations.manage", "rules.manage"], ["automations.manage"]],
  promos: [["promos.manage"], ["promos.manage"]],
  referral: [["promos.manage"], ["promos.manage"]],
  changelog: [["changelog.publish"], ["changelog.publish"]],
  articles: [["articles.manage", "support.reply"], ["articles.manage"]],
  rules: [["rules.manage"], ["rules.manage"]],
  issues: [["issues.manage"], ["issues.manage"]],
  siteContent: [["content.edit"], ["content.edit"]],
  slaPolicy: [["support.reply"], null],
  approvalPolicy: [["*"], null],
  alertSettings: [[], null],
  approvals: [["*"], ["*"]],
  notifications: [["*"], ["*"]],
};
const OBJECT_DOCS = new Set(["referral", "siteContent", "slaPolicy", "approvalPolicy", "alertSettings"]);
const canAny = (c, perms) => c.isOwner || (perms && (perms.includes("*") ? c.isStaff : c.can(...perms)));

/* ------------------------------------------------- users & directory -- */

const USER_FIELDS_EDIT = ["trialEndDate", "adminNote"];
const USER_FIELDS_ACCESS = ["compedAccess", "subscription", "disabled", "disabledAt"];

async function listUsers() {
  const items = await scanAll({ TableName: USERS });
  // Never send secrets or bulky blobs to the console.
  return items.map(({ password, receipts, ...u }) => ({ ...u, id: u[USERS_KEY] ?? u.id }));
}

async function updateUser(c, id, patch) {
  const keys = Object.keys(patch);
  if (!keys.length) throw new HttpError(400, "Nothing to change");
  for (const k of keys) {
    if (k === "role" || k === "staffPermissions") {
      if (!c.isOwner) deny("Only the owner can change roles");
    } else if (USER_FIELDS_EDIT.includes(k)) {
      if (!c.can("users.edit")) deny();
    } else if (USER_FIELDS_ACCESS.includes(k)) {
      if (!c.can("users.access")) deny();
      if (k === "disabled" && patch.disabled && !(await staffMayPublish(c, "user.suspend"))) deny("Suspending needs the owner's approval");
    } else {
      throw new HttpError(400, `Field ${k} can't be changed from the console`);
    }
  }
  const names = { "#k": USERS_KEY };
  const values = {};
  const sets = keys.map((k, i) => {
    names[`#f${i}`] = k;
    values[`:v${i}`] = patch[k];
    return `#f${i} = :v${i}`;
  });
  try {
    await ddb.send(new UpdateCommand({ TableName: USERS, Key: { [USERS_KEY]: id }, UpdateExpression: `SET ${sets.join(", ")}`, ConditionExpression: "attribute_exists(#k)", ExpressionAttributeNames: names, ExpressionAttributeValues: values }));
  } catch (e) {
    if (e.name === "ConditionalCheckFailedException") throw new HttpError(404, "No such customer");
    throw e;
  }
  // Suspending really blocks sign-in.
  if ("disabled" in patch && E.POOL_ID) {
    const u = await getUser(id);
    const username = await cognitoUsername(u?.email || id);
    if (username) await cognito.send(new (patch.disabled ? AdminDisableUserCommand : AdminEnableUserCommand)({ UserPoolId: E.POOL_ID, Username: username }));
  }
}
async function cognitoUsername(emailOrSub) {
  const filter = emailOrSub.includes("@") ? `email = "${emailOrSub}"` : `sub = "${emailOrSub}"`;
  const r = await cognito.send(new ListUsersCommand({ UserPoolId: E.POOL_ID, Filter: filter, Limit: 1 }));
  return r.Users?.[0]?.Username || null;
}

async function transactionsFor(userId) {
  if (!E.TX_TABLE) throw new HttpError(501, "TX_TABLE isn't configured");
  if (E.TX_USER_INDEX) {
    const out = [];
    let ExclusiveStartKey;
    do {
      const r = await ddb.send(new QueryCommand({ TableName: E.TX_TABLE, IndexName: E.TX_USER_INDEX, KeyConditionExpression: "userId = :u", ExpressionAttributeValues: { ":u": userId }, ExclusiveStartKey }));
      out.push(...(r.Items || []));
      ExclusiveStartKey = r.LastEvaluatedKey;
    } while (ExclusiveStartKey);
    return out;
  }
  return scanAll({ TableName: E.TX_TABLE, FilterExpression: "userId = :u", ExpressionAttributeValues: { ":u": userId } });
}

/* ------------------------------------------------------------- staff -- */

async function inviteStaff(c, b) {
  if (!E.POOL_ID) throw new HttpError(501, "POOL_ID isn't configured");
  const email = String(b.email || "").trim().toLowerCase();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) throw new HttpError(400, "A valid email is needed");
  if (await cognitoUsername(email)) throw new HttpError(409, "That email already has a Meksova login");
  // Cognito emails a temporary password; they set their own on first sign-in.
  const r = await cognito.send(new AdminCreateUserCommand({ UserPoolId: E.POOL_ID, Username: email, DesiredDeliveryMediums: ["EMAIL"], UserAttributes: [{ Name: "email", Value: email }, { Name: "email_verified", Value: "true" }, ...(b.name ? [{ Name: "name", Value: b.name }] : [])] }));
  const sub = r.User.Attributes.find((a) => a.Name === "sub").Value;
  const now = new Date().toISOString();
  await ddb.send(new PutCommand({ TableName: USERS, Item: { [USERS_KEY]: sub, email, name: b.name || "", role: 3, staffPermissions: b.perms || [], requireMfa: b.requireMfa !== false, staffStatus: "invited", createdAt: now, invitedBy: c.email }, ConditionExpression: `attribute_not_exists(#k)`, ExpressionAttributeNames: { "#k": USERS_KEY } }));
  await audit(c, "staff.invite", email, `${(b.perms || []).length} permissions`);
  return { id: sub, email, name: b.name || "", perms: b.perms || [], requireMfa: b.requireMfa !== false, status: "invited", invitedAt: now };
}

async function listStaffMembers() {
  const items = await scanAll({ TableName: USERS, FilterExpression: "#r = :r", ExpressionAttributeNames: { "#r": "role" }, ExpressionAttributeValues: { ":r": 3 } });
  return items.map((u) => ({ id: u[USERS_KEY], email: u.email, name: u.name || "", perms: u.staffPermissions || [], requireMfa: u.requireMfa !== false, status: u.disabled ? "disabled" : u.staffStatus || "active", invitedAt: u.createdAt, lastActiveAt: u.lastActiveAt || null }));
}

const isCustomer = (u) => (Number(u.role) === 2 || Number(u.role) === 1) && !!u.email;
const isPaying = (u) => u.subscription === true || u.isPaid === true || u.compedAccess === true;
const uid = (u) => u?.[USERS_KEY] ?? u?.id;
const iso = (secs) => (secs ? new Date(secs * 1000).toISOString() : null);
const rand = () => Math.random().toString(36).slice(2, 8);
const createdOf = (u) => u.createdAt || u.creationDate || null;

/* ------------------------------------------------------------- email -- */

const escapeHtml = (s) => String(s).replace(/[&<>"]/g, (ch) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[ch]);
function htmlEmail(text) {
  const paras = escapeHtml(text)
    .split(/\n{2,}/)
    .map((p) => `<p style="margin:0 0 14px">${p.replace(/\n/g, "<br>").replace(/(https?:\/\/[^\s<]+)/g, '<a href="$1" style="color:#2b6de8">$1</a>')}</p>`)
    .join("");
  return `<div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.5;color:#1b1f24;max-width:560px">${paras}<p style="margin:24px 0 0;font-size:12px;color:#5b6470">Meksova · <a href="${APP_URL}" style="color:#5b6470">${APP_URL.replace("https://", "")}</a></p></div>`;
}

/** Sends one email. Never throws: returns { ok, why }. */
async function sendEmail(to, subject, text) {
  if (!E.SES_FROM) return { ok: false, why: "Email isn't set up yet" };
  try {
    await ses.send(
      new SendEmailCommand({
        Source: E.SES_FROM,
        Destination: { ToAddresses: [to] },
        Message: { Subject: { Data: String(subject).slice(0, 200), Charset: "UTF-8" }, Body: { Text: { Data: text, Charset: "UTF-8" }, Html: { Data: htmlEmail(text), Charset: "UTF-8" } } },
      })
    );
    return { ok: true };
  } catch (e) {
    console.error("SES send failed", to, e.name, e.message);
    return { ok: false, why: e.name === "MessageRejected" ? e.message : e.name };
  }
}

async function ownerEmails(settings) {
  const users = await scanAll({ TableName: USERS, FilterExpression: "#r = :o OR #r = :os", ExpressionAttributeNames: { "#r": "role" }, ExpressionAttributeValues: { ":o": 0, ":os": "0" } });
  const owners = users.filter((u) => !u.disabled && u.email).map((u) => u.email);
  const extra = (settings?.recipients || []).filter((r) => String(r).includes("@"));
  const wantOwner = !settings?.recipients || settings.recipients.includes("owner");
  return [...new Set([...(wantOwner ? owners : []), ...extra])];
}

// Alerts emailed when the owner hasn't saved alert settings yet.
const DEFAULT_EMAIL_ALERTS = new Set(["payment.failed", "ticket.urgent", "service.down", "request.created", "digest.daily"]);

/** Bell notification in the console, plus an email when alert settings say so. */
async function notify(kind, text, tab, { to, force } = {}) {
  const at = new Date().toISOString();
  const id = `n${Date.now()}${rand()}`;
  await putDoc("notifications", id, { id, kind, text, at, read: false, tab });
  const settings = await getDoc("alertSettings", "_doc");
  const ev = settings?.events?.[kind];
  const emailIt = to || force ? true : settings ? !!(ev?.on && (ev.channels || []).includes("email")) : DEFAULT_EMAIL_ALERTS.has(kind);
  if (!emailIt) return;
  const recipients = to ? [to] : await ownerEmails(settings);
  for (const r of recipients) await sendEmail(r, `Meksova: ${text}`.slice(0, 150), `${text}\n\nOpen the console: ${ADMIN_URL}/admin/console`);
}

/* ---------------------------------------------------------- messages -- */

function inAudience(u, audience, ids) {
  if (audience === "direct") return ids.includes(uid(u));
  if (Number(u.role) !== 2 && Number(u.role) !== 1) return false;
  if (u.pendingDeletion) return false;
  // Suspended accounts only hear from you when you pick them on purpose.
  if (u.disabled && audience !== "suspended") return false;
  const trialOn = u.trialEndDate && new Date(u.trialEndDate) > new Date();
  const paying = isPaying(u);
  switch (audience) {
    case "paying": return paying;
    case "trial": return !paying && trialOn;
    case "expired": return !paying && u.trialEndDate && !trialOn;
    case "suspended": return !!u.disabled;
    case "all": return !u.disabled;
    default: return false;
  }
}

async function deliver(record) {
  const users = await scanAll({ TableName: USERS });
  const targets = users.filter((u) => inAudience(u, record.audience, record.userIds || []) && u.email);
  let emailed = 0;
  let failed = 0;
  let lastError = "";
  if ((record.channels || []).includes("email")) {
    for (const u of targets) {
      const r = await sendEmail(u.email, record.subject, `${record.body}${record.link ? `\n\n${record.link}` : ""}`);
      if (r.ok) emailed += 1;
      else {
        failed += 1;
        lastError = r.why;
      }
    }
  }
  const pushNote = (record.channels || []).includes("push") ? "Push isn't set up yet (needs Firebase in the mobile app)" : "";
  return { ...record, recipients: targets.length, emailed, failed, lastError: lastError || undefined, note: pushNote || undefined, status: !E.SES_FROM ? "stored" : failed && !emailed ? "failed" : "sent", sentAt: new Date().toISOString() };
}

async function sendBroadcast(c, b) {
  const id = `${new Date().toISOString()}#${rand()}`;
  const scheduled = b.scheduledFor && new Date(b.scheduledFor) > new Date();
  const base = { id, subject: b.subject, body: b.body, link: b.link, channels: b.channels, audience: b.audience, audienceLabel: b.audienceLabel, userIds: b.userIds, scheduledFor: b.scheduledFor, by: c.email };
  let record;
  if (scheduled) {
    const users = await scanAll({ TableName: USERS });
    record = { ...base, status: "scheduled", recipients: users.filter((u) => inAudience(u, b.audience, b.userIds || [])).length };
  } else {
    record = await deliver(base);
  }
  await putDoc("messages", id, record);
  await audit(c, scheduled ? "message.schedule" : "message.send", `${record.recipients} ${b.audienceLabel || b.audience}`, b.subject);
  return record;
}

/* ----------------------------------------------------- Stripe/PayPal -- */

function form(obj, prefix = "", out = []) {
  for (const [k, v] of Object.entries(obj)) {
    if (v === undefined) continue;
    const key = prefix ? `${prefix}[${k}]` : k;
    if (Array.isArray(v)) v.forEach((x, i) => (x !== null && typeof x === "object" ? form(x, `${key}[${i}]`, out) : out.push([`${key}[]`, String(x)])));
    else if (v !== null && typeof v === "object") form(v, key, out);
    else out.push([key, v === null ? "" : String(v)]);
  }
  return out;
}

async function stripe(method, path, params) {
  if (!E.STRIPE_KEY) throw new HttpError(409, "Stripe isn't connected to the console yet");
  const qs = params ? new URLSearchParams(form(params)).toString() : "";
  const url = `https://api.stripe.com/v1/${path}${method === "GET" && qs ? `?${qs}` : ""}`;
  const r = await fetch(url, {
    method,
    headers: { Authorization: `Bearer ${E.STRIPE_KEY}`, "Stripe-Version": "2024-06-20", ...(method !== "GET" ? { "Content-Type": "application/x-www-form-urlencoded" } : {}) },
    body: method !== "GET" && qs ? qs : undefined,
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new HttpError(r.status === 404 ? 404 : 502, `Stripe: ${j.error?.message || r.status}`);
  return j;
}
async function stripeAll(path, params = {}, max = 2000) {
  const out = [];
  let after;
  while (out.length < max) {
    const page = await stripe("GET", path, { limit: 100, ...params, starting_after: after });
    out.push(...page.data);
    if (!page.has_more || !page.data.length) break;
    after = page.data[page.data.length - 1].id;
  }
  return out;
}

const PP_BASE = () => ((E.PAYPAL_MODE || (IS_PROD ? "live" : "sandbox")) === "live" ? "https://api-m.paypal.com" : "https://api-m.sandbox.paypal.com");
let ppToken = null;
async function paypal(method, path, body) {
  if (!E.PAYPAL_CLIENT_ID || !E.PAYPAL_SECRET) throw new HttpError(409, "PayPal isn't connected to the console yet");
  if (!ppToken || ppToken.exp < Date.now()) {
    const t = await fetch(`${PP_BASE()}/v1/oauth2/token`, { method: "POST", headers: { Authorization: `Basic ${Buffer.from(`${E.PAYPAL_CLIENT_ID}:${E.PAYPAL_SECRET}`).toString("base64")}`, "Content-Type": "application/x-www-form-urlencoded" }, body: "grant_type=client_credentials" });
    const tj = await t.json().catch(() => ({}));
    if (!t.ok) throw new HttpError(502, "PayPal: couldn't sign in with the app's PayPal keys");
    ppToken = { v: tj.access_token, exp: Date.now() + (Number(tj.expires_in || 300) - 60) * 1000 };
  }
  const r = await fetch(`${PP_BASE()}${path}`, { method, headers: { Authorization: `Bearer ${ppToken.v}`, "Content-Type": "application/json" }, body: body ? JSON.stringify(body) : undefined });
  if (r.status === 204) return {};
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new HttpError(r.status === 404 ? 404 : 502, `PayPal: ${j.details?.[0]?.description || j.message || r.status}`);
  return j;
}

const monthlyOf = (price, qty = 1) => {
  const amt = ((price?.unit_amount || 0) / 100) * qty;
  const n = price?.recurring?.interval_count || 1;
  const per = { year: 1 / 12, month: 1, week: 52 / 12, day: 365 / 12 }[price?.recurring?.interval] ?? 1;
  return (amt * per) / n;
};

function normStripe(s, u) {
  const items = s.items?.data || [];
  const main = items[0]?.price;
  const yearly = main?.recurring?.interval === "year";
  return {
    id: s.id,
    provider: "Stripe",
    userId: uid(u) || s.metadata?.userId || null,
    email: (u?.email || s.customer?.email || "").toLowerCase(),
    status: s.status,
    subscriptionPlan: yearly ? "Yearly" : "Monthly",
    planName: main?.nickname || "",
    interval: main?.recurring?.interval || "",
    amount: items.reduce((t, i) => t + ((i.price?.unit_amount || 0) / 100) * (i.quantity || 1), 0),
    monthly: items.reduce((t, i) => t + monthlyOf(i.price, i.quantity || 1), 0),
    createdAt: iso(s.created),
    startedPaying: iso(Math.max(s.created || 0, s.trial_end || 0)),
    currentPeriodEnd: iso(s.current_period_end ?? items[0]?.current_period_end),
    cancelAtPeriodEnd: !!s.cancel_at_period_end,
    canceledAt: iso(s.canceled_at),
    endedAt: iso(s.ended_at),
    pausedUntil: s.pause_collection ? iso(s.pause_collection.resumes_at) || "indefinite" : null,
    cancelReason: s.cancellation_details?.feedback || null,
    cancelComment: s.cancellation_details?.comment || null,
    customerId: typeof s.customer === "string" ? s.customer : s.customer?.id,
  };
}

const ppPlans = new Map();
async function ppPlan(planId) {
  if (!planId) return null;
  if (!ppPlans.has(planId)) {
    const p = await paypal("GET", `/v1/billing/plans/${planId}`).catch(() => null);
    const cycle = p?.billing_cycles?.find((b) => b.tenure_type === "REGULAR") || p?.billing_cycles?.[0];
    ppPlans.set(planId, cycle ? { unit: cycle.frequency?.interval_unit, count: cycle.frequency?.interval_count || 1, price: Number(cycle.pricing_scheme?.fixed_price?.value || 0), name: p.name } : null);
  }
  return ppPlans.get(planId);
}
async function normPaypal(id, u) {
  const s = await paypal("GET", `/v1/billing/subscriptions/${id}`);
  const plan = await ppPlan(s.plan_id);
  const yearly = plan?.unit === "YEAR";
  const st = String(s.status || "").toUpperCase();
  const price = plan?.price || Number(s.billing_info?.last_payment?.amount?.value || 0);
  return {
    id,
    provider: "PayPal",
    userId: uid(u),
    email: (u.email || "").toLowerCase(),
    status: { ACTIVE: "active", SUSPENDED: "active", CANCELLED: "canceled", EXPIRED: "canceled", APPROVAL_PENDING: "incomplete", APPROVED: "incomplete" }[st] || st.toLowerCase(),
    subscriptionPlan: yearly ? "Yearly" : "Monthly",
    planName: plan?.name || "",
    interval: yearly ? "year" : "month",
    amount: price,
    monthly: yearly ? price / 12 / (plan?.count || 1) : price / (plan?.count || 1),
    createdAt: s.create_time || null,
    startedPaying: s.start_time || s.create_time || null,
    currentPeriodEnd: s.billing_info?.next_billing_time || null,
    cancelAtPeriodEnd: false,
    canceledAt: st === "CANCELLED" ? s.status_update_time : null,
    endedAt: st === "CANCELLED" || st === "EXPIRED" ? s.status_update_time : null,
    pausedUntil: st === "SUSPENDED" ? "indefinite" : null,
  };
}

/** Every subscription, straight from Stripe and PayPal, matched to customers. */
async function liveSubscriptions(users) {
  users = users || (await scanAll({ TableName: USERS }));
  const bySub = new Map(users.filter((u) => u.subscriptionId).map((u) => [String(u.subscriptionId), u]));
  const byEmail = new Map(users.filter((u) => u.email).map((u) => [u.email.toLowerCase(), u]));
  const out = [];
  if (E.STRIPE_KEY) {
    const subs = await stripeAll("subscriptions", { status: "all", expand: ["data.customer"] });
    for (const s of subs) {
      const u = bySub.get(s.id) || byEmail.get(String(s.customer?.email || "").toLowerCase()) || null;
      if (u || s.status !== "incomplete_expired") out.push(normStripe(s, u));
    }
  }
  if (E.PAYPAL_CLIENT_ID) {
    const pp = users.filter((u) => String(u.subscriptionId || "").startsWith("I-"));
    const got = await Promise.allSettled(pp.map((u) => normPaypal(String(u.subscriptionId), u)));
    got.forEach((g) => g.status === "fulfilled" && out.push(g.value));
  }
  return out;
}
const billingConnected = () => !!(E.STRIPE_KEY || E.PAYPAL_CLIENT_ID);

async function invoicesFor(userId) {
  const u = await getUser(userId);
  if (!u) throw new HttpError(404, "No such customer");
  const id = String(u.subscriptionId || "");
  if (id.startsWith("sub_")) {
    const list = await stripe("GET", "invoices", { subscription: id, limit: 24, expand: ["data.charge"] });
    return list.data.map((i) => {
      const card = i.charge?.payment_method_details?.card;
      const refunded = (i.charge?.amount_refunded || 0) / 100;
      const amount = (i.amount_paid || i.total || 0) / 100;
      const failed = i.status === "open" && (i.attempt_count || 0) > 0;
      return { id: i.id, date: iso(i.created), amount, status: refunded && refunded >= amount ? "refunded" : refunded ? "partly refunded" : i.status === "paid" ? "paid" : failed ? "failed" : i.status, refunded, method: card ? `${card.brand[0].toUpperCase()}${card.brand.slice(1)} •• ${card.last4}` : "Card", url: i.hosted_invoice_url || null };
    });
  }
  if (id.startsWith("I-")) {
    const end = new Date();
    const start = new Date(end.getTime() - 730 * DAY);
    const r = await paypal("GET", `/v1/billing/subscriptions/${id}/transactions?start_time=${start.toISOString()}&end_time=${end.toISOString()}`);
    return (r.transactions || [])
      .map((t) => ({ id: t.id, date: t.time, amount: Number(t.amount_with_breakdown?.gross_amount?.value || 0), status: { COMPLETED: "paid", REFUNDED: "refunded", PARTIALLY_REFUNDED: "partly refunded", DECLINED: "failed", PENDING: "pending" }[t.status] || String(t.status).toLowerCase(), refunded: t.status === "REFUNDED" ? Number(t.amount_with_breakdown?.gross_amount?.value || 0) : 0, method: "PayPal" }))
      .reverse();
  }
  return [];
}

async function billingAction(c, b) {
  const kind = b.kind;
  if (!c.can("billing.manage")) deny();
  if ((kind === "refund" || kind === "cancel") && !(await staffMayPublish(c, `billing.${kind}`))) deny("This needs the owner's approval");
  const u = await getUser(b.userId);
  if (!u) throw new HttpError(404, "No such customer");
  if (kind === "promo") {
    const r = await applyPromo(u, b.code, { by: c.email });
    await audit(c, "billing.promo", u.email, `${String(b.code).toUpperCase()}: ${r.pending ? "held until they subscribe" : "applied"}`);
    return { ok: true, detail: r.pending ? `${String(b.code).toUpperCase()} will apply when they subscribe` : r.message.replace("your next payment", "their next payment") };
  }
  const id = String(u.subscriptionId || "");
  if (!id) throw new HttpError(409, "This customer has no subscription on file");
  const reason = String(b.reason || "").slice(0, 300);
  let detail = "";

  if (id.startsWith("sub_")) {
    if (kind === "refund") {
      const amount = Math.round(Number(b.amount) * 100);
      if (!(amount > 0)) throw new HttpError(400, "Enter an amount to refund");
      const inv = await stripe("GET", `invoices/${b.invoiceId}`);
      if (inv.subscription !== id) throw new HttpError(400, "That invoice isn't from this customer's subscription");
      if (!inv.payment_intent && !inv.charge) throw new HttpError(409, "That invoice has no payment to refund");
      await stripe("POST", "refunds", { ...(inv.payment_intent ? { payment_intent: inv.payment_intent } : { charge: inv.charge }), amount, reason: "requested_by_customer", metadata: { by: c.email, note: reason } });
      detail = `Refunded $${(amount / 100).toFixed(2)}`;
    } else if (kind === "cancel") {
      if (b.when === "now") {
        await stripe("DELETE", `subscriptions/${id}`, { cancellation_details: reason ? { comment: reason } : undefined });
        await setUserFields(uid(u), { subscription: false, isPaid: false });
        detail = "Cancelled immediately";
      } else {
        await stripe("POST", `subscriptions/${id}`, { cancel_at_period_end: true, cancellation_details: reason ? { comment: reason } : undefined });
        detail = "Cancels at period end";
      }
    } else if (kind === "pause") {
      const months = Math.min(6, Math.max(1, Number(b.months) || 1));
      await stripe("POST", `subscriptions/${id}`, { pause_collection: { behavior: "void", resumes_at: Math.floor((Date.now() + months * 30 * DAY) / 1000) } });
      detail = `Paused for ${months} month${months === 1 ? "" : "s"}`;
    } else if (kind === "resume") {
      await stripe("POST", `subscriptions/${id}`, { pause_collection: null, cancel_at_period_end: false });
      detail = "Resumed billing";
    } else if (kind === "switch") {
      const s = await stripe("GET", `subscriptions/${id}`);
      const item = s.items.data[0];
      const want = /year/i.test(b.plan) ? "year" : "month";
      const prices = await stripe("GET", "prices", { product: item.price.product, active: true, type: "recurring", limit: 100 });
      const next = prices.data.find((p) => p.recurring?.interval === want && p.currency === item.price.currency);
      if (!next) throw new HttpError(409, `There's no ${want}ly price for this plan in Stripe yet`);
      await stripe("POST", `subscriptions/${id}`, { items: [{ id: item.id, price: next.id }], proration_behavior: "create_prorations" });
      detail = `Switched to ${want === "year" ? "Yearly" : "Monthly"} (prorated)`;
    } else throw new HttpError(400, "Unknown billing action");
  } else if (id.startsWith("I-")) {
    const note = { reason: reason || `Changed by Meksova support (${c.email})` };
    if (kind === "cancel") {
      await paypal("POST", `/v1/billing/subscriptions/${id}/cancel`, note);
      await setUserFields(uid(u), { subscription: false, isPaid: false });
      detail = "Cancelled in PayPal (PayPal ends it right away)";
    } else if (kind === "pause") {
      await paypal("POST", `/v1/billing/subscriptions/${id}/suspend`, note);
      detail = "Paused in PayPal until resumed";
    } else if (kind === "resume") {
      await paypal("POST", `/v1/billing/subscriptions/${id}/activate`, note);
      detail = "Resumed billing";
    } else if (kind === "refund") {
      const amount = Number(b.amount);
      if (!(amount > 0)) throw new HttpError(400, "Enter an amount to refund");
      await paypal("POST", `/v2/payments/captures/${encodeURIComponent(b.invoiceId)}/refund`, { amount: { value: amount.toFixed(2), currency_code: "USD" }, note_to_payer: reason || undefined });
      detail = `Refunded $${amount.toFixed(2)} through PayPal`;
    } else if (kind === "switch") {
      throw new HttpError(409, "PayPal plans can't be switched from here. Cancel, and the customer picks the new plan in the app.");
    } else throw new HttpError(400, "Unknown billing action");
  } else {
    throw new HttpError(409, "This subscription isn't from Stripe or PayPal");
  }
  await audit(c, `billing.${kind}`, u.email, detail + (reason ? ` — ${reason}` : ""));
  return { ok: true, detail };
}

async function setUserFields(id, fields, remove = []) {
  const names = {};
  const values = {};
  const sets = Object.keys(fields).map((k, i) => {
    names[`#s${i}`] = k;
    values[`:s${i}`] = fields[k];
    return `#s${i} = :s${i}`;
  });
  const rems = remove.map((k, i) => {
    names[`#r${i}`] = k;
    return `#r${i}`;
  });
  const expr = [sets.length ? `SET ${sets.join(", ")}` : "", rems.length ? `REMOVE ${rems.join(", ")}` : ""].filter(Boolean).join(" ");
  if (!expr) return;
  await ddb.send(new UpdateCommand({ TableName: USERS, Key: { [USERS_KEY]: id }, UpdateExpression: expr, ExpressionAttributeNames: names, ExpressionAttributeValues: Object.keys(values).length ? values : undefined }));
}

/* ----------------------------------------------------------- revenue -- */

const CANCEL_LABELS = { too_expensive: "Too expensive", switched_service: "Switched to another app", unused: "Not using it enough", missing_features: "Missing a feature", too_complex: "Too hard to use", low_quality: "Quality problems", customer_service: "Support problems", other: "Other / no answer" };

async function revenue() {
  if (!billingConnected()) throw new HttpError(404, "revenue isn't connected yet");
  const subs = (await liveSubscriptions()).filter((s) => !["incomplete", "incomplete_expired"].includes(s.status));
  const now = new Date();
  const months = [];
  for (let i = 11; i >= 0; i -= 1) {
    const start = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - i, 1));
    const end = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - i + 1, 1));
    const at = end > now ? now : end;
    let paying = 0;
    let mrr = 0;
    let newPaid = 0;
    let churned = 0;
    for (const s of subs) {
      const from = new Date(s.startedPaying || s.createdAt);
      const to = s.endedAt ? new Date(s.endedAt) : null;
      if (from < at && (!to || to >= at) && s.status !== "trialing") {
        paying += 1;
        mrr += s.monthly || 0;
      }
      if (from >= start && from < end) newPaid += 1;
      if (to && to >= start && to < end) churned += 1;
    }
    months.push({ month: start.toISOString().slice(0, 7), mrr: Math.round(mrr * 100) / 100, paying, newPaid, churned, refunds: 0, refunded: 0 });
  }
  if (E.STRIPE_KEY) {
    const since = Math.floor(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 11, 1) / 1000);
    const refunds = await stripeAll("refunds", { created: { gte: since } }).catch(() => []);
    for (const r of refunds) {
      const m = months.find((x) => x.month === iso(r.created).slice(0, 7));
      if (m && r.status !== "failed" && r.status !== "canceled") {
        m.refunds += 1;
        m.refunded = Math.round((m.refunded + r.amount / 100) * 100) / 100;
      }
    }
  }
  const reasons = {};
  subs.filter((s) => s.endedAt || s.cancelAtPeriodEnd).forEach((s) => {
    const label = CANCEL_LABELS[s.cancelReason] || (s.cancelComment ? "Other / no answer" : "Other / no answer");
    reasons[label] = (reasons[label] || 0) + 1;
  });
  const cancelReasons = Object.entries(reasons).map(([reason, n]) => ({ reason, n })).sort((a, b) => b.n - a.n);
  return { months, cancelReasons, source: [E.STRIPE_KEY && "Stripe", E.PAYPAL_CLIENT_ID && "PayPal"].filter(Boolean).join(" + ") };
}

/* ------------------------------------------------------------- usage -- */

const dayKey = (d) => new Date(d).toISOString().slice(0, 10);

/** Customer app calls this at most a few times a day: "this person used Meksova today". */
async function markSeen(c, platform) {
  const p = platform === "app" ? "appUsers" : "webUsers";
  const now = new Date();
  await ddb.send(new UpdateCommand({ TableName: ADMIN, Key: { collection: "activity", id: dayKey(now) }, UpdateExpression: "ADD #u :s, #p :s", ExpressionAttributeNames: { "#u": "users", "#p": p }, ExpressionAttributeValues: { ":s": new Set([c.sub]) } }));
  try {
    await ddb.send(new UpdateCommand({ TableName: USERS, Key: { [USERS_KEY]: c.sub }, UpdateExpression: "SET lastActiveAt = :t, lastPlatform = :p", ConditionExpression: "attribute_exists(#k)", ExpressionAttributeNames: { "#k": USERS_KEY }, ExpressionAttributeValues: { ":t": now.toISOString(), ":p": platform === "app" ? "app" : "web" } }));
  } catch (e) {
    if (e.name !== "ConditionalCheckFailedException") throw e;
  }
}

async function usage() {
  const now = Date.now();
  const days = Array.from({ length: 30 }, (_, i) => dayKey(now - (29 - i) * DAY));
  const seen = await Promise.all(days.map((d) => ddb.send(new GetCommand({ TableName: ADMIN, Key: { collection: "activity", id: d } })).then((r) => r.Item || {})));
  const sets = days.map((_, i) => new Set(seen[i].users || []));
  const web = new Set();
  const app = new Set();
  seen.forEach((s) => {
    (s.webUsers || []).forEach((x) => web.add(x));
    (s.appUsers || []).forEach((x) => app.add(x));
  });

  // Transactions people added count as activity too (covers days before tracking began).
  const txUsers30 = new Set();
  if (E.TX_TABLE) {
    const tx = await scanAll({ TableName: E.TX_TABLE, ProjectionExpression: "userId, createdAt" });
    for (const t of tx) {
      if (!t.userId || !t.createdAt) continue;
      const i = days.indexOf(String(t.createdAt).slice(0, 10));
      if (i >= 0) {
        sets[i].add(t.userId);
        txUsers30.add(t.userId);
      }
    }
  }
  const union = (from) => sets.slice(from).reduce((acc, s) => (s.forEach((x) => acc.add(x)), acc), new Set());
  const users = await scanAll({ TableName: USERS });
  const customers = users.filter(isCustomer);
  const signups30 = customers.filter((u) => createdOf(u) && Date.parse(createdOf(u)) > now - 30 * DAY).length;
  const both = [...web].filter((x) => app.has(x)).length;
  return {
    dau: sets.map((s) => s.size),
    wau: union(23).size,
    mau: union(0).size,
    platform: web.size || app.size ? [{ label: "Web", n: web.size - both }, { label: "Android app", n: app.size - both }, { label: "Both", n: both }] : [],
    features: [
      { key: "transactions", label: "Added a transaction", users: txUsers30.size },
      { key: "signups", label: "Signed up", users: signups30 },
      { key: "paying", label: "Paying now", users: customers.filter(isPaying).length },
    ],
    trackingSince: (await getDoc("meta", "activityStarted")) || null,
  };
}

/* ------------------------------------------------------------ health -- */

async function metrics(queries, hours, period) {
  const end = new Date(Math.ceil(Date.now() / 3600000) * 3600000);
  const start = new Date(end.getTime() - hours * 3600000);
  const r = await cw.send(new GetMetricDataCommand({ StartTime: start, EndTime: end, ScanBy: "TimestampAscending", MetricDataQueries: queries.map((q) => ({ Id: q.id, MetricStat: { Metric: { Namespace: q.ns, MetricName: q.name, Dimensions: q.dims }, Period: period, Stat: q.stat }, ReturnData: true })) }));
  const byId = {};
  for (const res of r.MetricDataResults || []) {
    const map = new Map(res.Timestamps.map((t, i) => [new Date(t).getTime(), res.Values[i]]));
    const slots = Math.round((hours * 3600) / period);
    byId[res.Id] = Array.from({ length: slots }, (_, i) => map.get(start.getTime() + i * period * 1000) || 0);
  }
  return byId;
}
const sum = (a) => (a || []).reduce((t, v) => t + v, 0);
const tone = (errPct, warn, bad) => (errPct >= bad ? "down" : errPct >= warn ? "degraded" : "ok");

async function health() {
  const services = [];
  let errors24 = Array(24).fill(0);
  let uptime30 = null;
  if (E.API_NAME) {
    const api = [{ Name: "ApiName", Value: E.API_NAME }, { Name: "Stage", Value: E.ENV_NAME }];
    const fn = (name, alias) => [{ Name: "FunctionName", Value: name }, ...(alias ? [{ Name: "Resource", Value: `${name}:${alias}` }] : [])];
    const ns = "AWS/ApiGateway";
    const h = await metrics(
      [
        { id: "cnt", ns, name: "Count", dims: api, stat: "Sum" },
        { id: "e5", ns, name: "5XXError", dims: api, stat: "Sum" },
        { id: "lat", ns, name: "Latency", dims: api, stat: "Average" },
        { id: "fe", ns: "AWS/Lambda", name: "Errors", dims: fn("MesobFinance", E.ENV_NAME), stat: "Sum" },
        { id: "fi", ns: "AWS/Lambda", name: "Invocations", dims: fn("MesobFinance", E.ENV_NAME), stat: "Sum" },
        { id: "fd", ns: "AWS/Lambda", name: "Duration", dims: fn("MesobFinance", E.ENV_NAME), stat: "Average" },
        { id: "ae", ns: "AWS/Lambda", name: "Errors", dims: fn(`mesob-admin-${E.ENV_NAME}`), stat: "Sum" },
        { id: "ai", ns: "AWS/Lambda", name: "Invocations", dims: fn(`mesob-admin-${E.ENV_NAME}`), stat: "Sum" },
      ],
      24,
      3600
    );
    const d = await metrics(
      [
        { id: "cnt", ns, name: "Count", dims: api, stat: "Sum" },
        { id: "e5", ns, name: "5XXError", dims: api, stat: "Sum" },
      ],
      720,
      86400
    );
    errors24 = h.e5.map((v) => Math.round(v));
    const pct = (e, n) => (n ? Math.round((e / n) * 1000) / 10 : 0);
    const latVals = h.lat.filter((v) => v > 0);
    const apiErr = pct(sum(h.e5), sum(h.cnt));
    services.push({ name: "App API", status: tone(apiErr, 1, 10), latencyMs: latVals.length ? Math.round(sum(latVals) / latVals.length) : null, errorRate: apiErr, note: `${Math.round(sum(h.cnt)).toLocaleString()} requests in 24h` });
    const fnErr = pct(sum(h.fe), sum(h.fi));
    const durVals = h.fd.filter((v) => v > 0);
    services.push({ name: "App backend (Lambda)", status: tone(fnErr, 1, 10), latencyMs: durVals.length ? Math.round(sum(durVals) / durVals.length) : null, errorRate: fnErr });
    const adErr = pct(sum(h.ae), sum(h.ai));
    services.push({ name: "Owner console backend", status: tone(adErr, 2, 20), latencyMs: null, errorRate: adErr });
    const n30 = sum(d.cnt);
    uptime30 = n30 ? Math.round((1 - sum(d.e5) / n30) * 10000) / 100 : 100;
  }
  if (E.SES_FROM) {
    const st = await ses.send(new GetSendStatisticsCommand({})).catch(() => null);
    const pts = (st?.SendDataPoints || []).filter((p) => new Date(p.Timestamp) > new Date(Date.now() - DAY));
    const tries = sum(pts.map((p) => p.DeliveryAttempts));
    const bad = sum(pts.map((p) => p.Bounces + p.Rejects));
    const rate = tries ? Math.round((bad / tries) * 1000) / 10 : 0;
    services.push({ name: "Email delivery", status: tone(rate, 3, 10), latencyMs: null, errorRate: rate, note: `${tries} sent in 24h from ${E.SES_FROM.replace(/^.*</, "").replace(">", "")}` });
  } else {
    services.push({ name: "Email delivery", status: "degraded", latencyMs: null, errorRate: 0, note: "Not set up yet" });
  }
  services.push({ name: "Push delivery", status: "degraded", latencyMs: null, errorRate: 0, note: "Not set up yet — needs Firebase in the mobile app" });

  const issues = await listDocs("issues");
  const recent = issues
    .filter((i) => i.lastSeen && i.status !== "fixed" && i.status !== "ignored")
    .sort((a, b) => Date.parse(b.lastSeen) - Date.parse(a.lastSeen))
    .slice(0, 6)
    .map((i) => ({ at: i.lastSeen, service: i.platform || "App", message: i.title, count: i.count }));
  const stored = (await getDoc("healthIncidents", "_doc")) || { incidents: [] };
  return { uptime30, uptimeNote: "Share of app requests in the last 30 days that didn't fail on the server", services, errors24, recent, incidents: stored.incidents || [] };
}

/* --------------------------------------------------- rules & automations -- */

const within30 = (log) => (log || []).filter((t) => Date.parse(t) > Date.now() - 30 * DAY);

function condMatch(cond, ctx) {
  const raw = String(ctx[cond.field] ?? "").toLowerCase().trim();
  const vals = String(cond.value || "").toLowerCase().split(",").map((s) => s.trim()).filter(Boolean);
  if (cond.op === "contains") return vals.some((v) => raw.includes(v));
  if (cond.op === "is") return vals.includes(raw);
  if (cond.op === "not") return !vals.includes(raw);
  return false;
}

async function addTag(u, tag) {
  try {
    await ddb.send(new UpdateCommand({ TableName: USERS, Key: { [USERS_KEY]: uid(u) }, UpdateExpression: "SET consoleTags = list_append(if_not_exists(consoleTags, :e), :t)", ConditionExpression: "attribute_exists(#k) AND NOT contains(consoleTags, :v)", ExpressionAttributeNames: { "#k": USERS_KEY }, ExpressionAttributeValues: { ":e": [], ":t": [tag], ":v": tag } }));
  } catch (e) {
    if (e.name !== "ConditionalCheckFailedException") throw e;
  }
}

/** Runs every enabled rule for a trigger. Ticket edits are made on the passed ticket object. */
async function runRules(trigger, ctx, { ticket, user } = {}) {
  const rules = (await listDocs("rules")).filter((r) => r.enabled && r.trigger === trigger);
  for (const r of rules) {
    if (!(r.conditions || []).every((c) => condMatch(c, ctx))) continue;
    for (const a of r.actions || []) {
      if (a.type === "assign" && ticket) ticket.assignee = a.value;
      else if (a.type === "priority" && ticket) ticket.priority = a.value;
      else if (a.type === "status" && ticket) ticket.status = a.value;
      else if (a.type === "tag" && user) await addTag(user, a.value);
      else if (a.type === "email" && user?.email) await sendAutomation(a.value, user, `rule-${r.id}`);
      else if (a.type === "notify") await notify("rule", `Rule “${r.name}”: ${ctx.summary}`, ticket ? "support" : "users", { force: true, to: a.value === "owner" ? undefined : ticket?.assignee || undefined });
    }
    const runLog = [...within30(r.runLog), new Date().toISOString()];
    await putDoc("rules", r.id, { ...r, runLog, runs30: runLog.length, lastRunAt: runLog[runLog.length - 1] });
  }
}

async function markOnce(key, extra = {}) {
  try {
    await ddb.send(new PutCommand({ TableName: ADMIN, Item: { collection: "sent", id: key, doc: { id: key, at: new Date().toISOString(), ...extra } }, ConditionExpression: "attribute_not_exists(id)" }));
    return true;
  } catch (e) {
    if (e.name === "ConditionalCheckFailedException") return false;
    throw e;
  }
}

const fill = (s, u) => String(s || "").replace(/\{name\}/g, (u.name || "").split(" ")[0] || "there");

/** Sends an automation's email to one customer, once per (automation, customer, key). */
async function sendAutomation(automationId, u, key = "") {
  const a = await getDoc("automations", automationId);
  if (!a || !u.email || u.pendingDeletion) return false;
  if (!(await markOnce(`${automationId}|${uid(u)}${key ? `|${key}` : ""}`, { automation: automationId, userId: uid(u) }))) return false;
  const r = await sendEmail(u.email, fill(a.subject, u), `${fill(a.body, u)}\n\nOpen Meksova: ${APP_URL}`);
  if (r.ok) {
    const sentLog = [...within30(a.sentLog), new Date().toISOString()];
    await putDoc("automations", a.id, { ...a, sentLog, sent30: sentLog.length, opened30: a.opened30 ?? null, lastSentAt: sentLog[sentLog.length - 1] });
  }
  return r.ok;
}

/* ---------------------------------------------------------- deletion -- */

async function cognitoUsernames(email) {
  if (!E.POOL_ID || !email) return [];
  const r = await cognito.send(new ListUsersCommand({ UserPoolId: E.POOL_ID, Filter: `email = "${String(email).replace(/"/g, "")}"`, Limit: 60 }));
  return (r.Users || []).map((x) => x.Username);
}

async function cancelBillingNow(u) {
  const id = String(u.subscriptionId || "");
  try {
    if (id.startsWith("sub_")) {
      const s = await stripe("GET", `subscriptions/${id}`);
      if (!["canceled", "incomplete_expired"].includes(s.status)) await stripe("DELETE", `subscriptions/${id}`, { cancellation_details: { comment: "Account deleted" } });
      return "Stripe subscription cancelled";
    }
    if (id.startsWith("I-")) {
      await paypal("POST", `/v1/billing/subscriptions/${id}/cancel`, { reason: "Account deleted" });
      return "PayPal subscription cancelled";
    }
    return "No subscription";
  } catch (e) {
    return `Billing NOT cancelled: ${e.message} — cancel it by hand`;
  }
}

/** Closes the login now and keeps everything for 30 days, then the scheduler purges it. */
async function scheduleDeletion(u, by, reason, requestId) {
  if (Number(u.role) === 0 || Number(u.role) === 3) throw new HttpError(409, "Owner and staff accounts can't be deleted this way");
  const now = new Date();
  const purgeAt = new Date(now.getTime() + 30 * DAY).toISOString();
  const billing = await cancelBillingNow(u);
  for (const name of await cognitoUsernames(u.email)) await cognito.send(new AdminDisableUserCommand({ UserPoolId: E.POOL_ID, Username: name })).catch((e) => console.error("disable", name, e.name));
  await setUserFields(uid(u), { pendingDeletion: true, purgeAt, deletionRequestedAt: now.toISOString(), ...(billing.includes("cancelled") ? { subscription: false, isPaid: false } : {}) });
  const id = requestId || `del-${uid(u)}`;
  const prev = (await getDoc("requests", id)) || {};
  const doc = { ...prev, id, type: "delete", userId: uid(u), email: u.email, name: u.name || u.companyName || u.email, status: "scheduled", reason: prev.reason ?? reason ?? "", createdAt: prev.createdAt || now.toISOString(), scheduledAt: now.toISOString(), purgeAt, dueAt: purgeAt, billing, handledBy: by };
  await putDoc("requests", id, doc);
  return doc;
}

async function restoreAccount(req, by) {
  const u = await getUser(req.userId);
  if (!u) throw new HttpError(410, "This account was already permanently deleted");
  for (const name of await cognitoUsernames(u.email)) await cognito.send(new AdminEnableUserCommand({ UserPoolId: E.POOL_ID, Username: name })).catch(() => {});
  await setUserFields(uid(u), {}, ["pendingDeletion", "purgeAt", "deletionRequestedAt"]);
  const doc = { ...req, status: "restored", restoredAt: new Date().toISOString(), restoredBy: by, note: "Login re-opened. Billing stays cancelled — they can subscribe again in the app." };
  await putDoc("requests", req.id, doc);
  return doc;
}

// PURGE_TABLES = "Table:hashKey[:rangeKey],..." — every app table holding rows with a userId.
async function purgeAccount(req) {
  const u = await getUser(req.userId);
  if (u && !u.pendingDeletion) return { ...req, status: "restored", note: "Skipped: account was restored" };
  const counts = {};
  const tables = String(E.PURGE_TABLES || "").split(",").map((s) => s.trim()).filter(Boolean);
  for (const spec of tables) {
    const [table, hash, range] = spec.split(":");
    if (table === USERS) continue;
    const rows = await scanAll({ TableName: table, FilterExpression: "userId = :u", ExpressionAttributeValues: { ":u": req.userId }, ProjectionExpression: [hash, range].filter(Boolean).map((_, i) => `#k${i}`).join(", "), ExpressionAttributeNames: Object.fromEntries([hash, range].filter(Boolean).map((k, i) => [`#k${i}`, k])) });
    for (const row of rows) await ddb.send(new DeleteCommand({ TableName: table, Key: row }));
    counts[table] = rows.length;
  }
  if (u) {
    for (const name of await cognitoUsernames(u.email)) await cognito.send(new AdminDeleteUserCommand({ UserPoolId: E.POOL_ID, Username: name })).catch(() => {});
    await ddb.send(new DeleteCommand({ TableName: USERS, Key: { [USERS_KEY]: req.userId } }));
  }
  const doc = { ...req, status: "completed", completedAt: new Date().toISOString(), purged: counts };
  await putDoc("requests", req.id, doc);
  await putDoc("audit", `${doc.completedAt}#${rand()}`, { id: doc.completedAt, at: doc.completedAt, by: "scheduler", action: "account.purge", target: req.email, detail: Object.entries(counts).map(([t, n]) => `${t} ${n}`).join(", ") || "account record" });
  return doc;
}

/* ------------------------------------------------- customer-facing routes -- */

async function customerRoute(c, method, name, b) {
  if (name === "seen" && method === "POST") {
    await markSeen(c, b.platform);
    return reply(204);
  }
  const u = (await getUser(c.sub)) || { [USERS_KEY]: c.sub, email: c.email };

  if (name === "delete" && method === "POST") {
    const doc = await scheduleDeletion(u, u.email || c.email, String(b.reason || "").slice(0, 300));
    const until = new Date(doc.purgeAt).toLocaleDateString("en-US", { month: "long", day: "numeric", year: "numeric" });
    await notify("request.created", `${u.email} deleted their account (can be restored until ${until})`, "requests");
    await runRules("request.created", { summary: `${u.email} deleted their account`, businessType: u.businessType, authProvider: u.provider, text: doc.reason }, { user: u });
    await sendEmail(u.email, "Your Meksova account is closed", `Hi ${(u.name || "").split(" ")[0] || "there"},\n\nWe've closed your Meksova account and stopped any billing. Your records are kept until ${until} in case this was a mistake — reply to this email before then and we'll restore everything.\n\nAfter ${until} your data is permanently deleted.`);
    return reply(200, { ok: true, purgeAt: doc.purgeAt });
  }

  if (name === "ticket" && method === "POST") {
    const subject = String(b.subject || "").trim().slice(0, 150);
    const text = String(b.text || "").trim().slice(0, 5000);
    if (!subject || !text) throw new HttpError(400, "Add a subject and a message");
    const mine = (await listDocs("tickets")).filter((t) => t.userId === c.sub && Date.parse(t.createdAt) > Date.now() - DAY);
    if (mine.length >= 5) throw new HttpError(429, "You've sent 5 messages today. We'll reply to those first.");
    const at = new Date().toISOString();
    const ticket = { id: `t${Date.now()}${rand()}`, userId: c.sub, name: u.name || u.companyName || "", email: u.email || c.email, subject, status: "open", priority: "normal", channel: b.channel === "app" ? "App" : "In-app", category: String(b.category || "").slice(0, 40), createdAt: at, assignee: "", messages: [{ from: "customer", at, text }] };
    await runRules("ticket.created", { text: `${subject} ${text}`, businessType: u.businessType, plan: /year/i.test(u.subscriptionPlan || "") ? "Yearly" : u.subscription || u.isPaid ? "Monthly" : "None", priority: ticket.priority, authProvider: u.provider, summary: `“${subject}” from ${ticket.email}` }, { ticket, user: u });
    await putDoc("tickets", ticket.id, ticket);
    await notify(ticket.priority === "urgent" ? "ticket.urgent" : "ticket.new", `${ticket.priority === "urgent" ? "Urgent ticket" : "New ticket"}: “${subject}”`, "support");
    await sendEmail(ticket.email, `We got your message: ${subject}`, `Hi ${(ticket.name || "").split(" ")[0] || "there"},\n\nThanks for reaching out — a real person will reply here by email. You can also see the reply in Meksova under Help.\n\nYour message:\n${text}`);
    return reply(201, { id: ticket.id });
  }

  if (name === "promo" && method === "POST") {
    await promoAttempt(c.sub);
    const r = await applyPromo(u, b.code);
    await putDoc("audit", `${new Date().toISOString()}#${rand()}`, { id: new Date().toISOString(), at: new Date().toISOString(), by: u.email || c.email, action: "promo.redeem", target: String(b.code || "").toUpperCase(), detail: r.pending ? "saved until they subscribe" : "applied to subscription" });
    return reply(200, r);
  }

  if (name === "tickets" && method === "GET") {
    const mine = (await listDocs("tickets", { newestFirst: true })).filter((t) => t.userId === c.sub);
    return reply(200, { items: mine.map((t) => ({ id: t.id, subject: t.subject, status: t.status, createdAt: t.createdAt, messages: (t.messages || []).filter((m) => !m.internal).map((m) => ({ from: m.from, at: m.at, text: m.text })) })) });
  }
  throw new HttpError(404, "Not found");
}

/* -------------------------------------------------------- promo codes -- */

// Console codes become real Stripe coupons + promotion codes. Checkout lives in
// the main app backend, so customers redeem through "Have a promo code?" (here),
// which applies the code to their Stripe subscription.

function couponFor(p) {
  const months = (s) => Number(String(s).match(/\d+/)?.[0] || 0);
  if (p.kind === "free_months") {
    const n = Math.max(1, Math.min(12, Number(p.value) || 1));
    return { percent_off: 100, duration: n === 1 ? "once" : "repeating", duration_in_months: n === 1 ? undefined : n };
  }
  const pct = Math.max(1, Math.min(100, Number(p.value) || 0));
  if (p.duration === "forever") return { percent_off: pct, duration: "forever" };
  if (months(p.duration)) return { percent_off: pct, duration: "repeating", duration_in_months: months(p.duration) };
  return { percent_off: pct, duration: "once" };
}

async function createStripePromo(c, p) {
  const coupon = await stripe("POST", "coupons", { ...couponFor(p), name: `${p.code} (Meksova console)`.slice(0, 40), metadata: { consoleId: p.id, kind: p.kind, by: c.email } });
  const expires = p.expiresAt ? Math.floor(Date.parse(`${p.expiresAt}T23:59:59Z`) / 1000) : undefined;
  try {
    const code = await stripe("POST", "promotion_codes", { coupon: coupon.id, code: p.code, max_redemptions: Number(p.maxUses) || undefined, expires_at: expires && expires > Date.now() / 1000 ? expires : undefined, metadata: { consoleId: p.id } });
    return { stripeCouponId: coupon.id, stripePromoId: code.id };
  } catch (e) {
    await stripe("DELETE", `coupons/${coupon.id}`).catch(() => {});
    if (/already exists|in use/i.test(e.message)) throw new HttpError(409, `The code ${p.code} already exists in Stripe. Pick another.`);
    throw e;
  }
}

async function withStripeCounts(promos) {
  if (!E.STRIPE_KEY || !promos.some((p) => p.stripePromoId)) return promos;
  const live = await stripeAll("promotion_codes", {}, 1000).catch(() => []);
  const byId = new Map(live.map((x) => [x.id, x]));
  return promos.map((p) => {
    const x = byId.get(p.stripePromoId);
    return x ? { ...p, used: x.times_redeemed || 0, stripeActive: x.active } : p;
  });
}

const findPromo = async (code) => (await listDocs("promos")).find((p) => String(p.code).toUpperCase() === String(code || "").trim().toUpperCase());

/** Applies a console promo code to a customer's Stripe subscription (or holds it until they subscribe). */
async function applyPromo(u, code, { by } = {}) {
  if (!E.STRIPE_KEY) throw new HttpError(409, "Promo codes need Stripe, which isn't connected yet");
  const p = await findPromo(code);
  const expiredAt = p?.expiresAt && Date.parse(`${p.expiresAt}T23:59:59Z`) < Date.now();
  if (!p || !p.active || !p.stripePromoId || expiredAt) throw new HttpError(404, "That code isn't valid or has expired");
  const sp = await stripe("GET", `promotion_codes/${p.stripePromoId}`);
  if (!sp.active || (sp.max_redemptions && sp.times_redeemed >= sp.max_redemptions)) throw new HttpError(410, "That code has been used up");
  const id = String(u.subscriptionId || "");
  if (id.startsWith("I-")) throw new HttpError(409, "Promo codes work with card payments. Contact support and we'll sort it out.");
  if (!id.startsWith("sub_")) {
    await setUserFields(uid(u), { pendingPromo: { code: p.code, promoId: p.stripePromoId, at: new Date().toISOString(), by: by || u.email } });
    return { pending: true, message: `${p.code} is saved — it's applied automatically when you subscribe.` };
  }
  const s = await stripe("GET", `subscriptions/${id}`);
  if (["canceled", "incomplete_expired"].includes(s.status)) throw new HttpError(409, "This subscription has ended — subscribe again first, then add the code");
  if (s.discount) throw new HttpError(409, "A discount is already applied to this subscription");
  if (p.kind === "free_months" && s.items?.data?.[0]?.price?.recurring?.interval === "year") throw new HttpError(409, "Free-month codes are for monthly plans");
  await stripe("POST", `subscriptions/${id}`, { promotion_code: p.stripePromoId });
  await setUserFields(uid(u), { lastPromo: p.code }, ["pendingPromo"]);
  return { applied: true, message: `${p.code} applied — ${p.kind === "percent" ? `${p.value}% off` : `${p.value} free month${Number(p.value) === 1 ? "" : "s"}`} starting with your next payment.` };
}

// Too many wrong guesses in a day locks the box (stops code guessing).
async function promoAttempt(sub) {
  const r = await ddb.send(new UpdateCommand({ TableName: ADMIN, Key: { collection: "promoTries", id: `${sub}|${dayKey(Date.now())}` }, UpdateExpression: "ADD n :one", ExpressionAttributeValues: { ":one": 1 }, ReturnValues: "UPDATED_NEW" }));
  if (Number(r.Attributes?.n) > 10) throw new HttpError(429, "Too many tries today. Try again tomorrow or contact support.");
}

/* ------------------------------------------------------------ scheduler -- */

/** Every 15 minutes (EventBridge): scheduled messages, automations, rules, purges, alerts. */
async function runTick() {
  const now = Date.now();
  const WINDOW = 3 * DAY; // events older than this are never back-filled
  const log = {};
  const users = await scanAll({ TableName: USERS });
  const customers = users.filter((u) => isCustomer(u) && !u.disabled && !u.pendingDeletion);
  if (!(await getDoc("meta", "activityStarted"))) await putDoc("meta", "activityStarted", new Date().toISOString());

  // 1. Scheduled broadcasts that are due.
  const msgs = (await listDocs("messages")).filter((m) => m.status === "scheduled" && Date.parse(m.scheduledFor) <= now);
  for (const m of msgs) await putDoc("messages", m.id, await deliver(m));
  log.messages = msgs.length;

  // 2. Payment failures (Stripe past-due).
  const failed = [];
  if (E.STRIPE_KEY) {
    const past = await stripeAll("subscriptions", { status: "past_due" }).catch(() => []);
    for (const s of past) {
      const u = users.find((x) => x.subscriptionId === s.id);
      if (u) failed.push({ u, key: typeof s.latest_invoice === "string" ? s.latest_invoice : s.latest_invoice?.id || s.id, at: now });
    }
    for (const f of failed) {
      if (await markOnce(`payfail|${f.key}`)) {
        await notify("payment.failed", `Payment failed for ${f.u.email}`, "users");
        await runRules("payment.failed", { summary: `payment failed for ${f.u.email}`, businessType: f.u.businessType, plan: /year/i.test(f.u.subscriptionPlan || "") ? "Yearly" : "Monthly", authProvider: f.u.provider }, { user: f.u });
      }
    }
  }

  // 3. Rule triggers driven by time.
  for (const u of customers) {
    const created = Date.parse(createdOf(u) || "");
    const trialEnd = Date.parse(u.trialEndDate || "");
    const ctx = { summary: u.email, businessType: u.businessType, plan: isPaying(u) ? "Paid" : "None", authProvider: u.provider };
    if (created > now - WINDOW && (await markOnce(`signup|${uid(u)}`))) {
      await notify("signup.new", `New sign-up: ${u.email}`, "users");
      await runRules("signup", ctx, { user: u });
    }
    if (!isPaying(u) && trialEnd <= now && trialEnd > now - WINDOW && (await markOnce(`trialend|${uid(u)}`))) await runRules("trial.ended", ctx, { user: u });
    const last = Date.parse(u.lastActiveAt || "");
    if (last && last < now - 14 * DAY && last > now - 14 * DAY - WINDOW && (await markOnce(`inactive|${uid(u)}|${u.lastActiveAt.slice(0, 10)}`))) await runRules("inactive", ctx, { user: u });
  }

  // 4. Automations (email only; push needs Firebase).
  const autos = (await listDocs("automations")).filter((a) => a.enabled && (a.channels || []).includes("email"));
  let sent = 0;
  for (const a of autos) {
    const days = Number(a.delayDays || 0) * DAY;
    const due = (t) => t && t <= now && t > now - WINDOW;
    if (a.trigger === "payment_failed") {
      for (const f of failed) if (due(f.at + days) && (await sendAutomation(a.id, f.u, f.key))) sent += 1;
      continue;
    }
    for (const u of customers) {
      const created = Date.parse(createdOf(u) || "");
      const trialEnd = Date.parse(u.trialEndDate || "");
      const last = Date.parse(u.lastActiveAt || "");
      let t = null;
      let key = "";
      if (a.trigger === "signup") t = created + days;
      else if (a.trigger === "trial_day" && !isPaying(u)) t = created + days;
      else if (a.trigger === "trial_ends_in" && !isPaying(u) && trialEnd > now) t = trialEnd - days;
      else if (a.trigger === "inactive_days" && last) {
        t = last + days;
        key = u.lastActiveAt.slice(0, 10);
      } else if (a.trigger === "date" && a.date) {
        t = Date.parse(`${a.date}T14:00:00Z`);
        key = a.date;
      }
      if (due(t) && (await sendAutomation(a.id, u, key))) sent += 1;
    }
  }
  log.automations = sent;

  // 4b. Promo codes customers entered before subscribing.
  let promosApplied = 0;
  for (const u of users.filter((x) => x.pendingPromo && String(x.subscriptionId || "").startsWith("sub_"))) {
    try {
      const r = await applyPromo(u, u.pendingPromo.code);
      if (r.applied) {
        promosApplied += 1;
        await sendEmail(u.email, `Your promo code ${u.pendingPromo.code} is applied`, r.message);
      }
    } catch (e) {
      await setUserFields(uid(u), { pendingPromoError: e.message }, ["pendingPromo"]);
    }
  }
  log.promos = promosApplied;

  // 5. Accounts whose 30-day hold is over.
  const purge = (await listDocs("requests")).filter((r) => r.type === "delete" && r.status === "scheduled" && Date.parse(r.purgeAt) <= now);
  for (const r of purge) await purgeAccount(r);
  log.purged = purge.length;

  // 6. Server errors spike -> incident + alert (once per hour).
  try {
    if (E.API_NAME) {
      const api = [{ Name: "ApiName", Value: E.API_NAME }, { Name: "Stage", Value: E.ENV_NAME }];
      const m = await metrics([{ id: "cnt", ns: "AWS/ApiGateway", name: "Count", dims: api, stat: "Sum" }, { id: "e5", ns: "AWS/ApiGateway", name: "5XXError", dims: api, stat: "Sum" }], 1, 3600);
      const n = sum(m.cnt);
      const e = sum(m.e5);
      if (n >= 20 && e / n >= 0.1) {
        const hour = new Date().toISOString().slice(0, 13);
        if (await markOnce(`spike|${hour}`)) {
          const stored = (await getDoc("healthIncidents", "_doc")) || { incidents: [] };
          stored.incidents = [{ id: `inc${Date.now()}`, title: `App API errors: ${Math.round((e / n) * 100)}% of requests failing`, status: "investigating", startedAt: new Date().toISOString(), note: `${Math.round(e)} of ${Math.round(n)} requests in the last hour returned a server error.` }, ...(stored.incidents || [])].slice(0, 30);
          await putDoc("healthIncidents", "_doc", stored);
          await notify("service.down", stored.incidents[0].title, "health");
        }
      }
    }
  } catch (err) {
    console.error("spike check", err.name);
  }

  // 7. Daily digest around 8am Eastern.
  const d = new Date();
  if (d.getUTCHours() === 13 && (await markOnce(`digest|${dayKey(d)}`))) {
    const [tickets, requests, approvals, issues] = await Promise.all(["tickets", "requests", "approvals", "issues"].map((cName) => listDocs(cName)));
    const newUsers = customers.filter((u) => Date.parse(createdOf(u) || "") > now - DAY).length;
    const lines = [
      `${tickets.filter((t) => t.status !== "resolved").length} open support tickets`,
      `${approvals.filter((a) => a.status === "pending").length} approvals waiting on you`,
      `${requests.filter((r) => r.status === "pending").length} data requests pending`,
      `${newUsers} new sign-ups in the last 24 hours`,
      `${issues.filter((i) => i.status === "new").length} new app errors`,
    ];
    const nid = `n${Date.now()}${rand()}`;
    await putDoc("notifications", nid, { id: nid, kind: "digest.daily", text: `Daily summary: ${lines[0]}, ${lines[1]}`, at: new Date().toISOString(), read: false, tab: "overview" });
    const settings = await getDoc("alertSettings", "_doc");
    const ev = settings?.events?.["digest.daily"];
    if (!settings || (ev?.on && (ev.channels || []).includes("email"))) for (const to of await ownerEmails(settings)) await sendEmail(to, "Meksova daily summary", `${lines.join("\n")}\n\n${ADMIN_URL}/admin/console`);
  }
  console.log("tick", JSON.stringify(log));
  return log;
}

/* ---------------------------------------------------- crash reports -- */

const sig = (s) => {
  let h = 0;
  for (let i = 0; i < s.length; i += 1) h = (h * 31 + s.charCodeAt(i)) | 0;
  return `i${(h >>> 0).toString(36)}`;
};

// Each report folds into one issue per message+page, so 40 crashes = 1 row.
async function recordError(event, r) {
  const sub = event.requestContext?.authorizer?.claims?.sub || r.userId || "";
  const message = String(r.message || "Unknown error").slice(0, 300);
  const page = String(r.page || "").slice(0, 200);
  const id = sig(`${message}|${page}`);
  const now = new Date();
  const issue = (await getDoc("issues", id)) || { id, title: message.slice(0, 120), source: r.platform === "Android app" ? "app" : "frontend", platform: r.platform || "Web", area: page, feature: null, message, stack: String(r.stack || "").slice(0, 3000), page, release: r.release || "", firstSeen: now.toISOString(), count: 0, users: 0, userIds: [], status: "new", assignee: "", priority: "normal", notes: [], trend: Array(14).fill(0), trendDay: now.toISOString().slice(0, 10) };
  // Roll the 14-day trend forward to today.
  const shift = Math.max(0, Math.round((Date.parse(now.toISOString().slice(0, 10)) - Date.parse(issue.trendDay)) / 86400000));
  if (shift) issue.trend = [...issue.trend.slice(Math.min(14, shift)), ...Array(Math.min(14, shift)).fill(0)];
  issue.trendDay = now.toISOString().slice(0, 10);
  issue.trend[13] += 1;
  issue.count += 1;
  issue.lastSeen = now.toISOString();
  if (sub && !issue.userIds.includes(sub) && issue.userIds.length < 500) issue.userIds.push(sub);
  issue.users = Math.max(1, issue.userIds.length);
  if (issue.status === "fixed") issue.status = "new"; // it came back
  await putDoc("issues", id, issue);
}

/* --------------------------------------------- side effects of saves -- */

// What really happens when the console saves certain records.
async function beforeSave(c, name, doc, prev) {
  if (name === "promos" && E.STRIPE_KEY) {
    if (!prev) {
      if (!/^[A-Z0-9]{4,20}$/.test(String(doc.code || ""))) throw new HttpError(400, "Codes are 4–20 letters and numbers");
      if (await findPromo(doc.code)) throw new HttpError(409, `${doc.code} already exists`);
      return { ...doc, ...(await createStripePromo(c, doc)), used: 0 };
    }
    const keep = { code: prev.code, kind: prev.kind, value: prev.value, duration: prev.duration, maxUses: prev.maxUses, expiresAt: prev.expiresAt, stripeCouponId: prev.stripeCouponId, stripePromoId: prev.stripePromoId };
    if (prev.stripePromoId && !!doc.active !== !!prev.active) await stripe("POST", `promotion_codes/${prev.stripePromoId}`, { active: !!doc.active });
    return { ...doc, ...keep };
  }
  if (name === "requests" && doc.type === "delete") {
    if (doc.status === "completed" && prev?.status === "pending") {
      if (!(await staffMayPublish(c, "request.delete"))) deny("Deleting an account needs the owner's approval");
      const u = await getUser(doc.userId);
      if (!u) return { ...doc, status: "completed", note: "No account found — nothing to delete" };
      return scheduleDeletion(u, c.email, doc.reason, doc.id);
    }
    if (doc.status === "restored" && prev?.status === "scheduled") return restoreAccount(prev, c.email);
  }
  if (name === "tickets" && prev) {
    // Staff replies (not internal notes) are emailed to the customer.
    const before = (prev.messages || []).length;
    const msgs = (doc.messages || []).map((m, i) => ({ ...m }));
    for (let i = before; i < msgs.length; i += 1) {
      const m = msgs[i];
      if (m.from !== "staff" || m.internal || !doc.email) continue;
      const r = await sendEmail(doc.email, `Re: ${doc.subject}`, `${m.text}\n\n— Meksova Support\n\nReply to this email, or open Help in Meksova: ${APP_URL}/customer/help`);
      m.emailed = r.ok;
      if (!r.ok) m.emailError = r.why;
    }
    return { ...doc, messages: msgs };
  }
  return doc;
}

async function afterSave(c, name, doc, prev) {
  if (name === "approvals" && doc.status === "pending" && !prev) await notify("approval.waiting", `${c.email} asks: ${doc.summary || doc.kind}`, "approvals");
  if (name === "tickets" && !prev && doc.priority === "urgent") await notify("ticket.urgent", `Urgent ticket: “${doc.subject}”`, "support");
}

/* ------------------------------------------------------------ router -- */

const json = (event) => {
  try {
    return event.body ? JSON.parse(event.isBase64Encoded ? Buffer.from(event.body, "base64").toString() : event.body) : {};
  } catch (e) {
    throw new HttpError(400, "Body must be JSON");
  }
};

async function route(event) {
  const method = event.httpMethod;
  if (method === "OPTIONS") return reply(204);
  const path = event.path.replace(/^.*?\/(SiteConfig|AdminData|AdminStaff|AdminMessages|AdminAudit)/, "$1");
  const [root, ...rest] = path.split("/").filter(Boolean);
  const q = event.queryStringParameters || {};

  /* ---- SiteConfig ---- */
  if (root === "SiteConfig") {
    if (method === "GET") return reply(200, (await getDoc("config", "site")) || {});
    if (method === "PUT") {
      const c = await caller(event);
      if (!c.can("site.manage", "policies.publish")) deny();
      if (!(await staffMayPublish(c, "site.publish"))) deny("Publishing needs the owner's approval");
      const body = json(event);
      await putDoc("config", "site", { ...body, updatedAt: new Date().toISOString(), updatedBy: c.email });
      return reply(200, { ok: true });
    }
  }

  const c = await caller(event);

  /* ---- Crash reports: any signed-in user may append ---- */
  if (root === "AdminData" && rest[0] === "errors" && method === "POST") {
    await recordError(event, json(event));
    return reply(202, { ok: true });
  }

  /* ---- Customer-facing: delete my account, contact support, "I was here" ---- */
  if (root === "AdminData" && rest[0] === "me") return customerRoute(c, method, rest[1], method === "GET" ? {} : json(event));

  requireConsole(c);

  /* ---- AdminAudit ---- */
  if (root === "AdminAudit") {
    if (method === "GET") {
      if (!c.can("activity.view")) deny();
      return reply(200, { entries: await listDocs("audit", { newestFirst: true, limit: 500 }) });
    }
    if (method === "POST") {
      const b = json(event);
      await audit(c, String(b.action || "").slice(0, 60), String(b.target || "").slice(0, 200), String(b.detail || "").slice(0, 300));
      return reply(201, { ok: true });
    }
  }

  /* ---- AdminMessages ---- */
  if (root === "AdminMessages") {
    if (!c.can("messages.send")) deny();
    if (method === "GET") return reply(200, { messages: await listDocs("messages", { newestFirst: true, limit: 200 }) });
    if (method === "POST") return reply(201, await sendBroadcast(c, json(event)));
  }

  /* ---- AdminStaff (owner only) ---- */
  if (root === "AdminStaff") {
    if (!c.isOwner) deny("Only the owner manages staff");
    const id = rest[0];
    if (method === "GET") return reply(200, { staff: await listStaffMembers() });
    if (method === "POST") return reply(201, await inviteStaff(c, json(event)));
    if (!id) throw new HttpError(400, "Staff id missing");
    const u = await getUser(id);
    if (!u || Number(u.role) !== 3) throw new HttpError(404, "No such staff member");
    if (method === "PUT") {
      const b = json(event);
      const patch = {};
      if (Array.isArray(b.perms)) patch.staffPermissions = b.perms;
      if (typeof b.name === "string") patch.name = b.name;
      if (typeof b.requireMfa === "boolean") patch.requireMfa = b.requireMfa;
      if (b.status === "disabled" || b.status === "active") patch.disabled = b.status === "disabled";
      if (Object.keys(patch).length) {
        const names = {};
        const values = {};
        const sets = Object.keys(patch).map((k, i) => {
          names[`#f${i}`] = k;
          values[`:v${i}`] = patch[k];
          return `#f${i} = :v${i}`;
        });
        await ddb.send(new UpdateCommand({ TableName: USERS, Key: { [USERS_KEY]: id }, UpdateExpression: `SET ${sets.join(", ")}`, ExpressionAttributeNames: names, ExpressionAttributeValues: values }));
      }
      const username = await cognitoUsername(u.email);
      if (username && "disabled" in patch) await cognito.send(new (patch.disabled ? AdminDisableUserCommand : AdminEnableUserCommand)({ UserPoolId: E.POOL_ID, Username: username }));
      if (b.resendInvite && username) await cognito.send(new AdminCreateUserCommand({ UserPoolId: E.POOL_ID, Username: username, MessageAction: "RESEND", DesiredDeliveryMediums: ["EMAIL"] }));
      await audit(c, b.resendInvite ? "staff.resendInvite" : "status" in b ? (b.status === "disabled" ? "staff.disable" : "staff.enable") : "staff.update", u.email);
      return reply(200, { ok: true });
    }
    if (method === "DELETE") {
      const username = await cognitoUsername(u.email);
      if (username) await cognito.send(new AdminDeleteUserCommand({ UserPoolId: E.POOL_ID, Username: username }));
      await ddb.send(new DeleteCommand({ TableName: USERS, Key: { [USERS_KEY]: id } }));
      await audit(c, "staff.remove", u.email);
      return reply(200, { ok: true });
    }
  }

  /* ---- AdminData ---- */
  if (root === "AdminData") {
    const [name, id] = rest;

    if (name === "users") {
      if (method === "GET" && !id) {
        if (!c.can("users.view", "overview.view", "messages.send", "data.restore", "revenue.view")) deny();
        return reply(200, { items: await listUsers() });
      }
      if (method === "PUT" && id) {
        await updateUser(c, id, json(event));
        return reply(200, { ok: true });
      }
    }

    if (name === "subscriptions" && method === "GET") {
      if (!c.can("users.view", "overview.view", "revenue.view")) deny();
      if (billingConnected()) return reply(200, { items: await liveSubscriptions() });
      if (!E.SUBS_TABLE) return reply(200, { items: [] });
      return reply(200, { items: await scanAll({ TableName: E.SUBS_TABLE }) });
    }

    if (name === "invoices" && method === "GET") {
      if (!c.can("users.view", "billing.manage")) deny();
      if (!billingConnected()) throw new HttpError(404, "invoices aren't connected yet");
      if (!q.userId) throw new HttpError(400, "userId is required");
      return reply(200, { items: await invoicesFor(q.userId) });
    }
    if (name === "billing" && method === "POST") {
      if (!billingConnected()) throw new HttpError(404, "billing isn't connected yet");
      return reply(200, await billingAction(c, json(event)));
    }
    if (name === "revenue" && method === "GET") {
      if (!c.can("revenue.view")) deny();
      return reply(200, await revenue());
    }
    if (name === "usage" && method === "GET") {
      if (!c.can("usage.view")) deny();
      return reply(200, await usage());
    }
    if (name === "health") {
      if (!c.can("health.view")) deny();
      if (method === "GET") return reply(200, await health());
      if (method === "PUT") {
        const b = json(event);
        await putDoc("healthIncidents", "_doc", { incidents: Array.isArray(b.incidents) ? b.incidents.slice(0, 30) : [] });
        return reply(200, { ok: true });
      }
    }

    if (name === "transactions") {
      if (method === "GET") {
        if (!c.can("users.view", "data.restore", "requests.handle", "users.export")) deny();
        if (!q.userId) throw new HttpError(400, "userId is required");
        return reply(200, { items: await transactionsFor(q.userId) });
      }
      if (method === "POST") {
        // Restoring a customer's deleted transactions.
        if (!c.can("data.restore")) deny();
        const b = json(event);
        if (!b.userId) throw new HttpError(400, "userId is required");
        const item = { ...b, id: b.id || `${Date.now()}${Math.random().toString(36).slice(2, 8)}`, restoredBy: c.email };
        await ddb.send(new PutCommand({ TableName: E.TX_TABLE, Item: item }));
        return reply(201, { id: item.id });
      }
    }

    if (["invoices", "billing", "revenue", "usage", "health"].includes(name)) throw new HttpError(405, "Not allowed");

    const rules = COLLECTIONS[name];
    if (!rules) throw new HttpError(404, `Unknown collection ${name}`);
    const [readPerms, writePerms] = rules;

    if (method === "GET") {
      if (name === "alertSettings" ? !c.isOwner : !canAny(c, readPerms)) deny();
      if (OBJECT_DOCS.has(name)) return reply(200, (await getDoc(name, "_doc")) || null);
      const items = await listDocs(name, { newestFirst: true });
      return reply(200, { items: name === "promos" ? await withStripeCounts(items) : items });
    }

    if (method === "PUT" || method === "POST") {
      const b = json(event);
      if (!canAny(c, writePerms)) {
        // Staff may file an approval request, and mark their own alerts read.
        if (!(name === "approvals" && b.status === "pending")) deny();
      }
      if (name === "approvals" && b.status !== "pending" && !c.isOwner) deny("Only the owner decides approvals");
      if (name === "siteContent" && !(await staffMayPublish(c, "site.publish"))) deny("Publishing needs the owner's approval");
      if (OBJECT_DOCS.has(name)) {
        await putDoc(name, "_doc", b);
      } else {
        const docId = id || b.id;
        if (!docId) throw new HttpError(400, "id is required");
        const prev = await getDoc(name, docId);
        const doc = await beforeSave(c, name, { ...b, id: docId }, prev);
        await putDoc(name, docId, doc);
        await afterSave(c, name, doc, prev);
        return reply(200, { ok: true, item: doc });
      }
      return reply(200, { ok: true });
    }

    if (method === "DELETE" && id) {
      if (!canAny(c, writePerms)) deny();
      if (name === "promos") {
        const p = await getDoc("promos", id);
        if (p?.stripePromoId && E.STRIPE_KEY) await stripe("POST", `promotion_codes/${p.stripePromoId}`, { active: false });
      }
      await delDoc(name, id);
      return reply(200, { ok: true });
    }
  }

  throw new HttpError(404, "Not found");
}

export const handler = async (event) => {
  if (event?.job === "tick") return runTick();
  try {
    return await route(event);
  } catch (e) {
    if (e instanceof HttpError) return reply(e.status, { message: e.message });
    console.error(e);
    return reply(500, { message: "Something went wrong on our side" });
  }
};
LAMBDA_EOF
rm -f fn.zip && zip -q fn.zip index.mjs
ENVVARS=$(python3 -c "import json,sys; k=['ADMIN_TABLE','USERS_TABLE','USERS_KEY','TX_TABLE','TX_USER_INDEX','SUBS_TABLE','POOL_ID','SES_FROM','ENV_NAME','API_NAME','PURGE_TABLES','STRIPE_KEY','PAYPAL_CLIENT_ID','PAYPAL_SECRET','PAYPAL_MODE']; print(json.dumps({'Variables':{a:b for a,b in zip(k,sys.argv[1:]) if b}}))" \
  "$ADMIN_TABLE" "$USERS_TABLE" "$USERS_KEY" "$TX_TABLE" "$TX_USER_INDEX" "$SUBS_TABLE" "$POOL_ID" "$SES_FROM" "$ENV_NAME" "$API_NAME" "$PURGE_TABLES" "$STRIPE_KEY" "$PAYPAL_CLIENT_ID" "$PAYPAL_SECRET" "$PAYPAL_MODE")
if aws lambda get-function --function-name "$FN" >/dev/null 2>&1; then
  aws lambda update-function-code --function-name "$FN" --zip-file fileb://fn.zip >/dev/null
  aws lambda wait function-updated --function-name "$FN"
  aws lambda update-function-configuration --function-name "$FN" --environment "$ENVVARS" --timeout 120 --memory-size 512 >/dev/null
  aws lambda wait function-updated --function-name "$FN"
  echo "updated"
else
  aws lambda create-function --function-name "$FN" --runtime nodejs20.x --handler index.handler \
    --role "arn:aws:iam::${ACCOUNT}:role/${ROLE}" --zip-file fileb://fn.zip --timeout 120 --memory-size 512 \
    --environment "$ENVVARS" >/dev/null
  aws lambda wait function-active --function-name "$FN"
  echo "created"
fi
aws lambda add-permission --function-name "$FN" --statement-id apigw-admin \
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:${REGION}:${ACCOUNT}:${API_ID}/*/*/MesobFinancialSystem/*" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
say "5/10 API routes"
RESOURCES=$(aws apigateway get-resources --rest-api-id "$API_ID" --limit 500 --output json)
rid() { echo "$RESOURCES" | python3 -c "import json,sys; d=json.load(sys.stdin); print(next((i['id'] for i in d['items'] if i['path']==sys.argv[1]),''))" "$1"; }
ensure() { # parent-id path-part full-path
  local id; id=$(rid "$3")
  if [ -z "$id" ]; then
    id=$(aws apigateway create-resource --rest-api-id "$API_ID" --parent-id "$1" --path-part "$2" --query id --output text)
    RESOURCES=$(aws apigateway get-resources --rest-api-id "$API_ID" --limit 500 --output json)
  fi
  echo "$id"
}
URI="arn:aws:apigateway:${REGION}:lambda:path/2015-03-31/functions/arn:aws:lambda:${REGION}:${ACCOUNT}:function:mesob-admin-\${stageVariables.adminEnv}/invocations"
method() { # resource-id http-method auth(COGNITO|NONE)
  aws apigateway delete-method --rest-api-id "$API_ID" --resource-id "$1" --http-method "$2" >/dev/null 2>&1 || true
  if [ "$3" = "COGNITO" ]; then
    aws apigateway put-method --rest-api-id "$API_ID" --resource-id "$1" --http-method "$2" --authorization-type COGNITO_USER_POOLS --authorizer-id "$AUTHORIZER_ID" >/dev/null
  else
    aws apigateway put-method --rest-api-id "$API_ID" --resource-id "$1" --http-method "$2" --authorization-type NONE >/dev/null
  fi
  aws apigateway put-integration --rest-api-id "$API_ID" --resource-id "$1" --http-method "$2" --type AWS_PROXY --integration-http-method POST --uri "$URI" >/dev/null
}
ROOT=$(rid "/MesobFinancialSystem")
[ -z "$ROOT" ] && { echo "Couldn't find /MesobFinancialSystem in API ${API_ID}"; exit 1; }

R=$(ensure "$ROOT" SiteConfig /MesobFinancialSystem/SiteConfig)
method "$R" GET NONE; method "$R" PUT COGNITO; method "$R" OPTIONS NONE
for NAME in AdminData AdminStaff; do
  R=$(ensure "$ROOT" "$NAME" "/MesobFinancialSystem/${NAME}")
  method "$R" ANY COGNITO; method "$R" OPTIONS NONE
  P=$(ensure "$R" "{proxy+}" "/MesobFinancialSystem/${NAME}/{proxy+}")
  method "$P" ANY COGNITO; method "$P" OPTIONS NONE
done
for NAME in AdminMessages AdminAudit; do
  R=$(ensure "$ROOT" "$NAME" "/MesobFinancialSystem/${NAME}")
  method "$R" ANY COGNITO; method "$R" OPTIONS NONE
done
echo "routes: SiteConfig, AdminData/*, AdminStaff/*, AdminMessages, AdminAudit"

# ---------------------------------------------------------------------------
say "6/10 Deploying to the ${ENV_NAME} stage only"
# Route definitions are shared by both stages; each stage's adminEnv variable
# decides which Lambda (mesob-admin-staging / -production) answers it.
aws apigateway update-stage --rest-api-id "$API_ID" --stage-name "$ENV_NAME" \
  --patch-operations op=replace,path=/variables/adminEnv,value="$ENV_NAME" >/dev/null
DEP=$(aws apigateway create-deployment --rest-api-id "$API_ID" --stage-name "$ENV_NAME" --description "owner console admin routes" --query id --output text)
echo "deployment ${DEP}"

# ---------------------------------------------------------------------------
say "7/10 Email from ${SES_FROM}"
# One sending identity for the whole domain (shared by staging and production).
# DKIM records go into Route 53; the domain's mail (Microsoft 365) is not touched.
if ! aws sesv2 get-email-identity --email-identity "$MAIL_DOMAIN" >/dev/null 2>&1; then
  aws sesv2 create-email-identity --email-identity "$MAIL_DOMAIN" >/dev/null
  echo "created sending identity for ${MAIL_DOMAIN}"
fi
TOKENS=$(aws sesv2 get-email-identity --email-identity "$MAIL_DOMAIN" --query 'DkimAttributes.Tokens' --output text)
CHANGES=$(python3 -c "
import json,sys
print(json.dumps({'Changes':[{'Action':'UPSERT','ResourceRecordSet':{'Name':f'{t}._domainkey.{sys.argv[1]}','Type':'CNAME','TTL':1800,'ResourceRecords':[{'Value':f'{t}.dkim.amazonses.com'}]}} for t in sys.argv[2].split()]}))" "$MAIL_DOMAIN" "$TOKENS")
if aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "$CHANGES" >/dev/null 2>&1; then
  echo "DKIM records in place: $(aws sesv2 get-email-identity --email-identity "$MAIL_DOMAIN" --query 'DkimAttributes.Status' --output text) (becomes SUCCESS within ~1 hour)"
else
  echo "DNS NOT CHANGED — this AWS login isn't allowed to edit Route 53. Emails wait until these 3 CNAME records exist:"
  for t in $TOKENS; do echo "  ${t}._domainkey.${MAIL_DOMAIN}  CNAME  ${t}.dkim.amazonses.com"; done
  echo "(Everything else keeps going.)"
fi
if [ "$(aws sesv2 get-account --query ProductionAccessEnabled --output text)" = "True" ]; then
  echo "Sending to any customer: yes"
else
  echo "Sending to any customer: NOT YET — AWS starts new accounts in a test mode that only emails verified addresses."
  echo "Ask Claude for the one command that requests full sending access."
  if [ -n "$OWNER_EMAIL" ] && ! aws sesv2 get-email-identity --email-identity "$OWNER_EMAIL" >/dev/null 2>&1; then
    aws sesv2 create-email-identity --email-identity "$OWNER_EMAIL" >/dev/null
    echo "Sent a verification email to ${OWNER_EMAIL} — click the link in it so alerts reach you meanwhile."
  fi
fi

# ---------------------------------------------------------------------------
say "8/10 Scheduler (every 15 minutes)"
RULE="mesob-admin-tick-${ENV_NAME}"
RULE_ARN=$(aws events put-rule --name "$RULE" --schedule-expression "rate(15 minutes)" --state ENABLED --description "Owner console: scheduled messages, automations, rules, account purges, alerts" --query RuleArn --output text)
aws lambda add-permission --function-name "$FN" --statement-id "events-tick" --action lambda:InvokeFunction --principal events.amazonaws.com --source-arn "$RULE_ARN" >/dev/null 2>&1 || true
aws events put-targets --rule "$RULE" --targets "[{\"Id\":\"admin\",\"Arn\":\"arn:aws:lambda:${REGION}:${ACCOUNT}:function:${FN}\",\"Input\":\"{\\\"job\\\":\\\"tick\\\"}\"}]" >/dev/null
aws lambda invoke --function-name "$FN" --cli-binary-format raw-in-base64-out --payload '{"job":"tick"}' /tmp/tick.json >/dev/null && echo "first run: $(cat /tmp/tick.json)"

# ---------------------------------------------------------------------------
say "9/10 Smoke test"
BASE="https://${API_ID}.execute-api.${REGION}.amazonaws.com/${ENV_NAME}/MesobFinancialSystem"
# A new deployment answers 403 for a short while before the routes go live.
for i in $(seq 1 12); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' "$BASE/SiteConfig")" = "200" ] && break
  sleep 5
done
echo -n "GET  /SiteConfig (public, expect 200):        "; curl -s -o /dev/null -w '%{http_code}\n' "$BASE/SiteConfig"
echo -n "GET  /AdminData/users without login (expect 401): "; curl -s -o /dev/null -w '%{http_code}\n' "$BASE/AdminData/users"
echo -n "OPTIONS /AdminData/users (CORS, expect 204):   "; curl -s -o /dev/null -w '%{http_code}\n' -X OPTIONS "$BASE/AdminData/users"

# ---------------------------------------------------------------------------
say "10/10 Your account"
if [ -n "$OWNER_EMAIL" ]; then
  aws dynamodb scan --table-name "$USERS_TABLE" --filter-expression "email = :e" \
    --expression-attribute-values "{\":e\":{\"S\":\"${OWNER_EMAIL}\"}}" \
    --projection-expression "#k, email, #r" --expression-attribute-names "{\"#k\":\"${USERS_KEY}\",\"#r\":\"role\"}" \
    --query 'Items[0]' --output json
  echo "The console needs role = 0 on this record. If it isn't 0, tell Claude before changing it."
else
  echo "(Pass your login email as the first argument to see your account's role.)"
fi

say "Done — paste everything above back to Claude."
