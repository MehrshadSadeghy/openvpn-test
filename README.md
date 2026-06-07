# OpenVPN variant benchmark scripts

Generate multiple OpenVPN profiles on the server and test which connects best with the best speed from your local machine.

## 1. Server — generate variants

On the VPN server (as root):

```bash
cd /root
# copy generate-openvpn-variants.sh to the server, then:
chmod +x generate-openvpn-variants.sh

# edit PUBLIC_IP if needed
PUBLIC_IP=144.31.167.163 ./generate-openvpn-variants.sh
```

This creates:

- Server configs: `/etc/openvpn/server/<variant>.conf`
- Client profiles: `/root/openvpn-variants/<variant>.ovpn`
- Archive: `/root/openvpn-variants/openvpn-variants.tar.gz`

Variants included:

| Profile   | Protocol | Port |
|-----------|----------|------|
| udp-1194  | UDP      | 1194 |
| tcp-443   | TCP      | 443  |
| udp-443   | UDP      | 443  |
| tcp-1194  | TCP      | 1194 |
| udp-53    | UDP      | 53   |
| tcp-8080  | TCP      | 8080 |

Each variant uses a separate VPN subnet so all can run at once.

Download to your laptop:

```bash
scp root@144.31.167.163:/root/openvpn-variants/openvpn-variants.tar.gz .
tar xzf openvpn-variants.tar.gz -C ./openvpn-variants
```

## 2. Local — test speed and ping

On your **local Linux machine** (not the server):

```bash
sudo apt install -y openvpn curl iproute2
chmod +x test-openvpn-variants.sh

./test-openvpn-variants.sh ./openvpn-variants
```

Options:

```bash
./test-openvpn-variants.sh ./openvpn-variants --ping-target 1.1.1.1
./test-openvpn-variants.sh ./openvpn-variants --skip-download
./test-openvpn-variants.sh ./openvpn-variants --output results.json
```

Results:

- Printed table sorted by download speed
- JSON file: `openvpn-benchmark-results.json`

## Important notes

1. **Test from the network your users use** (mobile data, filtered ISP). Results on Wi‑Fi vs mobile can differ a lot.
2. **Port 443** may conflict if nginx/apache already uses it — check `ss -tlnp | grep :443`.
3. Profiles that **fail to connect** usually mean the port/protocol is blocked, not that the config is wrong.
4. For restrictive networks, **V2Ray** in user-manager often works better than OpenVPN.
5. After you find the best variant, use that `proto` + `port` in your production `server.conf` and bot-generated profiles.

## Troubleshooting

Server variant won't start:

```bash
journalctl -u openvpn-server@tcp-443 -n 30 --no-pager
```

Local test fails immediately:

```bash
sudo openvpn --config ./openvpn-variants/udp-1194.ovpn --verb 4
```
