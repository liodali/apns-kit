#!/usr/bin/env bash
#
# Regenerates the synthetic TLS / signing-key fixtures used by the four test
# suites. These files are secrets-shaped (.p8 / .key / .pem / .p12) and are
# gitignored, so run this once after cloning before running the tests:
#
#   ./scripts/generate-test-fixtures.sh
#
# Everything here is throwaway test material for a local mock server — never
# real APNs credentials. Requires openssl 3+.
set -euo pipefail
cd "$(dirname "$0")/.."

DAYS=3650
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

gen_ec_key() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1" 2>/dev/null; }

make_ca() { # $1=CN  $2=dir
  gen_ec_key "$2/ca.key"
  openssl req -x509 -new -key "$2/ca.key" -out "$2/ca.pem" -days "$DAYS" -subj "/CN=$1" 2>/dev/null
}

make_server() { # $1=dir (uses ca.pem/ca.key in the same dir)
  gen_ec_key "$1/server.key"
  openssl req -new -key "$1/server.key" -out "$TMP/server.csr" -subj "/CN=localhost" 2>/dev/null
  printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\n' > "$TMP/server.ext"
  openssl x509 -req -in "$TMP/server.csr" -CA "$1/ca.pem" -CAkey "$1/ca.key" -CAcreateserial \
    -out "$1/server.pem" -days "$DAYS" -extfile "$TMP/server.ext" 2>/dev/null
}

make_client() { # $1=dir  $2=subject
  gen_ec_key "$1/client.key"
  openssl req -new -key "$1/client.key" -out "$TMP/client.csr" -subj "$2" 2>/dev/null
  openssl x509 -req -in "$TMP/client.csr" -CA "$1/ca.pem" -CAkey "$1/ca.key" -CAcreateserial \
    -out "$1/client.pem" -days "$DAYS" 2>/dev/null
}

# --- Go / Dart / Rust: topic com.example.app -------------------------------
for dir in go/testdata dart/test/certs rust/tests/certs; do
  mkdir -p "$dir"
  make_ca "apns-kit Test CA" "$dir"
  make_server "$dir"
  make_client "$dir" "/UID=com.example.app/CN=apns-kit Test Client"
  gen_ec_key "$dir/AuthKey_TESTKEY123.p8"
  rm -f "$dir/ca.srl"
done

# --- JavaScript: topic com.example.pushy ----------------------------------
js=js/test/fixtures
mkdir -p "$js"
make_ca "pushy-ts test CA" "$js"
make_server "$js"
make_client "$js" "/UID=com.example.pushy/CN=Apple Push Services: com.example.pushy"
openssl pkcs12 -export -in "$js/client.pem" -inkey "$js/client.key" -out "$js/client.p12" \
  -passout pass:pushy-test -name "apns-kit test client" 2>/dev/null
gen_ec_key "$js/token-auth-private-key.p8"
openssl pkey -in "$js/token-auth-private-key.p8" -pubout -out "$js/token-auth-public-key.pem" 2>/dev/null
rm -f "$js/ca.srl"

echo "Test fixtures regenerated (go/testdata, dart/test/certs, rust/tests/certs, js/test/fixtures)."
