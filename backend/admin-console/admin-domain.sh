#!/usr/bin/env bash
# Puts the owner console on its own addresses:
#   admin-staging.meksova.com  -> serves the staging app  (staging.meksova.com)
#   admin.meksova.com          -> serves the live app     (app.meksova.com)
#
# Run in AWS CloudShell (us-east-1):  bash admin-domain.sh
#
# What it does, safe to re-run:
#   1. one HTTPS certificate for both names, validated through Route 53
#   2. two CloudFront sites that pass requests through to the existing app
#      sites (no change to the existing sites, buckets or deploy pipeline)
#   3. the two DNS records in Route 53
#   4. lets Google/Apple sign-in return to each admin address: ADDS one return
#      address to the matching Cognito app client and keeps every other setting
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1
say() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }

ZONE_NAME="meksova.com"
SITES=("admin-staging.meksova.com staging.meksova.com us-east-1_LLKrPQAEc 2i6coavlspj05qk9v92914romf"
       "admin.meksova.com app.meksova.com us-east-1_avAIOjCOE 6iejj0l52i4qihmmojh88kmvie")
CACHING_DISABLED="4135ea2d-6df8-44a3-9df3-4b5a84be39ad"   # AWS managed cache policy
CLOUDFRONT_ZONE="Z2FDTNDATAQYW2"                           # fixed zone id for CloudFront aliases

ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name "$ZONE_NAME" \
  --query "HostedZones[?Name=='${ZONE_NAME}.'].Id | [0]" --output text | sed 's#/hostedzone/##')
[ -z "$ZONE_ID" ] || [ "$ZONE_ID" = "None" ] && { echo "No Route 53 zone for ${ZONE_NAME}"; exit 1; }
echo "Route 53 zone: $ZONE_ID"

# ---------------------------------------------------------------------------
say "1/4 Certificate for admin.meksova.com + admin-staging.meksova.com"
CERT_ARN=$(aws acm list-certificates --certificate-statuses ISSUED PENDING_VALIDATION \
  --query "CertificateSummaryList[?DomainName=='admin.meksova.com'].CertificateArn | [0]" --output text)
if [ -z "$CERT_ARN" ] || [ "$CERT_ARN" = "None" ]; then
  CERT_ARN=$(aws acm request-certificate --domain-name admin.meksova.com \
    --subject-alternative-names admin-staging.meksova.com --validation-method DNS \
    --idempotency-token meksovaadmin --query CertificateArn --output text)
  echo "requested $CERT_ARN"
fi
# The validation records can take a few seconds to appear.
for i in $(seq 1 20); do
  N=$(aws acm describe-certificate --certificate-arn "$CERT_ARN" \
    --query "length(Certificate.DomainValidationOptions[?ResourceRecord])" --output text)
  [ "$N" = "2" ] && break
  sleep 3
done
aws acm describe-certificate --certificate-arn "$CERT_ARN" \
  --query "Certificate.DomainValidationOptions[].ResourceRecord" --output json | python3 -c "
import json,sys
recs={(r['Name'],r['Value']) for r in json.load(sys.stdin) if r}
print(json.dumps({'Changes':[{'Action':'UPSERT','ResourceRecordSet':{'Name':n,'Type':'CNAME','TTL':300,'ResourceRecords':[{'Value':v}]}} for n,v in recs]}))" > /tmp/cert-dns.json
aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch file:///tmp/cert-dns.json >/dev/null
echo "validation records added — waiting for AWS to confirm (usually 2–10 minutes)…"
aws acm wait certificate-validated --certificate-arn "$CERT_ARN"
echo "certificate issued"

# ---------------------------------------------------------------------------
say "2/4 CloudFront sites"
declare -A DIST_DOMAIN
for S in "${SITES[@]}"; do
  read -r HOST ORIGIN POOL CLIENT <<<"$S"
  ID=$(aws cloudfront list-distributions --output json | python3 -c "
import json,sys
d=json.load(sys.stdin).get('DistributionList',{}).get('Items',[]) or []
print(next((x['Id'] for x in d if '$HOST' in (x.get('Aliases',{}).get('Items') or [])),''))")
  if [ -z "$ID" ]; then
    python3 - "$HOST" "$ORIGIN" "$CERT_ARN" "$CACHING_DISABLED" > /tmp/dist.json <<'PY'
import json, sys, time
host, origin, cert, cache = sys.argv[1:]
print(json.dumps({
  "CallerReference": f"meksova-{host}-{int(time.time())}",
  "Comment": f"Meksova owner console ({host} -> {origin})",
  "Enabled": True,
  "Aliases": {"Quantity": 1, "Items": [host]},
  "Origins": {"Quantity": 1, "Items": [{
    "Id": "app", "DomainName": origin,
    "CustomOriginConfig": {"HTTPPort": 80, "HTTPSPort": 443, "OriginProtocolPolicy": "https-only",
      "OriginSslProtocols": {"Quantity": 1, "Items": ["TLSv1.2"]},
      "OriginReadTimeout": 30, "OriginKeepaliveTimeout": 5}}]},
  "DefaultCacheBehavior": {
    "TargetOriginId": "app", "ViewerProtocolPolicy": "redirect-to-https", "Compress": True,
    "AllowedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"],
      "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}},
    "CachePolicyId": cache},
  "ViewerCertificate": {"ACMCertificateArn": cert, "SSLSupportMethod": "sni-only",
    "MinimumProtocolVersion": "TLSv1.2_2021"},
  "HttpVersion": "http2and3",
  "PriceClass": "PriceClass_100"}))
PY
    ID=$(aws cloudfront create-distribution --distribution-config file:///tmp/dist.json --query Distribution.Id --output text)
    echo "$HOST: created site $ID"
  else
    echo "$HOST: site already exists ($ID)"
  fi
  DIST_DOMAIN[$HOST]=$(aws cloudfront get-distribution --id "$ID" --query Distribution.DomainName --output text)
done

# ---------------------------------------------------------------------------
say "3/4 DNS records"
for S in "${SITES[@]}"; do
  read -r HOST ORIGIN POOL CLIENT <<<"$S"
  python3 - "$HOST" "${DIST_DOMAIN[$HOST]}" "$CLOUDFRONT_ZONE" > /tmp/alias.json <<'PY'
import json, sys
host, target, zone = sys.argv[1:]
print(json.dumps({"Changes": [{"Action": "UPSERT", "ResourceRecordSet": {"Name": host, "Type": t,
  "AliasTarget": {"HostedZoneId": zone, "DNSName": target, "EvaluateTargetHealth": False}}} for t in ("A", "AAAA")]}))
PY
  aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch file:///tmp/alias.json >/dev/null
  echo "$HOST -> ${DIST_DOMAIN[$HOST]}"
done

# ---------------------------------------------------------------------------
say "4/4 Sign-in return addresses (Cognito)"
aws cognito-idp update-user-pool-client --generate-cli-skeleton input > /tmp/cognito-skeleton.json
for S in "${SITES[@]}"; do
  read -r HOST ORIGIN POOL CLIENT <<<"$S"
  aws cognito-idp describe-user-pool-client --user-pool-id "$POOL" --client-id "$CLIENT" --output json > /tmp/client.json
  # Re-send every current setting (update replaces the whole client), adding only our two addresses.
  CHANGED=$(python3 - "$HOST" <<'PY'
import json, sys
host = sys.argv[1]
allowed = set(json.load(open("/tmp/cognito-skeleton.json")))
cur = json.load(open("/tmp/client.json"))["UserPoolClient"]
new = {k: v for k, v in cur.items() if k in allowed}
cb, lo = list(new.get("CallbackURLs") or []), list(new.get("LogoutURLs") or [])
add_cb, add_lo = f"https://{host}/oauth-redirect", f"https://{host}"
changed = add_cb not in cb or add_lo not in lo
if add_cb not in cb: cb.append(add_cb)
if add_lo not in lo: lo.append(add_lo)
new["CallbackURLs"], new["LogoutURLs"] = cb, lo
json.dump(new, open("/tmp/client-update.json", "w"))
print("yes" if changed else "no")
PY
)
  echo "$HOST  (client $CLIENT)"
  echo "  return addresses now:   $(python3 -c "import json;print(', '.join(json.load(open('/tmp/client.json'))['UserPoolClient'].get('CallbackURLs') or []))")"
  if [ "$CHANGED" = "no" ]; then echo "  already allowed — nothing to change"; continue; fi
  echo "  adding:                 https://${HOST}/oauth-redirect  (sign-out: https://${HOST})"
  if [ "$HOST" = "admin.meksova.com" ]; then
    read -r -p "  This changes the LIVE sign-in client. Type production to continue: " OK
    [ "$OK" = "production" ] || { echo "  skipped — production sign-in client unchanged"; continue; }
  fi
  aws cognito-idp update-user-pool-client --cli-input-json file:///tmp/client-update.json >/dev/null
  echo "  done"
done

# ---------------------------------------------------------------------------
say "Check (new CloudFront sites take 5–15 minutes to come online)"
for S in "${SITES[@]}"; do
  read -r HOST ORIGIN POOL CLIENT <<<"$S"
  echo -n "https://$HOST/login : "
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 15 "https://$HOST/login" || echo "not reachable yet"
done
say "Done — paste everything above back to Claude."
