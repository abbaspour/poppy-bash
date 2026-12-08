#!/usr/bin/env bash

##########################################################################################
# Author: Amin Abbaspour
# Date: 2026-12-02
# License: LGPL 2.1
#
# identity.sh: writes the Personal Agent's public documents into public/ (section 4.1), both built
# by oidc-bash:
#   public/jwks.json   the public keys, kid = RFC 7638 thumbprint       (ca/build-jwks.sh -T)
#                      the EC key as ES256, the RSA key with CLIENT_ASSERTION_ALG when that is
#                      an RSA algorithm (default PS256)
#   public/cimd.json   the client metadata document (CIMD draft): client_id, jwks_uri and
#                      redirect_uris are all on AGENT_BASE_URL          (client/build-cimd.sh)
# The keys themselves come from keys/gen-keys.sh.
##########################################################################################

set -ueo pipefail

DIR="${BASH_SOURCE[0]%/*}"
[ "$DIR" = "${BASH_SOURCE[0]}" ] && DIR="."
readonly DIR

# shellcheck source=lib/common.sh
. "${DIR}/lib/common.sh"

command -v jq >/dev/null || { echo >&2 "error: jq not found"; exit 3; }

declare client_name="${AGENT_NAME:-poppy-bash}"

function usage() {
    cat <<END >&2
USAGE: $0 [-b base_url] [-n name] [-o folder] [-h|?]
        -b base_url    # public HTTPS base of public/ (default AGENT_BASE_URL=${AGENT_BASE_URL})
        -n name        # client_name (default ${client_name})
        -o folder      # output folder (default POPPY_PUBLIC=${POPPY_PUBLIC})
        -h|?           # usage

eg,
     $0
     $0 -b https://agent.example.dev
END
    exit "$1"
}

while getopts ":b:n:o:h" opt; do
    case ${opt} in
    b) AGENT_BASE_URL=${OPTARG} ;;
    n) client_name=${OPTARG} ;;
    o) POPPY_PUBLIC=${OPTARG} ;;
    h) usage 0 ;;
    \?) [[ "${OPTARG}" == "?" ]] && usage 0
        echo >&2 "ERROR: illegal option -- ${OPTARG}"
        usage 1 ;;
    :) echo >&2 "ERROR: option requires an argument -- ${OPTARG}"; usage 1 ;;
    esac
done

[[ -f "${AGENT_EC_KEY}" ]] || die "missing ${AGENT_EC_KEY}; run keys/gen-keys.sh"

oidc=$(oidc_bash)
readonly oidc

declare rsa_alg=PS256
[[ ${CLIENT_ASSERTION_ALG} =~ ^(RS|PS) ]] && rsa_alg=${CLIENT_ASSERTION_ALG}
readonly rsa_alg

mkdir -p "${POPPY_PUBLIC}"
tmp=$(mktemp -d)
readonly tmp
trap 'rm -rf "${tmp}"' EXIT

# --- jwks.json: one ca/build-jwks.sh -T call per key, since each key has its own alg ---
declare -a parts=()
"${oidc}/ca/build-jwks.sh" -T -k "${AGENT_EC_KEY}" -a ES256 -o "${tmp}/ec.json" 2>/dev/null
parts+=("${tmp}/ec.json")
if [[ -f "${AGENT_RSA_KEY}" ]]; then
    "${oidc}/ca/build-jwks.sh" -T -k "${AGENT_RSA_KEY}" -a "${rsa_alg}" -o "${tmp}/rsa.json" 2>/dev/null
    parts+=("${tmp}/rsa.json")
fi
jq -s '{keys: (map(.keys) | add)}' "${parts[@]}" >"${POPPY_PUBLIC}/jwks.json"
echo >&2 "wrote ${POPPY_PUBLIC}/jwks.json"

# --- cimd.json ---
if [[ -z ${AGENT_BASE_URL} || ${AGENT_BASE_URL} == https://agent.example.dev ]]; then
    echo >&2 "no AGENT_BASE_URL yet: set it in .env for a named tunnel (or let serve.sh set it for a quick one), then run $0 again"
    exit 0
fi
AGENT_BASE_URL=${AGENT_BASE_URL%/}
url_allowed "${AGENT_BASE_URL}/" || die "AGENT_BASE_URL must be HTTPS: ${AGENT_BASE_URL}"

"${oidc}/client/build-cimd.sh" -b "${AGENT_BASE_URL}" -n "${client_name}" -m private_key_jwt -o "${POPPY_PUBLIC}/cimd.json"
