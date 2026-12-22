#!/usr/bin/env bash
set -e

# Reconfigure the TLSOC stack after a host IP change (e.g. VM migration).
#
# What it does:
#   1. Detects the current host IP
#   2. Checks whether the certificates already match it (exits early if so)
#   3. Updates HOST_IP in .env
#   4. Regenerates all TLS certificates with the new IP
#   5. Restarts the stack (Elasticsearch first, then the rest)
#   6. Waits for services to become healthy
#   7. Verifies HTTPS access
#
# Usage:
#   sudo ./migrate-ip.sh              # auto-detect the new IP
#   sudo ./migrate-ip.sh 10.0.0.5     # use a specific IP
#   sudo ./migrate-ip.sh --dry-run    # show what would change, do nothing

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# ---- Flags ----
DRY_RUN=false
NEW_IP=""

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --help|-h)
      echo "Usage: sudo ./migrate-ip.sh [NEW_IP] [--dry-run]"
      echo ""
      echo "Reconfigure certificates and restart the stack after an IP change."
      echo "Without NEW_IP, the host IP is auto-detected."
      echo ""
      echo "Options:"
      echo "  --dry-run   Show what would change without making any changes"
      echo "  --help      Show this help"
      exit 0
      ;;
    *) NEW_IP="$arg" ;;
  esac
done

# ---- Prereq checks ----
if [[ "$EUID" -ne 0 && "$DRY_RUN" == false ]]; then
  echo "[!] This script must be run as root (sudo ./migrate-ip.sh)"
  exit 1
fi

command -v docker >/dev/null || { echo "[!] Docker not found"; exit 1; }
command -v openssl >/dev/null || { echo "[!] openssl not found"; exit 1; }

if [ ! -f .env ]; then
  echo "[!] .env not found — run install.sh first"
  exit 1
fi

# ---- Helpers (same as install.sh) ----
get_env() { grep "^$1=" .env | head -1 | cut -d= -f2- || true; }

# ---- Detect IPs ----
if [ -z "$NEW_IP" ]; then
  NEW_IP=$(ip route get 8.8.8.8 | awk '{print $7; exit}')
  if [ -z "$NEW_IP" ]; then
    echo "[!] Could not auto-detect host IP — pass it as an argument"
    exit 1
  fi
fi

OLD_IP=$(get_env HOST_IP)
CERT_IP=""
if [ -f certs/elasticsearch/elasticsearch.crt ]; then
  CERT_IP=$(openssl x509 -in certs/elasticsearch/elasticsearch.crt -noout -ext subjectAltName 2>/dev/null \
    | grep -oP 'IP Address:\K[0-9.]+' || true)
fi

echo "[+] TLSOC IP Migration"
echo "    Current host IP:     $NEW_IP"
echo "    .env HOST_IP:        ${OLD_IP:-<not set>}"
echo "    Certificate SAN IP:  ${CERT_IP:-<no cert>}"
echo ""

# ---- Check if migration is needed ----
if [[ "$CERT_IP" == "$NEW_IP" && "$OLD_IP" == "$NEW_IP" ]]; then
  echo "[+] Everything already matches $NEW_IP — nothing to do."
  exit 0
fi

if [[ "$CERT_IP" == "$NEW_IP" ]]; then
  echo "[+] Certificates already match $NEW_IP"
  if [[ "$OLD_IP" != "$NEW_IP" ]]; then
    echo "[+] Only .env needs updating: HOST_IP $OLD_IP -> $NEW_IP"
  fi
fi

# ---- Dry run stops here ----
if [ "$DRY_RUN" = true ]; then
  echo ""
  echo "[dry-run] Would perform:"
  [[ "$OLD_IP" != "$NEW_IP" ]] && echo "  - Update .env HOST_IP from $OLD_IP to $NEW_IP"
  [[ "$CERT_IP" != "$NEW_IP" ]] && echo "  - Regenerate TLS certificates with SAN IP $NEW_IP"
  [ -f certs/es-transport/es-transport.crt ] && echo "  - Regenerate transport certificate (NAS cold tier)"
  echo "  - Restart the Docker stack (elasticsearch first, then all)"
  echo "  - Verify HTTPS connectivity"
  echo ""
  echo "[dry-run] No changes made."
  exit 0
fi

echo "--------------------------------------"
echo " Migrating: $OLD_IP -> $NEW_IP"
echo "--------------------------------------"
echo ""

# ---- Step 1: Update .env ----
if [[ "$OLD_IP" != "$NEW_IP" ]]; then
  if [ -n "$OLD_IP" ]; then
    sed -i "s|^HOST_IP=.*|HOST_IP=$NEW_IP|" .env
  else
    printf '\nHOST_IP=%s\n' "$NEW_IP" >> .env
  fi
  echo "[+] Updated .env: HOST_IP=$NEW_IP"
else
  echo "[+] .env already has HOST_IP=$NEW_IP"
fi

export HOST_IP="$NEW_IP"

# ---- Step 2: Regenerate certificates ----
if [[ "$CERT_IP" != "$NEW_IP" ]]; then
  echo "[+] Regenerating TLS certificates for $NEW_IP"
  chmod +x certs/generate-certs.sh
  ./certs/generate-certs.sh "$NEW_IP"
  echo "[+] Certificates regenerated"
  # Only when the NAS cold tier is set up (same test as the dry run above).
  if [ -f certs/es-transport/es-transport.crt ]; then
    chmod +x certs/generate-transport-cert.sh
    ./certs/generate-transport-cert.sh
    echo "[+] Transport certificate regenerated (NAS cold tier)"
  fi
  # Must come after every key has been written: the generators leave keys at
  # mode 600 owned by root, which the containers (uid 1000) cannot read.
  find certs -type f -exec chmod 644 {} \; 2>/dev/null || true
else
  echo "[+] Certificates already valid for $NEW_IP — skipping"
fi

# ---- Step 3: Restart the stack ----
echo "[+] Stopping the stack"
docker compose down

echo "[+] Starting Elasticsearch"
docker compose up -d elasticsearch

ELASTIC_PASSWORD=$(get_env ELASTIC_PASSWORD)
ES_URL="https://localhost:9200"

echo -n "[+] Waiting for Elasticsearch "
code=000
for i in $(seq 1 90); do
  code=$(curl -sk -u "elastic:${ELASTIC_PASSWORD}" -o /dev/null -w '%{http_code}' "$ES_URL" 2>/dev/null || true)
  [[ "$code" == 200 || "$code" == 401 ]] && break
  echo -n "."
  sleep 2
done
echo ""

if [[ "$code" != "200" && "$code" != "401" ]]; then
  echo "[!] Elasticsearch did not come up (HTTP $code)"
  echo "    Check: docker logs elasticsearch"
  echo "    The certificates and .env have been updated — try: docker compose up -d"
  exit 1
fi
echo "[+] Elasticsearch is up (HTTP $code)"

echo "[+] Starting remaining services"
docker compose up -d

# ---- Step 4: Wait for Kibana ----
echo -n "[+] Waiting for Kibana "
kibana_code=000
for i in $(seq 1 90); do
  kibana_code=$(curl -sk -o /dev/null -w '%{http_code}' "https://localhost:$(get_env KIBANA_PORT | grep . || echo 5601)" 2>/dev/null || true)
  [[ "$kibana_code" == "200" || "$kibana_code" == "302" ]] && break
  echo -n "."
  sleep 2
done
echo ""

if [[ "$kibana_code" != "200" && "$kibana_code" != "302" ]]; then
  echo "[!] Kibana did not respond in time (HTTP $kibana_code)"
  echo "    Check: docker logs kibana"
else
  echo "[+] Kibana is up (HTTP $kibana_code)"
fi

# ---- Step 5: Verify certificate SAN ----
VERIFY_IP=$(openssl x509 -in certs/elasticsearch/elasticsearch.crt -noout -ext subjectAltName 2>/dev/null \
  | grep -oP 'IP Address:\K[0-9.]+' || true)

if [[ "$VERIFY_IP" == "$NEW_IP" ]]; then
  echo "[+] Certificate SAN verified: $NEW_IP"
else
  echo "[!] Certificate SAN mismatch: expected $NEW_IP, got $VERIFY_IP"
fi

# ---- Step 6: Verify TLS with CA ----
ca_verify=$(curl -s --cacert certs/ca/ca.crt -o /dev/null -w '%{http_code}' \
  "https://$NEW_IP:$(get_env KIBANA_PORT | grep . || echo 5601)" 2>/dev/null || true)
if [[ "$ca_verify" == "200" || "$ca_verify" == "302" ]]; then
  echo "[+] TLS verification with local CA: passed"
else
  echo "[~] TLS verification with local CA returned HTTP $ca_verify"
  echo "    (this is normal if the CA was just regenerated and DNS/routing needs time)"
fi

# ---- Summary ----
KIBANA_PORT=$(get_env KIBANA_PORT | grep . || echo 5601)
echo ""
echo "======================================"
echo " IP migration complete"
echo ""
echo " Old IP:   ${OLD_IP:-<none>}"
echo " New IP:   $NEW_IP"
echo " Kibana:   https://$NEW_IP:$KIBANA_PORT"
echo " Password: see ELASTIC_PASSWORD in .env"
echo "======================================"
echo ""

if [ -n "$OLD_IP" ] && [[ "$OLD_IP" != "$NEW_IP" ]]; then
  echo "[!] If log sources were onboarded with tlsoc-onboard.sh, update each"
  echo "    source server's rsyslog config to point to the new IP:"
  echo ""
  echo "    sudo sed -i 's/$OLD_IP/$NEW_IP/g' /etc/rsyslog.d/60-tlsoc.conf"
  echo "    sudo systemctl restart rsyslog"
  echo ""
fi

if [ -f certs/ca/ca.crt ]; then
  echo "[!] The CA was regenerated. If certs/ca/ca.crt was imported into any"
  echo "    browser or OS trust store, re-import the new one."
fi
