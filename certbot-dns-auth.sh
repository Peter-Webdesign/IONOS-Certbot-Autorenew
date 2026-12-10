#!/bin/sh
#
# Certbot manual-auth-hook für die DNS-01-Challenge.
# Legt den TXT-Record _acme-challenge.<domain> beim konfigurierten DNS-Anbieter an.
#
# Unterstützte Anbieter (DNS_PROVIDER):
#   ionos       IONOS Hosting DNS API   – Key unter /root/.secrets/ionos/apikey
#   cloudflare  Cloudflare API v4       – Token unter /root/.secrets/cloudflare/apitoken
#
# Der Anbieter kommt aus der Umgebungsvariable DNS_PROVIDER oder aus der
# Config-Datei (Standard: /etc/certbot-dns/provider.conf). Ohne Angabe: ionos.
#
# Kein Cleanup-Hook nötig: Vor dem Anlegen werden alte TXT-Records bis auf den
# neuesten gelöscht. So bleiben bei Domain + Wildcard (zwei Challenges auf
# denselben Namen) beide Werte gleichzeitig bestehen.

CONFIG_FILE="${CERTBOT_DNS_CONFIG:-/etc/certbot-dns/provider.conf}"
LOGFILE="${CERTBOT_DNS_LOG:-/var/log/certbot-dns.log}"

# Config laden (darf DNS_PROVIDER, PROPAGATION_SECONDS, Key-Pfade setzen).
# Bereits gesetzte Umgebungsvariablen haben Vorrang.
ENV_PROVIDER="$DNS_PROVIDER"
ENV_PROPAGATION="$PROPAGATION_SECONDS"
if [ -r "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi
[ -n "$ENV_PROVIDER" ] && DNS_PROVIDER="$ENV_PROVIDER"
[ -n "$ENV_PROPAGATION" ] && PROPAGATION_SECONDS="$ENV_PROPAGATION"

DNS_PROVIDER=$(echo "${DNS_PROVIDER:-ionos}" | tr '[:upper:]' '[:lower:]')
IONOS_KEY_FILE="${IONOS_KEY_FILE:-/root/.secrets/ionos/apikey}"
CLOUDFLARE_TOKEN_FILE="${CLOUDFLARE_TOKEN_FILE:-/root/.secrets/cloudflare/apitoken}"

log() {
  echo "$1" | tee -a "$LOGFILE"
}

fail() {
  log "ERROR: $1"
  log "AUTH HOOK ABORTED $(date -Is)"
  log ""
  exit 1
}

log "=============================================="
log "AUTH HOOK START $(date -Is)"
log "DNS_PROVIDER=$DNS_PROVIDER"
log "CERTBOT_DOMAIN=$CERTBOT_DOMAIN"
log "CERTBOT_VALIDATION=$CERTBOT_VALIDATION"
log "CERTBOT_REMAINING_CHALLENGES=${CERTBOT_REMAINING_CHALLENGES:-?}"

if [ -z "$CERTBOT_DOMAIN" ] || [ -z "$CERTBOT_VALIDATION" ]; then
  fail "Hook not called by certbot"
fi

command -v jq >/dev/null 2>&1 || fail "jq is not installed"
command -v curl >/dev/null 2>&1 || fail "curl is not installed"

RECORD_NAME="_acme-challenge.$CERTBOT_DOMAIN"
log "RECORD_NAME=$RECORD_NAME"

# Kandidaten für den Zonennamen, längster zuerst, mindestens zwei Labels:
# a.b.example.de -> a.b.example.de, b.example.de, example.de
zone_candidates() {
  NAME="$1"
  while :; do
    echo "$NAME"
    REST="${NAME#*.}"
    case "$REST" in
      *.*) NAME="$REST" ;;
      *) break ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# IONOS
# ---------------------------------------------------------------------------
ionos_run() {
  API_URL="https://api.hosting.ionos.com/dns/v1"
  [ -r "$IONOS_KEY_FILE" ] || fail "IONOS API key file not readable: $IONOS_KEY_FILE"
  API_KEY="$(cat "$IONOS_KEY_FILE")"

  ZONES_JSON=$(curl -s -H "X-API-Key: $API_KEY" "$API_URL/zones")
  log "ZONES RESPONSE:"
  log "$ZONES_JSON"

  ZONE_ID=""
  for CANDIDATE in $(zone_candidates "$CERTBOT_DOMAIN"); do
    ZONE_ID=$(echo "$ZONES_JSON" | jq -r --arg n "$CANDIDATE" '.[]? | select(.name==$n) | .id')
    if [ -n "$ZONE_ID" ] && [ "$ZONE_ID" != "null" ]; then
      log "ZONE_NAME=$CANDIDATE"
      break
    fi
    ZONE_ID=""
  done
  [ -n "$ZONE_ID" ] || fail "Zone not found at IONOS"

  ZONE_DETAIL_JSON=$(curl -s \
    -H "X-API-Key: $API_KEY" \
    "$API_URL/zones/$ZONE_ID?recordName=$RECORD_NAME&recordType=TXT")
  log "ZONE DETAIL RESPONSE:"
  log "$ZONE_DETAIL_JSON"

  RECORD_IDS=$(echo "$ZONE_DETAIL_JSON" | jq -r '.records[]? | "\(.id) \(.changeDate)"')
  RECORD_COUNT=$(echo "$RECORD_IDS" | grep -c .)
  log "Existing TXT record count: $RECORD_COUNT"

  if [ "$RECORD_COUNT" -ge 2 ]; then
    log "More than 1 TXT record exists – pruning old ones"
    echo "$RECORD_IDS" | sort -k2 | head -n -1 | while read -r RECORD_ID CHANGE_DATE; do
      log "Deleting old TXT record id=$RECORD_ID (changeDate=$CHANGE_DATE)"
      DELETE_RESPONSE=$(curl -s -X DELETE \
        -H "X-API-Key: $API_KEY" \
        "$API_URL/zones/$ZONE_ID/records/$RECORD_ID")
      log "DELETE RESPONSE:"
      log "$DELETE_RESPONSE"
    done
  fi

  CREATE_BODY=$(jq -n --arg name "$RECORD_NAME" --arg content "$CERTBOT_VALIDATION" \
    '[{name: $name, type: "TXT", content: $content, ttl: 60, prio: 0, disabled: false}]')
  log "POST REQUEST BODY:"
  log "$CREATE_BODY"

  POST_RESPONSE=$(curl -s -X POST \
    -H "X-API-Key: $API_KEY" \
    -H "Content-Type: application/json" \
    "$API_URL/zones/$ZONE_ID/records" \
    --data "$CREATE_BODY")
  log "POST RESPONSE:"
  log "$POST_RESPONSE"

  echo "$POST_RESPONSE" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1 \
    || fail "IONOS did not confirm the new TXT record"
}

# ---------------------------------------------------------------------------
# Cloudflare
# ---------------------------------------------------------------------------
cf_api() {
  # $1 = Methode, $2 = Pfad, $3 = optionaler JSON-Body
  if [ -n "$3" ]; then
    curl -s -X "$1" \
      -H "Authorization: Bearer $CF_TOKEN" \
      -H "Content-Type: application/json" \
      "https://api.cloudflare.com/client/v4$2" \
      --data "$3"
  else
    curl -s -X "$1" \
      -H "Authorization: Bearer $CF_TOKEN" \
      "https://api.cloudflare.com/client/v4$2"
  fi
}

cloudflare_run() {
  [ -r "$CLOUDFLARE_TOKEN_FILE" ] || fail "Cloudflare API token file not readable: $CLOUDFLARE_TOKEN_FILE"
  CF_TOKEN="$(tr -d ' \r\n' < "$CLOUDFLARE_TOKEN_FILE")"

  ZONE_ID=""
  for CANDIDATE in $(zone_candidates "$CERTBOT_DOMAIN"); do
    ZONES_JSON=$(cf_api GET "/zones?name=$CANDIDATE")
    log "ZONES RESPONSE ($CANDIDATE):"
    log "$ZONES_JSON"
    echo "$ZONES_JSON" | jq -e '.success == true' >/dev/null 2>&1 \
      || fail "Cloudflare API error while looking up zones (token valid? permissions Zone:Read + DNS:Edit?)"
    ZONE_ID=$(echo "$ZONES_JSON" | jq -r '.result[0].id // empty')
    if [ -n "$ZONE_ID" ]; then
      log "ZONE_NAME=$CANDIDATE"
      break
    fi
  done
  [ -n "$ZONE_ID" ] || fail "Zone not found at Cloudflare"

  RECORDS_JSON=$(cf_api GET "/zones/$ZONE_ID/dns_records?type=TXT&name=$RECORD_NAME&per_page=100")
  log "RECORDS RESPONSE:"
  log "$RECORDS_JSON"
  echo "$RECORDS_JSON" | jq -e '.success == true' >/dev/null 2>&1 \
    || fail "Cloudflare API error while listing TXT records"

  RECORD_IDS=$(echo "$RECORDS_JSON" | jq -r '.result[]? | "\(.id) \(.modified_on)"')
  RECORD_COUNT=$(echo "$RECORD_IDS" | grep -c .)
  log "Existing TXT record count: $RECORD_COUNT"

  if [ "$RECORD_COUNT" -ge 2 ]; then
    log "More than 1 TXT record exists – pruning old ones"
    echo "$RECORD_IDS" | sort -k2 | head -n -1 | while read -r RECORD_ID MODIFIED_ON; do
      log "Deleting old TXT record id=$RECORD_ID (modified_on=$MODIFIED_ON)"
      DELETE_RESPONSE=$(cf_api DELETE "/zones/$ZONE_ID/dns_records/$RECORD_ID")
      log "DELETE RESPONSE:"
      log "$DELETE_RESPONSE"
    done
  fi

  CREATE_BODY=$(jq -n --arg name "$RECORD_NAME" --arg content "$CERTBOT_VALIDATION" \
    '{type: "TXT", name: $name, content: $content, ttl: 60, comment: "certbot dns-01 challenge"}')
  log "POST REQUEST BODY:"
  log "$CREATE_BODY"

  POST_RESPONSE=$(cf_api POST "/zones/$ZONE_ID/dns_records" "$CREATE_BODY")
  log "POST RESPONSE:"
  log "$POST_RESPONSE"

  echo "$POST_RESPONSE" | jq -e '.success == true' >/dev/null 2>&1 \
    || fail "Cloudflare did not confirm the new TXT record"
}

# ---------------------------------------------------------------------------

case "$DNS_PROVIDER" in
  ionos)
    ionos_run
    DEFAULT_WAIT=120
    ;;
  cloudflare)
    cloudflare_run
    DEFAULT_WAIT=30
    ;;
  *)
    fail "Unknown DNS_PROVIDER '$DNS_PROVIDER' (allowed: ionos, cloudflare)"
    ;;
esac

WAIT="${PROPAGATION_SECONDS:-$DEFAULT_WAIT}"

# Bei mehreren Challenges (z. B. Domain + Wildcard) reicht es, nach der letzten
# zu warten – certbot prüft erst, wenn alle Hooks durchgelaufen sind.
if [ -n "$CERTBOT_REMAINING_CHALLENGES" ] && [ "$CERTBOT_REMAINING_CHALLENGES" -gt 0 ] 2>/dev/null; then
  log "Further challenges pending – skipping wait"
else
  log "Waiting ${WAIT}s for DNS propagation"
  sleep "$WAIT"
fi

log "AUTH HOOK END $(date -Is)"
log ""

exit 0
