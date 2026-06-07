#!/usr/bin/env bash
# Generate OpenVPN server + client profiles for connectivity/speed benchmarking.
#
# Run on the VPN server as root:
#   sudo ./generate-openvpn-variants.sh
#
# Optional env vars:
#   PUBLIC_IP=1.2.3.4
#   CLIENT_NAME=benchclient
#   OUTPUT_DIR=/root/openvpn-variants
#   EASYRSA_DIR=/etc/openvpn/easy-rsa
#   START_SERVICES=1          # 1 = enable/start systemd units (default)
#   PACK_TARBALL=1            # 1 = create .tar.gz for download (default)
#
# Each variant gets its own subnet so multiple server instances can run together.

set -euo pipefail

PUBLIC_IP="${PUBLIC_IP:-144.31.167.163}"
CLIENT_NAME="${CLIENT_NAME:-benchclient}"
OUTPUT_DIR="${OUTPUT_DIR:-/root/openvpn-variants}"
EASYRSA_DIR="${EASYRSA_DIR:-/etc/openvpn/easy-rsa}"
SERVER_DIR="${SERVER_DIR:-/etc/openvpn/server}"
LOG_DIR="${LOG_DIR:-/var/log/openvpn}"
START_SERVICES="${START_SERVICES:-1}"
PACK_TARBALL="${PACK_TARBALL:-1}"

# name|proto|port|subnet_third_octet  (server IP will be 10.X.0.1)
VARIANTS=(
  "udp-1194|udp|1194|8"
  "tcp-443|tcp|443|9"
  "udp-443|udp|443|10"
  "tcp-1194|tcp|1194|11"
  "udp-53|udp|53|12"
  "tcp-8080|tcp|8080|13"
)

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: sudo $0" >&2
  exit 1
fi

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing command: $1" >&2
    exit 1
  }
}

need_cmd openvpn
need_cmd systemctl

mkdir -p "${OUTPUT_DIR}" "${SERVER_DIR}" "${LOG_DIR}"

CA_CRT="${EASYRSA_DIR}/pki/ca.crt"
SERVER_CRT="${EASYRSA_DIR}/pki/issued/server.crt"
SERVER_KEY="${EASYRSA_DIR}/pki/private/server.key"
DH_PEM="${EASYRSA_DIR}/pki/dh.pem"
CLIENT_CRT="${EASYRSA_DIR}/pki/issued/${CLIENT_NAME}.crt"
CLIENT_KEY="${EASYRSA_DIR}/pki/private/${CLIENT_NAME}.key"

ensure_pki() {
  if [[ ! -f "${CA_CRT}" ]]; then
    echo "==> Initializing PKI in ${EASYRSA_DIR}"
    if [[ ! -x "${EASYRSA_DIR}/easyrsa" ]]; then
      echo "EasyRSA not found. Install: apt install -y easy-rsa" >&2
      exit 1
    fi
    (
      cd "${EASYRSA_DIR}"
      ./easyrsa init-pki
      ./easyrsa build-ca nopass
      ./easyrsa gen-dh
      ./easyrsa build-server-full server nopass
    )
  fi

  if [[ ! -f "${CLIENT_CRT}" ]]; then
    echo "==> Creating benchmark client cert: ${CLIENT_NAME}"
    (
      cd "${EASYRSA_DIR}"
      ./easyrsa build-client-full "${CLIENT_NAME}" nopass
    )
  fi

  chmod 600 "${SERVER_KEY}" "${CLIENT_KEY}" 2>/dev/null || true
  chmod 644 "${CA_CRT}" "${SERVER_CRT}" "${DH_PEM}" "${CLIENT_CRT}" 2>/dev/null || true
}

write_server_conf() {
  local name="$1" proto="$2" port="$3" subnet_third="$4"
  local conf_path="${SERVER_DIR}/${name}.conf"
  local subnet="10.${subnet_third}.0.0"

  cat >"${conf_path}" <<EOF
# OpenVPN benchmark variant: ${name}
port ${port}
proto ${proto}
dev tun

ca ${CA_CRT}
cert ${SERVER_CRT}
key ${SERVER_KEY}
dh ${DH_PEM}

topology subnet
server ${subnet} 255.255.255.0
ifconfig-pool-persist ${LOG_DIR}/ipp-${name}.txt

data-ciphers AES-256-GCM
tls-version-min 1.2

verify-client-cert require
remote-cert-tls client

keepalive 10 120
persist-key
persist-tun

user nobody
group nogroup

status ${LOG_DIR}/openvpn-status-${name}.log
log-append ${LOG_DIR}/openvpn-${name}.log
verb 3

explicit-exit-notify 1
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 8.8.8.8"
EOF

  echo "${conf_path}"
}

write_client_ovpn() {
  local name="$1" proto="$2" port="$3"
  local out="${OUTPUT_DIR}/${name}.ovpn"

  cat >"${out}" <<EOF
client
dev tun
proto ${proto}
remote ${PUBLIC_IP} ${port}
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
cipher AES-256-GCM
auth SHA256
verb 3
# variant: ${name}

<ca>
$(cat "${CA_CRT}")
</ca>

<cert>
$(cat "${CLIENT_CRT}")
</cert>

<key>
$(cat "${CLIENT_KEY}")
</key>
EOF

  echo "${out}"
}

start_variant_service() {
  local name="$1"
  local unit="openvpn-server@${name}"

  if openvpn --config "${SERVER_DIR}/${name}.conf" --test-crypto >/dev/null 2>&1; then
    systemctl enable "${unit}" >/dev/null 2>&1 || true
    systemctl restart "${unit}"
    if systemctl is-active --quiet "${unit}"; then
      echo "    started ${unit}"
    else
      echo "    WARNING: ${unit} failed to start (port may be in use). Check: journalctl -u ${unit} -n 20"
    fi
  else
    echo "    WARNING: config test failed for ${name}"
  fi
}

write_manifest() {
  local manifest="${OUTPUT_DIR}/variants.manifest.tsv"
  {
    echo -e "name\tproto\tport\tpublic_ip\tclient_file\tserver_unit"
    local entry name proto port subnet_third
    for entry in "${VARIANTS[@]}"; do
      IFS='|' read -r name proto port subnet_third <<<"${entry}"
      echo -e "${name}\t${proto}\t${port}\t${PUBLIC_IP}\t${OUTPUT_DIR}/${name}.ovpn\topenvpn-server@${name}"
    done
  } >"${manifest}"
  echo "${manifest}"
}

ensure_pki

echo "==> Writing server + client variants"
MANIFEST="$(write_manifest)"
echo "    manifest: ${MANIFEST}"

for entry in "${VARIANTS[@]}"; do
  IFS='|' read -r name proto port subnet_third <<<"${entry}"
  echo "  -> ${name} (${proto}/${port})"
  write_server_conf "${name}" "${proto}" "${port}" "${subnet_third}" >/dev/null
  write_client_ovpn "${name}" "${proto}" "${port}" >/dev/null

  if [[ "${START_SERVICES}" == "1" ]]; then
    start_variant_service "${name}"
  fi
done

if [[ "${PACK_TARBALL}" == "1" ]]; then
  tarball="${OUTPUT_DIR}/openvpn-variants.tar.gz"
  tar -czf "${tarball}" -C "${OUTPUT_DIR}" \
    variants.manifest.tsv \
    $(for entry in "${VARIANTS[@]}"; do IFS='|' read -r name _ _ _ <<<"${entry}"; echo "${name}.ovpn"; done)
  echo "==> Packed: ${tarball}"
  echo "    Download: scp root@${PUBLIC_IP}:${tarball} ."
fi

echo
echo "Done. Client profiles in: ${OUTPUT_DIR}"
echo "Copy to your laptop and run: ./test-openvpn-variants.sh ${OUTPUT_DIR}"
echo
echo "Listening ports:"
ss -tulnp | grep -E 'openvpn|:1194|:443|:53|:8080' || true
