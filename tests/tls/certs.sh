#!/bin/sh
# Generates the test's authority and server certificates into DIR.
#
# usage: PORT=N tests/tls/certs.sh DIR
#   PORT        server.py's plain http port
#   ca.pem      the authority, for ca_file or the system's store
#   KIND.pem    a server's certificate and key, for server.py
set -eu
mkdir -p "$1"; cd "$1"
rm -rf ./*

cat > ca.cnf <<'CNF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = pack TLS test authority
[ca_ext]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[ca]
default_ca = issuer
[issuer]
database = index.txt
new_certs_dir = .
default_md = sha256
policy = any
unique_subject = no
rand_serial = yes
[any]
commonName = supplied
CNF
: > index.txt
YEAR=$(date +%Y)
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 700 -config ca.cnf -extensions ca_ext -keyout ca.key -out ca.pem

# cert NAME CN START END ISSUER EXTENSIONS: signed by ISSUER.pem/.key
cert() {
    printf '[req]\ndistinguished_name = dn\nprompt = no\n[dn]\nCN = %s\n' "$2" > "$1.cnf"
    printf '%s\n' "$6" > "$1.ext"
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -config "$1.cnf" -keyout "$1.key" -out "$1.csr"
    openssl ca -batch -notext -config ca.cnf -cert "$5.pem" -keyfile "$5.key" \
        -startdate "$3" -enddate "$4" -extfile "$1.ext" -in "$1.csr" -out "$1.crt"
    cat "$1.crt" "$1.key" > "$1.pem"
}
FROM=$((YEAR - 1))0101000000Z
TO=$((YEAR + 1))0101000000Z
SERVER='basicConstraints = CA:FALSE
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid'
LOCAL='subjectAltName = DNS:localhost, IP:127.0.0.1'

cert good good "$FROM" "$TO" ca "$SERVER
$LOCAL"
cert expired expired $((YEAR - 2))0101000000Z $((YEAR - 1))0101000000Z ca "$SERVER
$LOCAL"
cert wrongname wrongname "$FROM" "$TO" ca "$SERVER
subjectAltName = DNS:other.test"
cert named named "$FROM" "$TO" ca "$SERVER
subjectAltName = DNS:media.test"
cert cnonly localhost "$FROM" "$TO" ca "$SERVER"
cert client client "$FROM" "$TO" ca "basicConstraints = CA:FALSE
extendedKeyUsage = clientAuth
$LOCAL"
# signed by an intermediate the server does not send; its address (server.py's
# plain http port, put in by PORT) gives it, or never answers. One each: the
# system keeps an intermediate it once fetched.
for k in nointer:inter.der nointer-hang:hang; do
    name=${k%%:*}
    cert "$name-ca" "$name-ca" "$FROM" "$TO" ca 'basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash'
    cert "$name" "$name" "$FROM" "$TO" "$name-ca" "$SERVER
$LOCAL
authorityInfoAccess = caIssuers;URI:http://127.0.0.1:$PORT/${k#*:}"
done
cert nointer-expired nointer-expired $((YEAR - 2))0101000000Z $((YEAR - 1))0101000000Z nointer-ca "$SERVER
$LOCAL
authorityInfoAccess = caIssuers;URI:http://127.0.0.1:$PORT/inter.der"
openssl x509 -in nointer-ca.crt -outform DER -out inter.der

printf '[req]\ndistinguished_name = dn\nprompt = no\nx509_extensions = ext\n[dn]\nCN = localhost\n[ext]\n%s\n' "$LOCAL" > self.cnf
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -config self.cnf -keyout self.key -out self.crt
cat self.crt self.key > self.pem
