#!/usr/bin/env bash
# Test OpenVPN variant profiles: connectivity, ping, download speed.
#
# Run on your LOCAL machine (Linux). Requires sudo for OpenVPN.
#
# Usage:
#   ./test-openvpn-variants.sh ./openvpn-variants
#   ./test-openvpn-variants.sh ./openvpn-variants --ping-target 1.1.1.1
#   ./test-openvpn-variants.sh ./openvpn-variants --download-url 'https://speed.cloudflare.com/__down?bytes=10000000'
#
# Options:
#   --ping-target IP/host   Target for latency test (default: 1.1.1.1)
#   --download-url URL      Speed test URL (default: Cloudflare 10MB)
#   --connect-timeout SEC   Wait for VPN tunnel (default: 45)
#   --ping-count N          Ping packets (default: 5)
#   --skip-download         Only test connect + ping
#   --output FILE           Write JSON results (default: openvpn-benchmark-results.json)

set -euo pipefail

PING_TARGET="1.1.1.1"
DOWNLOAD_URL="https://speed.cloudflare.com/__down?bytes=10000000"
CONNECT_TIMEOUT=45
PING_COUNT=5
SKIP_DOWNLOAD=0
OUTPUT_FILE="openvpn-benchmark-results.json"
VARIANTS_DIR=""

usage() {
  sed -n '2,20p' "$0"
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage 0 ;;
    --ping-target) PING_TARGET="$2"; shift 2 ;;
    --download-url) DOWNLOAD_URL="$2"; shift 2 ;;
    --connect-timeout) CONNECT_TIMEOUT="$2"; shift 2 ;;
    --ping-count) PING_COUNT="$2"; shift 2 ;;
    --skip-download) SKIP_DOWNLOAD=1; shift ;;
    --output) OUTPUT_FILE="$2"; shift 2 ;;
    *)
      if [[ -z "${VARIANTS_DIR}" ]]; then
        VARIANTS_DIR="$1"
      else
        echo "Unknown argument: $1" >&2
        usage 1
      fi
      shift
      ;;
  esac
done

[[ -n "${VARIANTS_DIR}" ]] || usage 1
[[ -d "${VARIANTS_DIR}" ]] || {
  echo "Directory not found: ${VARIANTS_DIR}" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing command: $1 (install it first)" >&2
    exit 1
  }
}

need_cmd openvpn
need_cmd curl
need_cmd ping
need_cmd ip
need_cmd awk

if [[ "${EUID}" -ne 0 ]]; then
  SUDO=(sudo)
else
  SUDO=()
fi

WORKDIR="$(mktemp -d)"
trap 'cleanup' EXIT INT TERM

cleanup() {
  disconnect_vpn || true
  rm -rf "${WORKDIR}"
}

PID_FILE="${WORKDIR}/openvpn.pid"
LOG_FILE="${WORKDIR}/openvpn.log"
STATE_FILE="${WORKDIR}/state.env"

disconnect_vpn() {
  if [[ -f "${PID_FILE}" ]]; then
    local pid
    pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      sleep 1
      kill -9 "${pid}" 2>/dev/null || true
    fi
    rm -f "${PID_FILE}"
  fi
  # Remove stale tun from our test (best effort)
  ip link delete tun-test 2>/dev/null || true
}

wait_for_tun() {
  local i tun=""
  for ((i = 1; i <= CONNECT_TIMEOUT; i++)); do
    tun="$(ip -o link show 2>/dev/null | awk -F': ' '/ tun/ {print $2; exit}')"
    if [[ -n "${tun}" ]]; then
      echo "${tun}"
      return 0
    fi
    if ! kill -0 "$(cat "${PID_FILE}")" 2>/dev/null; then
      echo "OpenVPN exited early. Log:" >&2
      tail -20 "${LOG_FILE}" >&2 || true
      return 1
    fi
    sleep 1
  done
  echo "Timed out waiting for tun interface" >&2
  tail -20 "${LOG_FILE}" >&2 || true
  return 1
}

measure_ping() {
  local target="$1"
  # average ms from ping output, or 9999 on failure
  local out avg
  if ! out="$("${SUDO[@]}" ping -c "${PING_COUNT}" -W 2 "${target}" 2>/dev/null)"; then
    echo "9999"
    return
  fi
  avg="$(echo "${out}" | awk -F'/' '/min\/avg\/max/ {print $5; exit}')"
  [[ -n "${avg}" ]] || avg="9999"
  echo "${avg}"
}

measure_download_mbps() {
  local url="$1"
  local stats bytes seconds mbps
  stats="$("${SUDO[@]}" curl -sS -L --max-time 60 -o /dev/null -w '%{size_download} %{time_total}' "${url}" 2>/dev/null || echo "0 0")"
  bytes="$(echo "${stats}" | awk '{print $1}')"
  seconds="$(echo "${stats}" | awk '{print $2}')"
  if [[ "${bytes}" == "0" ]] || [[ "${seconds}" == "0" ]]; then
    echo "0"
    return
  fi
  mbps="$(awk -v b="${bytes}" -v s="${seconds}" 'BEGIN {if (s > 0) printf "%.2f", ((b * 8) / 1000000) / s; else print "0"}')"
  echo "${mbps}"
}

test_variant() {
  local ovpn="$1"
  local name
  name="$(basename "${ovpn}" .ovpn)"

  echo
  echo "========================================"
  echo "Testing: ${name}"
  echo "========================================"

  disconnect_vpn
  : >"${LOG_FILE}"

  if ! "${SUDO[@]}" openvpn \
    --config "${ovpn}" \
    --dev tun-test \
    --daemon \
    --writepid "${PID_FILE}" \
    --log "${LOG_FILE}" \
    --verb 3; then
    echo "FAILED: could not start OpenVPN"
    echo "${name}|fail|0|9999|0"
    return
  fi

  local tun
  if ! tun="$(wait_for_tun)"; then
    echo "FAILED: tunnel not up"
    disconnect_vpn
    echo "${name}|fail|0|9999|0"
    return
  fi

  echo "Tunnel: ${tun}"
  sleep 2

  local ping_ms download_mbps
  ping_ms="$(measure_ping "${PING_TARGET}")"
  echo "Ping avg to ${PING_TARGET}: ${ping_ms} ms"

  download_mbps="0"
  if [[ "${SKIP_DOWNLOAD}" != "1" ]]; then
    echo "Download test..."
    download_mbps="$(measure_download_mbps "${DOWNLOAD_URL}")"
    echo "Download: ${download_mbps} Mbps"
  fi

  disconnect_vpn
  echo "${name}|ok|${download_mbps}|${ping_ms}|1"
}

mapfile -t OVPN_FILES < <(find "${VARIANTS_DIR}" -maxdepth 1 -name '*.ovpn' -type f | sort)

if [[ ${#OVPN_FILES[@]} -eq 0 ]]; then
  echo "No .ovpn files found in ${VARIANTS_DIR}" >&2
  exit 1
fi

echo "Found ${#OVPN_FILES[@]} profile(s) in ${VARIANTS_DIR}"
echo "Ping target: ${PING_TARGET}"
echo "Download URL: ${DOWNLOAD_URL}"
echo "Results file: ${OUTPUT_FILE}"

RESULTS_TSV="${WORKDIR}/results.tsv"
echo -e "name\tstatus\tdownload_mbps\tping_ms\tconnected" >"${RESULTS_TSV}"

for ovpn in "${OVPN_FILES[@]}"; do
  line="$(test_variant "${ovpn}")"
  IFS='|' read -r name status dl ping connected <<<"${line}"
  echo -e "${name}\t${status}\t${dl}\t${ping}\t${connected}" >>"${RESULTS_TSV}"
done

echo
echo "================ SUMMARY (best download first) ================"
printf "%-14s %-8s %12s %10s\n" "VARIANT" "STATUS" "DOWNLOAD" "PING"
echo "--------------------------------------------------------------"

sort -t$'\t' -k3,3nr "${RESULTS_TSV}" | tail -n +2 | while IFS=$'\t' read -r name status dl ping connected; do
  [[ "${name}" == "name" ]] && continue
  if [[ "${status}" == "ok" ]]; then
    printf "%-14s %-8s %9s Mbps %7s ms\n" "${name}" "${status}" "${dl}" "${ping}"
  else
    printf "%-14s %-8s %12s %10s\n" "${name}" "${status}" "-" "-"
  fi
done

# JSON output
awk -F'\t' 'NR==1 {next}
{
  if (n++) printf ",\n"
  printf "    {\n"
  printf "      \"name\": \"%s\",\n", $1
  printf "      \"status\": \"%s\",\n", $2
  printf "      \"download_mbps\": %s,\n", $3
  printf "      \"ping_ms\": %s,\n", $4
  printf "      \"connected\": %s\n", $5
  printf "    }"
}
END {print ""}' "${RESULTS_TSV}" >"${WORKDIR}/variants.json"

{
  echo '{'
  echo '  "variants": ['
  cat "${WORKDIR}/variants.json"
  echo '  ]'
  echo '}'
} >"${OUTPUT_FILE}"

echo
echo "JSON saved: ${OUTPUT_FILE}"
echo
echo "Tip: run tests on the network you care about (e.g. mobile hotspot), not server localhost."
