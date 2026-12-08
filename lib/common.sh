# shellcheck shell=bash
# shellcheck disable=SC2034

##########################################################################################
# Author: Amin Abbaspour
# Date: 2026-11-17
# License: LGPL 2.1
#
# common.sh: shared settings and helpers for poppy-bash scripts. Sourced, never executed.
# Loads .env from the repo root, then defines where state lives and a handful of helpers
# (base64url, random IDs, URL parsing, state paths) that every protocol step needs.
##########################################################################################

POPPY_HOME="$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)"
readonly POPPY_HOME

# POPPY_ENV_FILE points at another env file, eg. for an isolated test run; scripts it calls inherit it
: "${POPPY_ENV_FILE:=${POPPY_HOME}/.env}"
export POPPY_ENV_FILE
# shellcheck disable=SC1090
[[ -f "${POPPY_ENV_FILE}" ]] && . "${POPPY_ENV_FILE}"

# --- settings (override in .env) ---
: "${POPPY_STATE:=${POPPY_HOME}/.state}"        # User IDs, Sessions, delegated keys, tokens
: "${POPPY_CACHE:=${POPPY_HOME}/.cache}"        # discovery documents, per Company domain
: "${POPPY_USER:=default}"                      # the local User this agent acts for
: "${POPPY_IMPLEMENTED_VERSION:=1.0}"           # protocol version this agent implements (section 3.4)
: "${POPPY_DELEGATION_TTL:=3600}"               # delegation lifetime in seconds, at most 86400 (section 5.2)
: "${POPPY_DEV_ALLOW_HTTP:=0}"                  # 1 = allow http://localhost for local testing only (section 3)
: "${POPPY_PUBLIC:=${POPPY_HOME}/public}"      # served at AGENT_BASE_URL: cimd.json, jwks.json
: "${POPPY_WEB_PORT:=1990}"                     # local port of the web server (serve.sh)
: "${TUNNEL_ID:=}"
# how serve.sh exposes public/: named (your Cloudflare tunnel, TUNNEL_ID), quick (a throwaway
# *.trycloudflare.com host, no account) or none. Default: named when TUNNEL_ID is set, else quick.
: "${POPPY_TUNNEL:=$([[ -n ${TUNNEL_ID} ]] && echo named || echo quick)}"
: "${AGENT_BASE_URL:=}"                         # public HTTPS base of public/, eg. the tunnel host
# a quick tunnel has a new host on every run: serve.sh writes the current one here, and only that counts
if [[ ${POPPY_TUNNEL} == quick ]]; then
    AGENT_BASE_URL=''
    [[ -s "${POPPY_STATE}/agent-base-url" ]] && AGENT_BASE_URL=$(cat "${POPPY_STATE}/agent-base-url")
    CLIENT_ID=''
fi
: "${CLIENT_ID:=${AGENT_BASE_URL:+${AGENT_BASE_URL%/}/cimd.json}}"
: "${AGENT_EC_KEY:=${POPPY_HOME}/keys/agent-ec-private.pem}"     # signs delegations (and ES256 assertions)
: "${AGENT_RSA_KEY:=${POPPY_HOME}/keys/agent-rsa-private.pem}"   # signs PS256/RS256 client assertions
: "${CLIENT_ASSERTION_ALG:=ES256}"
: "${COMPANY_DOMAIN:=}"
: "${PROXY:=}"                                  # proxy for every curl request, eg. socks5h://localhost:9050
export PROXY

# --- encoding ---
function b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

function b64url_decode() {
    local _s="${1//-/+}"
    _s="${_s//_//}"
    case $(( ${#_s} % 4 )) in
        2) _s="${_s}==" ;;
        3) _s="${_s}=" ;;
    esac
    printf '%s' "${_s}" | openssl base64 -d -A
}

# 16 random bytes, base64url: 22 characters from the ID alphabet of section 8.2
function rand_id() { openssl rand 16 | b64url; }

function die() { echo >&2 "ERROR: $*"; exit 1; }

# filesystem-safe name for a URL or domain
function slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9.-' '_'; }

# --- URLs ---
# url_part <url> <scheme|authority|path|query>; authority is lowercase host[:port], with
# the default port removed, as organization.domain expects (section 3.1)
function url_part() {
    local _url=$1 _part=$2
    [[ ${_url} =~ ^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$ ]] || return 1
    local _scheme _authority _path _query
    _scheme=$(tr '[:upper:]' '[:lower:]' <<<"${BASH_REMATCH[1]}")
    _authority=$(tr '[:upper:]' '[:lower:]' <<<"${BASH_REMATCH[2]##*@}")
    _path=${BASH_REMATCH[3]}
    _query=${BASH_REMATCH[4]}
    [[ ${_scheme} == https ]] && _authority=${_authority%:443}
    [[ ${_scheme} == http ]] && _authority=${_authority%:80}
    case ${_part} in
        scheme) echo "${_scheme}" ;;
        authority) echo "${_authority}" ;;
        path) echo "${_path:-/}" ;;
        query) echo "${_query}" ;;
    esac
}

# the URL without query or fragment, for htm/htu (section 5.2, RFC 9449 section 4.2)
function url_htu() {
    echo "$(url_part "$1" scheme)://$(url_part "$1" authority)$(url_part "$1" path)"
}

# succeeds when the URL is one this agent may use: HTTPS, or http to loopback in dev mode
function url_allowed() {
    local _scheme _authority _host
    _scheme=$(url_part "$1" scheme) || return 1
    _authority=$(url_part "$1" authority)
    _host=${_authority%:*}
    if [[ ${_scheme} == https ]]; then
        # section 3: no loopback, private or link-local addresses unless configured on purpose
        if [[ ${POPPY_DEV_ALLOW_HTTP} != 1 ]] &&
            [[ ${_host} == localhost || ${_host} =~ ^(127|10|0)\. || ${_host} =~ ^192\.168\. ||
                ${_host} =~ ^172\.(1[6-9]|2[0-9]|3[01])\. || ${_host} =~ ^169\.254\. || ${_host} == \[* ]]; then
            return 1
        fi
        return 0
    fi
    [[ ${_scheme} == http && ${POPPY_DEV_ALLOW_HTTP} == 1 && ( ${_host} == localhost || ${_host} == 127.0.0.1 ) ]]
}

# curl --proto values matching url_allowed
function curl_protos() {
    if [[ ${POPPY_DEV_ALLOW_HTTP} == 1 ]]; then echo "=http,https"; else echo "=https"; fi
}

# curl through PROXY when set. --proxy beats any *_proxy variables in the environment; loopback
# (the local web server, the agent's Chrome) stays direct. Exported, so the bash scripts this
# runs, oidc-bash's included, use it too.
function curl() {
    if [[ -n ${PROXY:-} ]]; then
        command curl --proxy "${PROXY}" --noproxy 'localhost,127.0.0.1,::1' "$@"
    else
        command curl "$@"
    fi
}
export -f curl

# --- Company and User state ---
# the Company domain: explicit argument, else COMPANY_DOMAIN, else the last one discovered
function resolve_domain() {
    local _d=${1:-${COMPANY_DOMAIN}}
    [[ -z ${_d} && -f "${POPPY_STATE}/current-domain" ]] && _d=$(cat "${POPPY_STATE}/current-domain")
    [[ -n ${_d} ]] || die "no Company domain: pass -d, set COMPANY_DOMAIN, or run discover.sh first"
    _d=${_d#https://}
    _d=${_d#http://}
    _d=${_d%%/*}
    tr '[:upper:]' '[:lower:]' <<<"${_d}"
}

function discovery_file() { echo "${POPPY_CACHE}/$(slug "$1")/discovery.json"; }

# path of the cached discovery summary for a domain, running discover.sh on a cache miss
function load_discovery() {
    local _f
    _f=$(discovery_file "$1")
    [[ -s ${_f} ]] || "${POPPY_HOME}/discover.sh" -q -d "$1" >/dev/null || die "discovery failed for $1"
    echo "${_f}"
}

# per-User, per-Company state directory. User IDs are scoped by the Company identifier, not the
# domain (section 5.1), so domains that share an issuer share this directory.
function company_dir() {
    echo "${POPPY_STATE}/users/$(slug "${POPPY_USER}")/$(slug "$1")"
}

function iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# --- OAuth (section 4) ---
# oidc-bash does the plain OAuth requests. It never reads its own .env here: everything it needs
# is passed as flags, so its settings can't leak into a Poppy sign-in.
export OIDC_BASH_NO_DOTENV=1

function oidc_bash() {
    local _dir=${OIDC_BASH_DIR:-../oidc-bash}
    [[ ${_dir} == /* ]] || _dir="${POPPY_HOME}/${_dir}"
    [[ -x "${_dir}/authorize.sh" ]] || die "oidc-bash not found at ${_dir}; run setup.sh or set OIDC_BASH_DIR"
    # callback-wait.sh came with the JWS signer, JWK, JWKS, CIMD and web server changes poppy-bash uses
    [[ -x "${_dir}/callback-wait.sh" ]] || die "oidc-bash at ${_dir} is too old (no callback-wait.sh); update it, then run setup.sh"
    echo "${_dir}"
}

# oidc_check: names every oidc-bash script or flag poppy-bash needs that ${OIDC_BASH_DIR} lacks
function oidc_check() {
    local _dir _f _missing=()
    _dir=$(oidc_bash)
    for _f in jwt/sign.sh jwt/jwk.sh jwt/decode-jws.sh ca/build-jwks.sh client/build-cimd.sh web/server.sh web/tunnel.sh callback-wait.sh \
        authorize.sh code-exchange.sh refresh.sh revoke-refresh-token.sh; do
        [[ -x "${_dir}/${_f}" ]] || _missing+=("${_f}")
    done
    grep -q 'opt_thumbprint' "${_dir}/ca/build-jwks.sh" 2>/dev/null || _missing+=("ca/build-jwks.sh -T")
    grep -q 'OIDC_BASH_CALLBACK_DIR' "${_dir}/web/public/cgi-bin/cb.sh" 2>/dev/null || _missing+=("cb.sh spool mode")
    grep -q 'both)' "${_dir}/jwt/decode-jws.sh" 2>/dev/null || _missing+=("jwt/decode-jws.sh -a")
    [[ ${#_missing[@]} -eq 0 ]] || die "oidc-bash at ${_dir} is missing: ${_missing[*]}"
}

# RFC 7638 thumbprint of a key: the kid of every key this agent publishes or delegates
function key_thumbprint() { "$(oidc_bash)/jwt/jwk.sh" -f "$1" -t; }

# the key that signs client assertions (section 4.1): the EC key for ES256, the RSA key otherwise
function assertion_key() {
    case ${CLIENT_ASSERTION_ALG} in
    ES256) echo "${AGENT_EC_KEY}" ;;
    RS256 | PS256) echo "${AGENT_RSA_KEY}" ;;
    *) die "CLIENT_ASSERTION_ALG must be ES256, PS256 or RS256" ;;
    esac
}

# the issuer's host, which oidc-bash takes as its domain
function issuer_host() { url_part "$1" authority; }

# Resources to name in the request that starts sign-in, comma separated: URLs, or "default" for
# https://{organization.domain}. Poppy says not to (section 4.5): a sign-in without resource covers every
# service. Set it only for an issuer that needs a resource to pick the token's audience.
: "${POPPY_SIGN_IN_RESOURCES:=}"

# refresh and access tokens for this User at this Company; one account per User and Company
function tokens_file() { echo "$(company_dir "$1")/tokens.json"; }

# the client_id a tokens file was issued to, when it isn't this agent's current CLIENT_ID (which
# happens when a quick tunnel's host changes); nothing when it matches, or the file predates the field
function tokens_stale_client() {
    local _c
    _c=$(jq -r '.client_id // ""' "$1" 2>/dev/null) || return 0
    [[ -n ${_c} && ${_c} != "${CLIENT_ID}" ]] && echo "${_c}"
    return 0
}

# the web server (serve.sh): pid file, and whether it is running
function serve_pid_file() { echo "${POPPY_STATE}/web.pid"; }
function serve_alive() {
    local _f
    _f=$(serve_pid_file)
    [[ -s ${_f} ]] && kill -0 "$(cat "${_f}")" 2>/dev/null
}

# copies stdin to the clipboard; fails when there's no clipboard tool
function copy_to_clipboard() {
    if command -v pbcopy >/dev/null; then pbcopy
    elif command -v wl-copy >/dev/null; then wl-copy
    elif command -v xclip >/dev/null; then xclip -selection clipboard
    else return 1; fi
}
