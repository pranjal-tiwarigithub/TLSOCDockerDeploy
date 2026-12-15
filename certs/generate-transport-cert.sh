#!/usr/bin/env bash
# Certificate for Elasticsearch node-to-node (transport) traffic, signed by the
# existing TLSOC CA. Only needed when the NAS / cold tier is enabled (a second
# Elasticsearch node). Shared by both nodes; unlike the HTTP certificates it is
# valid for client AND server authentication, which transport TLS requires.
set -e

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
CA_DIR="$BASE_DIR/ca"
DIR="$BASE_DIR/es-transport"

[ -f "$CA_DIR/ca.crt" ] && [ -f "$CA_DIR/ca.key" ] || {
  echo "CA not found in $CA_DIR - run ./generate-certs.sh <HOST_IP> first"; exit 1; }

mkdir -p "$DIR"
echo "[+] Generating Elasticsearch transport cert"

openssl genrsa -out "$DIR/es-transport.key" 2048
openssl req -new -key "$DIR/es-transport.key" -subj "/CN=es-transport" -out "$DIR/es-transport.csr"

cat > "$DIR/es-transport.ext" <<EXT
subjectAltName = DNS:elasticsearch,DNS:elasticsearch-cold
extendedKeyUsage = serverAuth,clientAuth
EXT

openssl x509 -req \
  -in "$DIR/es-transport.csr" \
  -CA "$CA_DIR/ca.crt" -CAkey "$CA_DIR/ca.key" -CAcreateserial \
  -out "$DIR/es-transport.crt" \
  -days 825 -sha256 \
  -extfile "$DIR/es-transport.ext"

cp "$CA_DIR/ca.crt" "$DIR/ca.crt"
chmod 600 "$DIR/es-transport.key"
chmod 644 "$DIR/es-transport.crt" "$DIR/ca.crt"
