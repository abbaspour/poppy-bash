#!/usr/bin/env bash

##########################################################################################
# Author: Amin Abbaspour
# Date: 2026-12-02
# License: LGPL 2.1
#
# serve.sh: puts the agent on the internet (section 4.1): public/ (cimd.json, jwks.json) and the
# Direct Sign-In redirect_uri, ${AGENT_BASE_URL}/callback (section 4.2). It runs oidc-bash
# web/server.sh, which serves public/ with lighttpd on 127.0.0.1, and next to it, depending on
# POPPY_TUNNEL, oidc-bash web/tunnel.sh:
#   named   your Cloudflare tunnel (TUNNEL_ID, the token in .tunnel-token), at AGENT_BASE_URL's host
#   quick   a throwaway *.trycloudflare.com host, no account. The host, and so the client_id, is
#           new on every run: serve.sh saves it to .state/agent-base-url and rebuilds cimd.json,
#           and earlier sign-ins at Companies don't carry over
#   none    127.0.0.1 only, for local testing
# /callback runs oidc-bash cb.sh, which saves the response under .state/callbacks/ for sign-in.sh.
##########################################################################################

set -ueo pipefail

DIR="${BASH_SOURCE[0]%/*}"
[ "$DIR" = "${BASH_SOURCE[0]}" ] && DIR="."
readonly DIR

# shellcheck source=lib/common.sh
. "${DIR}/lib/common.sh"

: "${TUNNEL_TOKEN_FILE:=${POPPY_HOME}/.tunnel-token}"

function usage() {
    cat <<END >&2
USAGE: $0 [-t named|quick|none] [run|start|stop|status] [-h|?]
        -t mode        # tunnel (default POPPY_TUNNEL=${POPPY_TUNNEL})
        run            # in the foreground until Ctrl-C (default)
        start          # in the background; logs in .state/web.log
        stop           # stop the background server
        status         # running or not, and the public URL

eg,
     $0
     $0 -t quick start
END
    exit "$1"
}

while getopts ":t:h" opt; do
    case ${opt} in
    t) POPPY_TUNNEL=${OPTARG} ;;
    h) usage 0 ;;
    \?) [[ "${OPTARG}" == "?" ]] && usage 0
        echo >&2 "ERROR: illegal option -- ${OPTARG}"
        usage 1 ;;
    :) echo >&2 "ERROR: option requires an argument -- ${OPTARG}"; usage 1 ;;
    esac
done
shift $((OPTIND - 1))

readonly action=${1:-run}
pid_file=$(serve_pid_file)
readonly pid_file
readonly url_file="${POPPY_STATE}/web.url"

case ${action} in
status)
    if serve_alive; then
        echo "running (pid $(cat "${pid_file}"), port ${POPPY_WEB_PORT}, tunnel ${POPPY_TUNNEL})"
        [[ -s ${url_file} ]] && echo "public: $(cat "${url_file}")"
    else
        echo "not running"
    fi
    exit 0 ;;
stop)
    if ! serve_alive; then echo >&2 "the web server isn't running"; rm -f "${pid_file}"; exit 0; fi
    pid=$(cat "${pid_file}")
    kill "${pid}" 2>/dev/null || true
    rm -f "${pid_file}" "${url_file}"
    echo >&2 "stopped the web server (pid ${pid})"
    exit 0 ;;
run | start) ;;
*) echo >&2 "ERROR: unknown action: ${action}"; usage 1 ;;
esac

serve_alive && die "the web server is already running (pid $(cat "${pid_file}")); $0 stop first"
case ${POPPY_TUNNEL} in named | quick | none) ;; *) die "POPPY_TUNNEL must be named, quick or none" ;; esac

# --- start: this script's run, in the background ---
if [[ ${action} == start ]]; then
    log="${POPPY_STATE}/web.log"
    mkdir -p "${POPPY_STATE}"
    rm -f "${url_file}"
    nohup "$0" -t "${POPPY_TUNNEL}" run >"${log}" 2>&1 &
    bg=$!
    for ((i = 0; i < 120; i++)); do
        kill -0 "${bg}" 2>/dev/null || { echo >&2 "ERROR: the web server exited:"; tail -n 15 "${log}" >&2; exit 1; }
        [[ -s ${url_file} ]] && break
        sleep 1
    done
    [[ -s ${url_file} ]] || { echo >&2 "ERROR: not up after 120s:"; tail -n 15 "${log}" >&2; kill "${bg}"; exit 1; }
    echo >&2 "web server running in the background (pid ${bg}, log ${log}); $0 stop to stop it"
    exit 0
fi

# --- run: the server and the tunnel in the foreground; Ctrl-C (or stop) stops both ---
oidc=$(oidc_bash)
readonly oidc
readonly origin="http://127.0.0.1:${POPPY_WEB_PORT}"

declare -a tunnel_args=(-u "${origin}" -P /jwks.json)
case ${POPPY_TUNNEL} in
named)
    [[ -n ${TUNNEL_ID} ]] || die "POPPY_TUNNEL=named needs TUNNEL_ID in .env (or use POPPY_TUNNEL=quick)"
    [[ -n ${AGENT_BASE_URL} ]] || die "POPPY_TUNNEL=named needs AGENT_BASE_URL, the tunnel's public URL"
    tunnel_args+=(-P /cimd.json -i "${TUNNEL_ID}" -k "${TUNNEL_TOKEN_FILE}"
        -H "${TUNNEL_HOSTNAME:-$(url_part "${AGENT_BASE_URL}" authority)}") ;;
quick) tunnel_args+=(-Q) ;; # cimd.json is built once the host is known
esac
readonly tunnel_args

umask 077
mkdir -p "${POPPY_STATE}/callbacks" "${POPPY_PUBLIC}"
rm -f "${url_file}"
# the documents the tunnel's readiness check fetches; a quick tunnel rewrites cimd.json once its host is known
[[ -s "${POPPY_PUBLIC}/jwks.json" ]] || "${DIR}/identity.sh"

# reads tunnel.sh's stdout; public_url= says the tunnel is up and its documents are reachable
function on_output() {
    local line url
    while IFS= read -r line; do
        [[ ${line} == public_url=* ]] || continue
        url=${line#public_url=}
        if [[ ${POPPY_TUNNEL} == quick && ${url} != "${AGENT_BASE_URL%/}" ]]; then
            echo "${url}" >"${POPPY_STATE}/agent-base-url"
            "${DIR}/identity.sh" -b "${url}" >&2
            echo >&2 "quick tunnel: the client_id is now ${url}/cimd.json, until this server stops"
            echo >&2 "  sign in again at each Company (sign-in.sh); earlier sign-ins were as another client_id"
        fi
        # last, so that start (which waits for this file) sees the rebuilt cimd.json
        echo "${url}" >"${url_file}"
        echo >&2 "the agent is public at ${url}"
    done
}

declare -i srv_pid=0 tun_pid=0
function cleanup() {
    trap - EXIT INT TERM
    [[ ${tun_pid} -gt 0 ]] && kill "${tun_pid}" 2>/dev/null || true
    [[ ${srv_pid} -gt 0 ]] && kill "${srv_pid}" 2>/dev/null || true
    rm -f "${pid_file}" "${url_file}"
    return 0
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo $$ >"${pid_file}"

"${oidc}/web/server.sh" -p "${POPPY_WEB_PORT}" -r "${POPPY_PUBLIC}" -S "${POPPY_STATE}/callbacks" \
    -l "${POPPY_STATE}/web-access.log" &
srv_pid=$!

if [[ ${POPPY_TUNNEL} == none ]]; then
    for ((i = 0; i < 20; i++)); do curl -s -o /dev/null --max-time 1 "${origin}/" && break; sleep 0.25; done
    echo "${origin}" >"${url_file}"
else
    # tunnel.sh waits for the server to answer before it opens the tunnel
    OIDC_BASH_NO_DOTENV=1 "${oidc}/web/tunnel.sh" "${tunnel_args[@]}" > >(on_output) &
    tun_pid=$!
fi

# until either stops
while kill -0 "${srv_pid}" 2>/dev/null && { [[ ${tun_pid} -eq 0 ]] || kill -0 "${tun_pid}" 2>/dev/null; }; do sleep 1; done
echo >&2 "the web server or the tunnel stopped"
exit 1
