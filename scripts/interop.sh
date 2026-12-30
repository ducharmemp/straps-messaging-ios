#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/straps-interop.XXXXXXXX")
udid=
cleanup() {
    if [[ -n "$udid" ]]; then
        xcrun simctl shutdown "$udid" || true
        xcrun simctl delete "$udid" || echo "Delete simulator $udid with xcrun simctl delete" >&2
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

protocol=${STRAPS_PROTOCOL_DIR:-../straps-message-protocol}
cargo build --locked --manifest-path "$protocol/rust/Cargo.toml" --bin straps-message-client --target-dir "$work/target"

cat > "$work/root.conf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = ca
[dn]
[ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF
cat > "$work/server.conf" <<'EOF'
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost,IP:127.0.0.1
EOF
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 -config "$work/root.conf" -subj '/CN=Straps Interop Root' \
    -keyout "$work/root.key" -out "$work/root.pem"
openssl req -newkey rsa:2048 -nodes -sha256 -subj '/CN=localhost' -keyout "$work/server.key" -out "$work/server.csr"
openssl x509 -req -in "$work/server.csr" -CA "$work/root.pem" -CAkey "$work/root.key" -CAcreateserial -days 1 -sha256 \
    -extfile "$work/server.conf" -out "$work/server.pem"
openssl x509 -in "$work/root.pem" -outform der -out "$work/root.cer"

runtime=$(xcrun simctl list runtimes available -j | python3 -c '
import json, sys
runtimes = [r for r in json.load(sys.stdin)["runtimes"] if r["identifier"].endswith(".iOS-26") or ".iOS-26-" in r["identifier"]]
if not runtimes:
    sys.exit("Install an iOS 26 simulator runtime in Xcode.")
print(runtimes[-1]["identifier"])')
udid=$(xcrun simctl create StrapsInterop com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$runtime")
xcrun simctl bootstatus "$udid" -b
xcrun simctl keychain "$udid" add-root-cert "$work/root.cer"
python3 scripts/interop.py "$work" "$udid"
