#!/usr/bin/env bash
# The peer port's certificates for a cluster (ADR-0186 §2, §4): a CA of the cluster's own, and for each node of the
# cluster file a certificate naming its `peer=` address (an IP address in its subjectAltName), signed by that CA.
#
#   tools/cluster_ca.sh <out-dir> <cluster-file>          the CA if <out-dir> has none, then every node's certificate
#   tools/cluster_ca.sh <out-dir> <cluster-file> <id>     the CA if needed, then node <id>'s alone (a renewal, a join)
#
# It writes <out-dir>/ca.pem and ca.key (the CA: keep ca.key off the nodes), and node<id>.pem and node<id>.key. The
# cluster file then says `peer-tls ca=<path of ca.pem>`, and each node is started with
# `--peer-cert node<id>.pem --peer-key node<id>.key`. A node reloads its files when they change.
#
#   CA_DAYS (3650) and CERT_DAYS (825) set the lifetimes; OPENSSL the openssl to use (OpenSSL 3, not LibreSSL).
set -eu
if [ $# -lt 2 ] || [ $# -gt 3 ]; then
    echo "usage: tools/cluster_ca.sh <out-dir> <cluster-file> [node id]" >&2
    exit 2
fi
out="$1"
file="$2"
only="${3:-}"
openssl=${OPENSSL:-$(command -v /opt/homebrew/opt/openssl@3/bin/openssl || command -v openssl)}
if "$openssl" version | grep -q LibreSSL; then
    echo "cluster_ca.sh: $openssl is LibreSSL; set OPENSSL to an OpenSSL 3" >&2
    exit 1
fi
[ -r "$file" ] || { echo "cluster_ca.sh: cannot read $file" >&2; exit 1; }
mkdir -p "$out"
umask 077

if [ ! -s "$out/ca.pem" ]; then
    "$openssl" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days "${CA_DAYS:-3650}" \
        -subj "/CN=CosmoStore cluster peer CA" -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout "$out/ca.key" -out "$out/ca.pem" 2> /dev/null
    echo "cluster_ca.sh: made the CA, $out/ca.pem"
fi

made=0
# `node <id> peer=<address>:<port> …`, comments dropped.
while read -r id peer; do
    [ -n "$only" ] && [ "$id" != "$only" ] && continue
    case "$peer" in
        \[*\]:*) ip="${peer#[}"; ip="${ip%%]:*}" ;;
        *) ip="${peer%:*}" ;;
    esac
    ext="$out/node$id.ext"
    printf 'subjectAltName=IP:%s\nextendedKeyUsage=serverAuth,clientAuth\nkeyUsage=critical,digitalSignature\nbasicConstraints=CA:FALSE\n' \
        "$ip" > "$ext"
    "$openssl" req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=cosmostore node $id" \
        -keyout "$out/node$id.key.new" -out "$out/node$id.csr" 2> /dev/null
    "$openssl" x509 -req -in "$out/node$id.csr" -CA "$out/ca.pem" -CAkey "$out/ca.key" -CAcreateserial \
        -days "${CERT_DAYS:-825}" -extfile "$ext" -out "$out/node$id.pem.new" 2> /dev/null
    # The key first, then the certificate: a node reloads when either changes, and takes the pair once they match.
    mv "$out/node$id.key.new" "$out/node$id.key"
    mv "$out/node$id.pem.new" "$out/node$id.pem"
    rm -f "$out/node$id.csr" "$ext"
    echo "cluster_ca.sh: node $id, for $ip: $out/node$id.pem"
    made=$((made + 1))
done < <(sed 's/#.*//' "$file" | awk '$1 == "node" { for (i = 3; i <= NF; i++) if ($i ~ /^peer=/) print $2, substr($i, 6) }')

if [ "$made" = 0 ]; then
    echo "cluster_ca.sh: no node${only:+ $only} in $file" >&2
    exit 1
fi
