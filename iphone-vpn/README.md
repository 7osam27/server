# iphone-vpn: self-hosted VPN for iPhone, no app needed

One script turns a small Linux server into an **IKEv2/IPsec VPN that works with the VPN client already built into iOS** (Settings → VPN). Each device gets its own certificate inside a `.mobileconfig` profile: tap it, install it, done. You don't need an App Store app, a username or password, or any ads.

Works the same way on iPad and macOS.

## Why IKEv2 (and not the alternatives)

| Option | App needed on iPhone? | Verdict |
|---|---|---|
| **IKEv2/IPsec + profile** (this kit) | **No** (built into iOS) | Modern crypto, Connect-On-Demand, survives Wi-Fi ↔ cellular switching (MOBIKE), battery-friendly |
| WireGuard | Yes (WireGuard app) | Fastest, but needs an app |
| OpenVPN | Yes (OpenVPN Connect) | Needs an app; heavier |
| L2TP/IPsec, Cisco IPsec (IKEv1) | No | Legacy, weaker crypto. Avoid |

## Requirements

| Item | Requirement |
|---|---|
| Server | Any VPS with 1 vCPU / 512 MB+ RAM. **Ubuntu 24.04 LTS** (tested). Ubuntu 22.04 and Debian 12 are expected to work |
| Network | Public IPv4 on the server (cloud 1:1 NAT such as AWS/Oracle/GCP is fine; CGNAT home lines are not) |
| Firewall | Inbound **UDP 500** and **UDP 4500** allowed in the provider's cloud firewall / security group |
| Access | Root/sudo over SSH |
| iPhone | iOS 15+ recommended |

Pick the server location by goal: near you for privacy on public Wi-Fi, or in the target country for geo-restricted content.

## Quick start

```bash
# 1. on the server (as root)
scp setup.sh root@YOUR_SERVER:          # or download it there
ssh root@YOUR_SERVER
sudo bash setup.sh install              # auto-detects the public IP
#   options: --host vpn.example.com  --name iphone  --dns 9.9.9.9,149.112.112.112
#            --pool 10.99.0.0/24  --wan-if eth0  --no-ondemand

# 2. get the profile onto the phone (either one)
sudo bash setup.sh share iphone         # one-time link + QR code, open in SAFARI
#   or: scp root@YOUR_SERVER:/etc/iphone-vpn/clients/iphone/iphone.mobileconfig .
#       then AirDrop it / mail it to yourself and tap the attachment
```

3. On the iPhone: **Settings → Profile Downloaded → Install → passcode → Install**.
   The VPN now shows under **Settings → VPN**. iOS marks the profile as "Not Verified" because it is unsigned. That is expected.

**Connect-On-Demand** is on by default: the VPN connects automatically on cellular, and on Wi-Fi as soon as the network has real Internet access (so hotel/airport captive portals still work). To pause it, go to Settings → VPN → ⓘ → Connect On Demand. Use `--no-ondemand` for a profile you toggle manually.

## Commands

| Command | Purpose |
|---|---|
| `setup.sh install [opts]` | Install, or re-apply the config (safe to re-run; devices are kept) |
| `setup.sh add <device> [--no-ondemand]` | New device with its own certificate and profile |
| `setup.sh remove <device>` | Revoke a device (CRL) and drop its live tunnel |
| `setup.sh share <device> [--port 8080]` | Temporary download link + QR. Plain HTTP, random token, 10 min, closes after the iPhone downloads it. Needs inbound TCP on that port |
| `setup.sh list` | Devices, certificate expiry, who is connected now |
| `setup.sh status` | Service state, SAs, forwarding, firewall rules |
| `setup.sh uninstall [--purge]` | Roll everything back (`--purge` also deletes the CA and profiles) |

## What gets configured

| Area | Setting |
|---|---|
| IKE daemon | strongSwan `charon-systemd` + `swanctl` (`strongswan.service`) |
| Authentication | Mutual X.509 certificates, ECDSA P-384, private CA (10-year validity), one certificate per device |
| IKE SA | AES-256-GCM / PRF-HMAC-SHA2-512 / ECP-384 (DH 20), 24 h lifetime, client-driven rekey |
| Child SA | AES-256-GCM with PFS (ECP-384) |
| Tunnel | Full tunnel `0.0.0.0/0` (+ `::/0` if the kernel has IPv6), MOBIKE, IKE fragmentation, DPD 30 s |
| Client addresses | `10.99.0.0/24` (IPv6 `fd99:99::/112`), DNS 1.1.1.1 / 1.0.0.1 |
| NAT / firewall | iptables MASQUERADE to the uplink, TCP MSS clamp 1360, rules tagged `iphone-vpn`, inserted at the top of each chain (wins over ufw / Oracle Cloud defaults), restored at boot by `iphone-vpn-firewall.service` |
| Kernel | `/etc/sysctl.d/99-iphone-vpn.conf`: IPv4 forwarding, no ICMP redirects (IPv6 forwarding + `accept_ra=2` only when the server has IPv6) |

| Path | Contents |
|---|---|
| `/etc/iphone-vpn/` | CA, server key/cert, CRL, settings (`vpn.env`) |
| `/etc/iphone-vpn/clients/<device>/` | Device key/cert, `.p12`, **`.mobileconfig`** |
| `/etc/swanctl/conf.d/iphone-vpn.conf` | Generated strongSwan connection |
| `/usr/local/sbin/iphone-vpn-firewall` | Firewall/NAT rules (`up` / `down`) |

## Verification

```bash
sudo bash setup.sh status
swanctl --list-conns                 # connection "iphone-vpn" loaded
swanctl --list-sas                   # live tunnels (after the phone connects)
journalctl -u strongswan -f          # live IKE log while the phone connects
iptables -t nat -S | grep iphone-vpn # MASQUERADE rule present
```

On the iPhone, visit an IP-check site and confirm it shows the server's IP.

## Rollback

```bash
sudo bash setup.sh uninstall           # removes config, firewall rules, sysctl file, unit
sudo bash setup.sh uninstall --purge   # also deletes CA + all profiles (irreversible)
apt purge strongswan-swanctl charon-systemd strongswan-pki   # optional
```

On the iPhone: Settings → General → VPN & Device Management → profile → Remove Profile.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| iPhone shows "Connecting…" then fails, nothing in `journalctl -u strongswan` | UDP 500/4500 blocked: open them in the cloud firewall / security group (Oracle Cloud: VCN security list too) |
| "User authentication failed" | Profile from an old install, or the device was revoked: `setup.sh add` a new one and reinstall it |
| Server IP changed / moved to a DNS name | `setup.sh install --host NEW`. The server cert and all profiles are rebuilt; reinstall them |
| Connected but no Internet | `setup.sh status`: check forwarding = 1 and the MASQUERADE rule's uplink interface; use `--wan-if` on multi-NIC servers |
| Works on Wi-Fi, not on a specific network | That network blocks IPsec (some corporate/hotel networks). No fix on the server side |
| Profile won't install from a link | It must be opened in **Safari** (not Chrome, Telegram, etc.) |

## Security notes

- A `.mobileconfig` contains that device's private key **and** its password. Treat it like a password: don't post it anywhere and delete copies after installing. If one leaks, run `setup.sh remove <device>`.
- `share` uses plain HTTP with a one-time random URL. Prefer AirDrop or mail if the network path isn't trusted.
- The profile installs your private root CA. iOS uses it only to verify the VPN server. **Don't** enable it under Settings → General → About → Certificate Trust Settings. That switch isn't needed and would make it trusted for HTTPS.
- `/etc/iphone-vpn/ca.key` can issue new device certificates. Keep the server patched (`unattended-upgrades`) and SSH key-only.

## Known limitations

- IKEv2 uses well-known ports (UDP 500/4500) and is easy for national or corporate firewalls to detect and block. This kit is not a censorship-circumvention tool. Check local law where VPN use is regulated.
- If the server kernel has IPv6 disabled at boot (`ipv6.disable=1`), the tunnel is IPv4-only and the iPhone's native IPv6 traffic (on IPv6 cellular networks) may bypass the VPN.
- With Connect-On-Demand on, if the server goes down the phone keeps retrying. Turn On-Demand off in the meantime.

## How this was tested

On Ubuntu 24.04 (strongSwan 5.9.13), I ran the script against a simulated iPhone in a separate network namespace. The client was built only from the generated `.mobileconfig` (its `.p12`, CA, identities and the exact iOS IKE/ESP parameters). Checks that passed:

- IKE_SA with AES-256-GCM / SHA2-512 / ECP-384
- PFS rekey with ECP-384
- Virtual-IP + DNS assignment
- NATed traffic to an "internet" namespace
- Second device
- Revocation of a live device
- Rejection of a forged certificate from a rogue CA
- One-time share link
- Re-running `install`
- `--host` change with profile rebuild
- Full `uninstall`

Profile keys and values were checked against Apple's published device-management schema (`com.apple.vpn.managed`, `com.apple.security.pkcs12`, `com.apple.security.root`).

Not covered: a physical iPhone, and the kernel ESP data path. The lab kernel had no ESP, so strongSwan's userspace ESP was used there; production uses the kernel XFRM path with the standard strongSwan NAT/policy rules.
