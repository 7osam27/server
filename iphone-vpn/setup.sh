#!/usr/bin/env bash
#
# iphone-vpn/setup.sh
#
# Self-hosted IKEv2 VPN for iPhone / iPad / Mac that uses Apple's BUILT-IN VPN
# client (Settings > VPN) - no App Store app. Every device gets its own
# certificate, packaged in a one-tap .mobileconfig profile.
#
#   Server : strongSwan (swanctl / charon-systemd), certificate authentication,
#            AES-256-GCM / SHA2-512 / ECP-384, NAT + TCP MSS clamping
#   Client : iOS / iPadOS / macOS native IKEv2, Connect-On-Demand
#
# Usage (as root):
#   setup.sh install [--host IP|FQDN] [--name DEVICE] [--dns IP,IP] [--pool CIDR]
#                    [--wan-if IFACE] [--no-ondemand]
#   setup.sh add <device> [--no-ondemand]     new device + profile
#   setup.sh remove <device>                  revoke a device (CRL)
#   setup.sh share <device> [--port 8080]     one-time download link / QR code
#   setup.sh list                             devices + who is connected
#   setup.sh status                           service, SAs, firewall rules
#   setup.sh uninstall [--purge]              roll everything back
#
# Tested on Ubuntu 24.04 LTS (strongSwan 5.9.13). Expected to work on
# Ubuntu 22.04 and Debian 12. Other distributions are not supported.

set -Eeuo pipefail
umask 077

readonly STATE_DIR=/etc/iphone-vpn
readonly CLIENT_DIR=$STATE_DIR/clients
readonly REVOKED_DIR=$STATE_DIR/revoked
readonly ENV_FILE=$STATE_DIR/vpn.env
readonly SWAN_DIR=/etc/swanctl
readonly SWAN_CONF=$SWAN_DIR/conf.d/iphone-vpn.conf
readonly FW_SCRIPT=/usr/local/sbin/iphone-vpn-firewall
readonly FW_UNIT=/etc/systemd/system/iphone-vpn-firewall.service
readonly SYSCTL_FILE=/etc/sysctl.d/99-iphone-vpn.conf
readonly CONN=iphone-vpn

readonly DEFAULT_POOL4=10.99.0.0/24
readonly DEFAULT_POOL6=fd99:99::/112
readonly DEFAULT_DNS=1.1.1.1,1.0.0.1

if [[ -f ${BASH_SOURCE[0]:-} ]]; then SELF=$(readlink -f "${BASH_SOURCE[0]}"); else SELF=setup.sh; fi

# --------------------------------------------------------------------- helpers

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

need_root() { [[ $EUID -eq 0 ]] || die "Run as root: sudo bash $SELF ..."; }

valid_ipv4() {
  local o
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do ((10#$o <= 255)) || return 1; done
}
valid_fqdn() { [[ $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }
valid_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]; }
uuid()       { tr '[:lower:]' '[:upper:]' </proc/sys/kernel/random/uuid; }

# run a command quietly, but show its output if it fails
quiet() {
  local out
  if ! out=$("$@" 2>&1); then
    printf '%s\n' "$out" >&2
    return 1
  fi
}

default_dev() { # default_dev 4|6 -> interface carrying the default route
  { ip -"$1" route show default 2>/dev/null || true; } |
    awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}'
}

detect_public_ip() {
  local url ip
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip=$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]') || continue
    if valid_ipv4 "$ip"; then echo "$ip"; return 0; fi
  done
  return 1
}

load_env() {
  [[ -f $ENV_FILE ]] || die "Not installed yet. Run: sudo bash $SELF install"
  # shellcheck source=/dev/null
  source "$ENV_FILE"
}

save_env() {
  {
    echo "# Managed by iphone-vpn setup.sh"
    printf 'HOST=%q\nVPN_ID=%q\nCA_CN=%q\nPOOL4=%q\nPOOL6=%q\nDNS=%q\n' \
      "$HOST" "$VPN_ID" "$CA_CN" "$POOL4" "$POOL6" "$DNS"
    printf 'WAN_IF=%q\nWAN6_IF=%q\nIPV6_TUNNEL=%q\nIPV6_NAT=%q\n' \
      "$WAN_IF" "$WAN6_IF" "$IPV6_TUNNEL" "$IPV6_NAT"
  } >"$ENV_FILE"
}

# ------------------------------------------------------------------ OS checks

detect_os() {
  local id like
  # shellcheck disable=SC1091
  id=$(. /etc/os-release && echo "${ID:-}")
  # shellcheck disable=SC1091
  like=$(. /etc/os-release && echo "${ID_LIKE:-}")
  case $id in
    ubuntu | debian) ;;
    *) [[ $like == *debian* ]] || die "Unsupported OS '$id'. Use Ubuntu 22.04/24.04 or Debian 12." ;;
  esac
  OS_ID=$id
  command -v systemctl >/dev/null || die "systemd is required"
}

install_packages() {
  if [[ ${IPHONE_VPN_SKIP_APT:-0} == 1 ]]; then return 0; fi
  say "Installing strongSwan and dependencies"
  export DEBIAN_FRONTEND=noninteractive
  quiet apt-get update -q
  if ! apt-cache show strongswan-swanctl >/dev/null 2>&1; then
    [[ $OS_ID == ubuntu ]] || die "Package strongswan-swanctl not found in your apt sources"
    say "Enabling the Ubuntu 'universe' repository"
    quiet apt-get install -y -q software-properties-common
    quiet add-apt-repository -y universe
    quiet apt-get update -q
  fi
  quiet apt-get install -y -q --no-install-recommends \
    strongswan-swanctl charon-systemd strongswan-pki libstrongswan-standard-plugins \
    openssl iptables iproute2 curl ca-certificates python3
  quiet apt-get install -y -q --no-install-recommends qrencode ||
    warn "qrencode unavailable - 'share' will print a link without a QR code"
}

check_conflicts() {
  if systemctl is-active --quiet strongswan-starter 2>/dev/null; then
    warn "Legacy strongswan-starter (ipsec.conf) is running - disabling it"
    systemctl disable --now strongswan-starter >/dev/null 2>&1 || true
  fi
  if ss -Hlunp 'sport = :500' 2>/dev/null | grep -v charon >/dev/null; then
    ss -Hlunp 'sport = :500' >&2 || true
    die "UDP 500 is used by another IPsec daemon (libreswan/racoon?). Remove it first."
  fi
}

# ------------------------------------------------------------------------ PKI

gen_key() {
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 \
    -pkeyopt ec_param_enc:named_curve -out "$1" 2>/dev/null
  chmod 600 "$1"
}

rand_serial() { echo "0x$(openssl rand -hex 16)"; }

create_ca() {
  local cnf
  cnf=$(mktemp)
  cat >"$cnf" <<EOF
[req]
distinguished_name = dn
prompt             = no
x509_extensions    = v3_ca
[dn]
O  = iphone-vpn
CN = $CA_CN
[v3_ca]
basicConstraints     = critical, CA:TRUE, pathlen:0
keyUsage             = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
EOF
  gen_key "$STATE_DIR/ca.key"
  quiet openssl req -x509 -new -config "$cnf" -key "$STATE_DIR/ca.key" -sha384 \
    -days 3650 -set_serial "$(rand_serial)" -out "$STATE_DIR/ca.crt"
  rm -f "$cnf"
}

# issue_cert <key> <out.crt> <CN> <extra extension lines>
issue_cert() {
  local key=$1 crt=$2 cn=$3 ext=$4 csr cnf
  csr=$(mktemp)
  cnf=$(mktemp)
  printf '[ext]\nbasicConstraints = critical, CA:FALSE\nkeyUsage = critical, digitalSignature\nsubjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid\n%s\n' \
    "$ext" >"$cnf"
  quiet openssl req -new -key "$key" -subj "/O=iphone-vpn/CN=$cn" -out "$csr"
  quiet openssl x509 -req -in "$csr" -CA "$STATE_DIR/ca.crt" -CAkey "$STATE_DIR/ca.key" \
    -set_serial "$(rand_serial)" -days 3650 -sha384 -extfile "$cnf" -extensions ext -out "$crt"
  rm -f "$csr" "$cnf"
  chmod 644 "$crt"
}

server_san() { if valid_ipv4 "$HOST"; then echo "IP:$HOST"; else echo "DNS:$HOST"; fi; }

create_server_cert() {
  gen_key "$STATE_DIR/server.key"
  # serverAuth + ikeIntermediate (1.3.6.1.5.5.8.2.2) for Apple IKEv2 clients
  issue_cert "$STATE_DIR/server.key" "$STATE_DIR/server.crt" "$HOST" \
    "extendedKeyUsage = serverAuth, 1.3.6.1.5.5.8.2.2
subjectAltName = $(server_san)"
}

server_cert_matches_host() {
  [[ -f $STATE_DIR/server.crt ]] || return 1
  local want
  want=$(server_san)
  want=${want/IP:/IP Address:}
  openssl x509 -in "$STATE_DIR/server.crt" -noout -ext subjectAltName 2>/dev/null |
    grep -xF "    $want" >/dev/null
}

client_id() { echo "$1@$VPN_ID"; }

create_client() {
  local name=$1 dir=$CLIENT_DIR/$1
  [[ ! -e $dir ]] || die "Device '$name' already exists (revoke it first: $SELF remove $name)"
  mkdir -p "$dir"
  gen_key "$dir/$name.key"
  issue_cert "$dir/$name.key" "$dir/$name.crt" "$name" \
    "extendedKeyUsage = clientAuth
subjectAltName = email:$(client_id "$name")"
  openssl rand -hex 12 >"$dir/p12.pass"
  # 3DES/SHA1 PKCS#12 encryption: the format iOS imports reliably
  quiet openssl pkcs12 -export -name "$name" -inkey "$dir/$name.key" -in "$dir/$name.crt" \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 \
    -passout "file:$dir/p12.pass" -out "$dir/$name.p12"
}

# --------------------------------------------------------- .mobileconfig file

make_profile() {
  local name=$1 ondemand=$2 dir=$CLIENT_DIR/$1
  local out=$dir/$name.mobileconfig ident="org.iphone-vpn.$VPN_ID.$name"
  local u_top u_vpn u_p12 u_ca p12_b64 ca_b64 pass od
  u_top=$(uuid) u_vpn=$(uuid) u_p12=$(uuid) u_ca=$(uuid)
  p12_b64=$(base64 -w0 "$dir/$name.p12")
  ca_b64=$(openssl x509 -in "$STATE_DIR/ca.crt" -outform der | base64 -w0)
  pass=$(<"$dir/p12.pass")
  echo "$ondemand" >"$dir/ondemand"

  if [[ $ondemand == 1 ]]; then
    # Wi-Fi: connect only once the network has real Internet access (lets you
    # log in to hotel/airport captive portals first). Cellular: always connect.
    od='<key>OnDemandEnabled</key>
        <integer>1</integer>
        <key>OnDemandRules</key>
        <array>
          <dict>
            <key>InterfaceTypeMatch</key>
            <string>WiFi</string>
            <key>URLStringProbe</key>
            <string>http://captive.apple.com/hotspot-detect.html</string>
            <key>Action</key>
            <string>Connect</string>
          </dict>
          <dict>
            <key>InterfaceTypeMatch</key>
            <string>Cellular</string>
            <key>Action</key>
            <string>Connect</string>
          </dict>
          <dict>
            <key>Action</key>
            <string>Ignore</string>
          </dict>
        </array>'
  else
    od='<key>OnDemandEnabled</key>
        <integer>0</integer>'
  fi

  cat >"$out" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadContent</key>
  <array>
    <dict>
      <key>IKEv2</key>
      <dict>
        <key>RemoteAddress</key>
        <string>$HOST</string>
        <key>RemoteIdentifier</key>
        <string>$HOST</string>
        <key>LocalIdentifier</key>
        <string>$(client_id "$name")</string>
        <key>AuthenticationMethod</key>
        <string>Certificate</string>
        <key>CertificateType</key>
        <string>ECDSA384</string>
        <key>PayloadCertificateUUID</key>
        <string>$u_p12</string>
        <key>ServerCertificateIssuerCommonName</key>
        <string>$CA_CN</string>
        <key>IKESecurityAssociationParameters</key>
        <dict>
          <key>EncryptionAlgorithm</key>
          <string>AES-256-GCM</string>
          <key>IntegrityAlgorithm</key>
          <string>SHA2-512</string>
          <key>DiffieHellmanGroup</key>
          <integer>20</integer>
          <key>LifeTimeInMinutes</key>
          <integer>1440</integer>
        </dict>
        <key>ChildSecurityAssociationParameters</key>
        <dict>
          <key>EncryptionAlgorithm</key>
          <string>AES-256-GCM</string>
          <key>IntegrityAlgorithm</key>
          <string>SHA2-512</string>
          <key>DiffieHellmanGroup</key>
          <integer>20</integer>
          <key>LifeTimeInMinutes</key>
          <integer>1440</integer>
        </dict>
        <key>EnablePFS</key>
        <integer>1</integer>
        <key>DeadPeerDetectionRate</key>
        <string>Medium</string>
        <key>DisableMOBIKE</key>
        <integer>0</integer>
        <key>DisableRedirect</key>
        <integer>1</integer>
        <key>EnableCertificateRevocationCheck</key>
        <integer>0</integer>
        <key>UseConfigurationAttributeInternalIPSubnet</key>
        <integer>0</integer>
        $od
      </dict>
      <key>IPv4</key>
      <dict>
        <key>OverridePrimary</key>
        <integer>1</integer>
      </dict>
      <key>PayloadDescription</key>
      <string>IKEv2 VPN to $HOST</string>
      <key>PayloadDisplayName</key>
      <string>VPN ($HOST)</string>
      <key>PayloadIdentifier</key>
      <string>$ident.vpn</string>
      <key>PayloadType</key>
      <string>com.apple.vpn.managed</string>
      <key>PayloadUUID</key>
      <string>$u_vpn</string>
      <key>PayloadVersion</key>
      <integer>1</integer>
      <key>UserDefinedName</key>
      <string>My VPN ($HOST)</string>
      <key>VPNType</key>
      <string>IKEv2</string>
    </dict>
    <dict>
      <key>Password</key>
      <string>$pass</string>
      <key>PayloadCertificateFileName</key>
      <string>$name.p12</string>
      <key>PayloadContent</key>
      <data>$p12_b64</data>
      <key>PayloadDescription</key>
      <string>Device certificate for $name</string>
      <key>PayloadDisplayName</key>
      <string>$name</string>
      <key>PayloadIdentifier</key>
      <string>$ident.identity</string>
      <key>PayloadType</key>
      <string>com.apple.security.pkcs12</string>
      <key>PayloadUUID</key>
      <string>$u_p12</string>
      <key>PayloadVersion</key>
      <integer>1</integer>
    </dict>
    <dict>
      <key>PayloadCertificateFileName</key>
      <string>ca.cer</string>
      <key>PayloadContent</key>
      <data>$ca_b64</data>
      <key>PayloadDescription</key>
      <string>Root CA of your VPN server</string>
      <key>PayloadDisplayName</key>
      <string>$CA_CN</string>
      <key>PayloadIdentifier</key>
      <string>$ident.ca</string>
      <key>PayloadType</key>
      <string>com.apple.security.root</string>
      <key>PayloadUUID</key>
      <string>$u_ca</string>
      <key>PayloadVersion</key>
      <integer>1</integer>
    </dict>
  </array>
  <key>PayloadDescription</key>
  <string>Native IKEv2 VPN - no app required.</string>
  <key>PayloadDisplayName</key>
  <string>My VPN - $name</string>
  <key>PayloadIdentifier</key>
  <string>$ident</string>
  <key>PayloadOrganization</key>
  <string>iphone-vpn</string>
  <key>PayloadRemovalDisallowed</key>
  <false/>
  <key>PayloadType</key>
  <string>Configuration</string>
  <key>PayloadUUID</key>
  <string>$u_top</string>
  <key>PayloadVersion</key>
  <integer>1</integer>
</dict>
</plist>
EOF
  if command -v python3 >/dev/null; then
    python3 -I -c 'import plistlib, sys; plistlib.load(open(sys.argv[1], "rb"))' "$out" ||
      die "Generated profile $out is not a valid plist"
  fi
}

rebuild_profiles() {
  local d n
  for d in "$CLIENT_DIR"/*/; do
    [[ -d $d ]] || continue
    n=$(basename "$d")
    make_profile "$n" "$(cat "$d/ondemand" 2>/dev/null || echo 1)"
    say "Rebuilt profile for '$n' - reinstall it on that device"
  done
}

# ------------------------------------------------------- server configuration

install_server_creds() {
  install -m 644 "$STATE_DIR/ca.crt" "$SWAN_DIR/x509ca/$CONN-ca.crt"
  install -m 644 "$STATE_DIR/server.crt" "$SWAN_DIR/x509/$CONN-server.crt"
  install -m 600 "$STATE_DIR/server.key" "$SWAN_DIR/private/$CONN-server.key"
  if [[ -f $STATE_DIR/crl.der ]]; then
    install -m 644 "$STATE_DIR/crl.der" "$SWAN_DIR/x509crl/$CONN.crl"
  fi
}

write_swanctl_conf() {
  local pools=$CONN-v4 ts=0.0.0.0/0 pool6=""
  if [[ $IPV6_TUNNEL == 1 ]]; then
    pools+=", $CONN-v6"
    ts+=", ::/0"
    pool6="
    # IPv6 is always tunnelled (no leak around the VPN). It is NATed out if
    # the server has IPv6, otherwise dropped so apps fall back to IPv4.
    $CONN-v6 {
        addrs = $POOL6
    }"
  fi
  cat >"$SWAN_CONF" <<EOF
# Managed by iphone-vpn setup.sh - re-run "setup.sh install" instead of editing.
connections {
    $CONN {
        version = 2
        # first proposal = exactly what the generated Apple profile offers
        proposals = aes256gcm16-prfsha512-ecp384, aes256gcm16-prfsha384-ecp384, aes256gcm16-prfsha256-ecp256
        pools = $pools
        send_cert = always
        unique = replace
        fragmentation = yes
        dpd_delay = 30s
        # longer than the client's 24 h lifetime, so the iPhone always rekeys first
        rekey_time = 25h
        local {
            auth = pubkey
            certs = $CONN-server.crt
            id = $HOST
        }
        remote {
            auth = pubkey
            cacerts = $CONN-ca.crt
            revocation = relaxed
        }
        children {
            $CONN {
                local_ts = $ts
                esp_proposals = aes256gcm16-ecp384, aes256gcm16-ecp256, aes256gcm16
                rekey_time = 25h
                dpd_action = clear
            }
        }
    }
}

pools {
    $CONN-v4 {
        addrs = $POOL4
        dns = ${DNS//,/, }
    }$pool6
}
EOF
}

write_sysctl() {
  {
    echo "# Managed by iphone-vpn setup.sh"
    echo "net.ipv4.ip_forward = 1"
    echo "net.ipv4.conf.all.accept_redirects = 0"
    echo "net.ipv4.conf.all.send_redirects = 0"
    echo "net.ipv4.conf.default.accept_redirects = 0"
    echo "net.ipv4.conf.default.send_redirects = 0"
    if [[ $IPV6_NAT == 1 ]]; then
      echo "# keep accepting router advertisements on the uplink once forwarding is on"
      echo "net/ipv6/conf/$WAN6_IF/accept_ra = 2"
      echo "net.ipv6.conf.all.forwarding = 1"
    fi
  } >"$SYSCTL_FILE"
  chmod 644 "$SYSCTL_FILE"
  quiet sysctl -p "$SYSCTL_FILE"
}

write_firewall() {
  cat >"$FW_SCRIPT" <<'EOF'
#!/usr/bin/env bash
# Managed by iphone-vpn setup.sh - firewall/NAT rules for the iPhone VPN.
# Usage: iphone-vpn-firewall up|down
# Rules are INSERTED at the top of each chain so they win over ufw / cloud
# image defaults (e.g. Oracle Cloud's trailing REJECT rules).
set -u
# shellcheck source=/dev/null
source /etc/iphone-vpn/vpn.env
action=${1:-up}
rc=0
TAG="-m comment --comment iphone-vpn"

# delete every rule tagged "iphone-vpn" (works even if the config changed)
flush_tagged() {
  local bin table line args
  for bin in iptables ip6tables; do
    command -v "$bin" >/dev/null || continue
    for table in filter nat mangle; do
      while read -r line; do
        read -ra args <<<"${line/#-A /-D }"
        "$bin" -w -t "$table" "${args[@]}" || true
      done < <("$bin" -w -t "$table" -S 2>/dev/null | grep -E -- '--comment "?iphone-vpn"?( |$)')
    done
  done
}

rule() { # rule iptables|ip6tables <table> <chain> <rule spec...>
  local bin=$1 table=$2 chain=$3
  shift 3
  "$bin" -w -t "$table" -I "$chain" 1 "$@" || rc=1
}

flush_tagged
[[ $action == up ]] || exit 0

# shellcheck disable=SC2086
{
  rule iptables filter INPUT -p udp -m multiport --dports 500,4500 $TAG -j ACCEPT
  rule iptables filter INPUT -p esp $TAG -j ACCEPT
  rule iptables filter FORWARD -s "$POOL4" -m policy --dir in --pol ipsec --proto esp $TAG -j ACCEPT
  rule iptables filter FORWARD -d "$POOL4" -m policy --dir out --pol ipsec --proto esp $TAG -j ACCEPT
  rule iptables nat POSTROUTING -s "$POOL4" -o "$WAN_IF" -m policy --dir out --pol none $TAG -j MASQUERADE
  rule iptables mangle FORWARD -s "$POOL4" -o "$WAN_IF" -p tcp -m policy --dir in --pol ipsec \
    -m tcp --tcp-flags SYN,RST SYN -m tcpmss --mss 1361:1536 $TAG -j TCPMSS --set-mss 1360
  rule iptables mangle FORWARD -d "$POOL4" -p tcp -m policy --dir out --pol ipsec \
    -m tcp --tcp-flags SYN,RST SYN -m tcpmss --mss 1361:1536 $TAG -j TCPMSS --set-mss 1360

  if [[ ${IPV6_NAT:-0} == 1 ]]; then
    rule ip6tables filter INPUT -p udp -m multiport --dports 500,4500 $TAG -j ACCEPT
    rule ip6tables filter FORWARD -s "$POOL6" -m policy --dir in --pol ipsec --proto esp $TAG -j ACCEPT
    rule ip6tables filter FORWARD -d "$POOL6" -m policy --dir out --pol ipsec --proto esp $TAG -j ACCEPT
    rule ip6tables nat POSTROUTING -s "$POOL6" -o "$WAN6_IF" -m policy --dir out --pol none $TAG -j MASQUERADE
    rule ip6tables mangle FORWARD -s "$POOL6" -o "$WAN6_IF" -p tcp -m policy --dir in --pol ipsec \
      -m tcp --tcp-flags SYN,RST SYN -m tcpmss --mss 1341:1536 $TAG -j TCPMSS --set-mss 1340
  elif [[ ${IPV6_TUNNEL:-0} == 1 ]] && command -v ip6tables >/dev/null; then
    rule ip6tables filter FORWARD -s "$POOL6" $TAG -j REJECT --reject-with icmp6-adm-prohibited
  fi
}
exit $rc
EOF
  chmod 755 "$FW_SCRIPT"

  cat >"$FW_UNIT" <<EOF
[Unit]
Description=iPhone VPN firewall/NAT rules
Wants=network-online.target
After=network-online.target ufw.service netfilter-persistent.service
Before=strongswan.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$FW_SCRIPT up
ExecStop=$FW_SCRIPT down

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$FW_UNIT"
}

start_services() {
  systemctl daemon-reload
  systemctl enable --quiet iphone-vpn-firewall
  # re-apply in case the pool / interface changed
  if systemctl is-active --quiet iphone-vpn-firewall; then
    systemctl stop iphone-vpn-firewall || true
  fi
  systemctl start iphone-vpn-firewall
  systemctl enable --quiet strongswan
  if systemctl is-active --quiet strongswan; then
    quiet swanctl --load-all --noprompt
  else
    systemctl restart strongswan
  fi
  swanctl --list-conns 2>/dev/null | grep "^$CONN:" >/dev/null ||
    die "strongSwan did not load the '$CONN' connection - check: journalctl -u strongswan"
}

terminate_client() { # close any live tunnel of this device
  local id uid
  id=$(client_id "$1")
  for uid in $(swanctl --list-sas --ike "$CONN" 2>/dev/null | awk -v id="'$id'" '
      /^[^ ]+: #[0-9]+,/ { split($2, a, /[#,]/); uid = a[2] }
      $1 == "remote" && $2 == id { print uid }'); do
    swanctl --terminate --ike-id "$uid" --force >/dev/null 2>&1 || true
  done
}

print_next_steps() {
  local name=$1 f=$CLIENT_DIR/$1/$1.mobileconfig
  cat <<EOF

====================================================================
  VPN for device '$name' is ready  (server $HOST, IKEv2)
====================================================================
  Profile: $f

  1) Cloud firewall / security group: allow INBOUND UDP 500 + UDP 4500.

  2) Put the profile on the iPhone - pick one:
     a) sudo bash $SELF share $name
        -> open the printed link in SAFARI on the iPhone (or scan the QR)
     b) scp root@$HOST:$f .
        -> AirDrop it, or mail it to yourself and tap the attachment

  3) iPhone: Settings -> "Profile Downloaded" -> Install -> passcode -> Install.
     Done. It appears under Settings -> VPN as "My VPN ($HOST)".
EOF
  if [[ $(cat "$CLIENT_DIR/$name/ondemand") == 1 ]]; then
    cat <<EOF
     Connect-On-Demand is ON: the VPN connects by itself on Wi-Fi and
     cellular. To pause it: Settings -> VPN -> (i) -> Connect On Demand off.
EOF
  fi
  echo
}

# -------------------------------------------------------------------- commands

cmd_install() {
  local host="" name=iphone dns="" pool4="" wan_if="" ondemand=1 fresh=0 rebuild=0
  while (($#)); do
    case $1 in
      --host) host=${2:?--host needs a value}; shift 2 ;;
      --name) name=${2:?--name needs a value}; shift 2 ;;
      --dns) dns=${2:?--dns needs a value}; shift 2 ;;
      --pool) pool4=${2:?--pool needs a value}; shift 2 ;;
      --wan-if) wan_if=${2:?--wan-if needs a value}; shift 2 ;;
      --no-ondemand) ondemand=0; shift ;;
      *) die "Unknown option: $1" ;;
    esac
  done
  need_root
  detect_os
  valid_name "$name" || die "Device name: letters, digits, '-' and '_' only (max 32)"

  HOST="" VPN_ID="" CA_CN="" POOL4="" POOL6="" DNS="" WAN_IF="" WAN6_IF="" IPV6_TUNNEL=0 IPV6_NAT=0
  if [[ -f $ENV_FILE ]]; then
    load_env
    say "Existing installation found - re-applying configuration (devices are kept)"
  else
    fresh=1
  fi

  install_packages
  check_conflicts

  # server address that goes into the profile
  if [[ -n $host ]]; then
    HOST=$host
  elif [[ -z $HOST ]]; then
    say "Detecting public IPv4 address"
    HOST=$(detect_public_ip) || die "Could not detect the public IP - pass --host <ip-or-dns-name>"
  fi
  valid_ipv4 "$HOST" || valid_fqdn "$HOST" || die "--host must be an IPv4 address or a DNS name"

  WAN_IF=${wan_if:-${WAN_IF:-$(default_dev 4)}}
  if [[ -z $WAN_IF ]] || ! ip link show "$WAN_IF" >/dev/null 2>&1; then
    WAN_IF=$(default_dev 4)
  fi
  [[ -n $WAN_IF ]] || die "No IPv4 default route found - pass --wan-if <interface>"

  # IPv6: tunnel it whenever the kernel has an IPv6 stack (prevents leaks);
  # NAT it out only if the server itself has global IPv6 connectivity.
  IPV6_TUNNEL=0
  [[ -d /proc/sys/net/ipv6 ]] && IPV6_TUNNEL=1
  WAN6_IF=$(default_dev 6)
  if [[ $IPV6_TUNNEL == 1 && -n $WAN6_IF ]] && ip -6 addr show dev "$WAN6_IF" scope global 2>/dev/null | grep inet6 >/dev/null; then
    IPV6_NAT=1
  else
    IPV6_NAT=0 WAN6_IF=""
  fi

  POOL4=${pool4:-${POOL4:-$DEFAULT_POOL4}}
  POOL6=${POOL6:-$DEFAULT_POOL6}
  DNS=${dns:-${DNS:-$DEFAULT_DNS}}
  [[ $POOL4 =~ ^[0-9.]+/[0-9]{1,2}$ ]] || die "--pool must look like 10.99.0.0/24"
  [[ $DNS =~ ^[0-9.,]+$ ]] || die "--dns must be IPv4 addresses separated by commas"
  [[ -n $VPN_ID ]] || VPN_ID="vpn-$(openssl rand -hex 4)"
  [[ -n $CA_CN ]] || CA_CN="iphone-vpn CA $VPN_ID"

  mkdir -p "$CLIENT_DIR" "$REVOKED_DIR"
  chmod 700 "$STATE_DIR"

  if [[ ! -f $STATE_DIR/ca.crt ]]; then
    say "Creating certificate authority"
    create_ca
  fi
  if ! server_cert_matches_host; then
    say "Issuing server certificate for $HOST"
    create_server_cert
    [[ $fresh == 1 ]] || rebuild=1
  fi
  save_env

  [[ $IPV6_TUNNEL == 1 ]] || warn "Kernel has no IPv6 stack - tunnel is IPv4-only"
  say "Configuring strongSwan, forwarding and NAT (uplink $WAN_IF${WAN6_IF:+, IPv6 via $WAN6_IF})"
  install_server_creds
  write_swanctl_conf
  write_sysctl
  write_firewall
  start_services

  [[ $rebuild == 1 ]] && rebuild_profiles

  if ! compgen -G "$CLIENT_DIR/*/" >/dev/null; then
    say "Creating device '$name'"
    create_client "$name"
    make_profile "$name" "$ondemand"
    print_next_steps "$name"
  else
    say "Done. Devices: $(find "$CLIENT_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f ' | sort)"
  fi
}

cmd_add() {
  local name=${1:-} ondemand=1
  [[ -n $name ]] || die "Usage: $SELF add <device-name> [--no-ondemand]"
  shift
  [[ ${1:-} == --no-ondemand ]] && ondemand=0
  need_root
  load_env
  valid_name "$name" || die "Device name: letters, digits, '-' and '_' only (max 32)"
  create_client "$name"
  make_profile "$name" "$ondemand"
  print_next_steps "$name"
}

cmd_remove() {
  local name=${1:-} dir crl_args out
  [[ -n $name ]] || die "Usage: $SELF remove <device-name>"
  need_root
  load_env
  dir=$CLIENT_DIR/$name
  [[ -d $dir ]] || die "No device named '$name'"
  crl_args=(--cacert "$STATE_DIR/ca.crt" --cakey "$STATE_DIR/ca.key" --lifetime 3650
    --reason superseded --cert "$dir/$name.crt" --outform der)
  [[ -f $STATE_DIR/crl.der ]] && crl_args+=(--lastcrl "$STATE_DIR/crl.der")
  pki --signcrl "${crl_args[@]}" >"$STATE_DIR/crl.new" 2>"$STATE_DIR/crl.err" || {
    cat "$STATE_DIR/crl.err" >&2
    die "Could not sign the revocation list"
  }
  mv "$STATE_DIR/crl.new" "$STATE_DIR/crl.der"
  rm -f "$STATE_DIR/crl.err"
  install -m 644 "$STATE_DIR/crl.der" "$SWAN_DIR/x509crl/$CONN.crl"
  quiet swanctl --load-creds --noprompt
  terminate_client "$name"
  mv "$dir" "$REVOKED_DIR/$name-$(date +%Y%m%d-%H%M%S)"
  say "Device '$name' revoked and disconnected. Also delete its profile on the device."
}

cmd_list() {
  need_root
  load_env
  local d n
  printf '%-20s %s\n' DEVICE "CERT EXPIRES"
  for d in "$CLIENT_DIR"/*/; do
    [[ -d $d ]] || continue
    n=$(basename "$d")
    printf '%-20s %s\n' "$n" "$(openssl x509 -in "$d/$n.crt" -noout -enddate | cut -d= -f2)"
  done
  echo
  echo "Connected now:"
  swanctl --list-sas --ike "$CONN" 2>/dev/null |
    awk '$1 == "remote" && $2 ~ /^\x27/ {
           id = $2; gsub(/\x27/, "", id); vip = ""
           for (i = 5; i <= NF; i++) vip = vip (vip == "" ? "" : " ") $i
           print "  " id "  from " $4 "  tunnel IP " vip }' || true
}

cmd_share() {
  local name=${1:-} port=8080 file token url
  [[ -n $name ]] || die "Usage: $SELF share <device-name> [--port N]"
  shift
  [[ ${1:-} == --port ]] && port=${2:?--port needs a value}
  [[ $port =~ ^[0-9]+$ ]] || die "Invalid port"
  need_root
  load_env
  file=$CLIENT_DIR/$name/$name.mobileconfig
  [[ -f $file ]] || die "No profile for '$name'"
  token=$(openssl rand -hex 16)
  url="http://$HOST:$port/$token/$name.mobileconfig"

  iptables -w -I INPUT 1 -p tcp --dport "$port" -m comment --comment iphone-vpn-share -j ACCEPT
  # shellcheck disable=SC2064
  trap "iptables -w -D INPUT -p tcp --dport $port -m comment --comment iphone-vpn-share -j ACCEPT 2>/dev/null || true" EXIT

  cat <<EOF

  One-time link (valid 10 minutes, stops after the iPhone downloads it):

    $url

  Open it in SAFARI on the iPhone (other browsers cannot install profiles).
  Your cloud firewall must allow inbound TCP $port for this to work.
  NOTE: plain HTTP - only use it on a network you trust; the link dies
  after one download. If in doubt, use scp + AirDrop/mail instead.

EOF
  if command -v qrencode >/dev/null; then qrencode -t ansiutf8 "$url"; fi
  echo "  Waiting for the download... (Ctrl+C to cancel)"

  python3 -I - "$file" "$token" "$port" <<'PY'
import http.server, os, sys, time

path, token, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
data = open(path, "rb").read()
fname = os.path.basename(path)
want = "/%s/%s" % (token, fname)
state = {"done": False}

class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "iphone-vpn"
    sys_version = ""

    def do_GET(self):
        if self.path != want:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/x-apple-aspen-config")
        self.send_header("Content-Disposition", 'attachment; filename="%s"' % fname)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)
        ua = self.headers.get("User-Agent", "")
        print("  downloaded by %s  [%s]" % (self.client_address[0], ua[:70]), flush=True)
        # link-preview bots (iMessage, WhatsApp...) do not consume the link
        if any(k in ua for k in ("iPhone", "iPad", "Macintosh")):
            state["done"] = True

    def log_message(self, *args):
        pass

srv = http.server.HTTPServer(("0.0.0.0", port), Handler)
srv.timeout = 1
deadline = time.time() + 600
try:
    while not state["done"] and time.time() < deadline:
        srv.handle_request()
except KeyboardInterrupt:
    pass
print("  Link closed." if state["done"] else "  Link expired / cancelled.", flush=True)
PY
}

cmd_status() {
  need_root
  load_env
  echo "Server address : $HOST   (pool $POOL4, DNS $DNS, uplink $WAN_IF)"
  echo "IPv6           : tunnelled=$IPV6_TUNNEL  NAT66=$IPV6_NAT"
  echo "strongSwan     : $(systemctl is-active strongswan 2>/dev/null || true)"
  echo "Firewall unit  : $(systemctl is-active iphone-vpn-firewall 2>/dev/null || true)"
  echo "IP forwarding  : $(sysctl -n net.ipv4.ip_forward)"
  echo
  swanctl --list-sas --ike "$CONN" 2>/dev/null || true
  echo "Firewall rules:"
  { iptables -S; iptables -t nat -S; iptables -t mangle -S; } 2>/dev/null | grep -- '--comment iphone-vpn' || true
}

cmd_uninstall() {
  need_root
  local purge=0
  [[ ${1:-} == --purge ]] && purge=1
  say "Removing VPN configuration"
  if [[ -f $ENV_FILE ]]; then load_env; fi
  systemctl disable --now iphone-vpn-firewall >/dev/null 2>&1 || true
  if [[ -x $FW_SCRIPT && -f $ENV_FILE ]]; then "$FW_SCRIPT" down || true; fi
  rm -f "$FW_UNIT" "$FW_SCRIPT" "$SYSCTL_FILE" "$SWAN_CONF" \
    "$SWAN_DIR/x509ca/$CONN-ca.crt" "$SWAN_DIR/x509/$CONN-server.crt" \
    "$SWAN_DIR/private/$CONN-server.key" "$SWAN_DIR/x509crl/$CONN.crl"
  systemctl daemon-reload
  if systemctl is-active --quiet strongswan; then systemctl restart strongswan || true; fi
  if [[ $purge == 1 ]]; then
    rm -rf "$STATE_DIR"
    say "Certificates and profiles deleted ($STATE_DIR)."
  else
    say "Certificates kept in $STATE_DIR (use --purge to delete them)."
  fi
  cat <<EOF
  - IP forwarding stays enabled until the next reboot.
  - Packages are still installed: apt purge strongswan-swanctl charon-systemd strongswan-pki
  - On the iPhone: Settings -> General -> VPN & Device Management -> remove the profile.
EOF
}

usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$SELF" 2>/dev/null || echo "Usage: setup.sh install|add|remove|share|list|status|uninstall"; }

main() {
  local cmd=${1:-help}
  shift || true
  case $cmd in
    install) cmd_install "$@" ;;
    add) cmd_add "$@" ;;
    remove | revoke) cmd_remove "$@" ;;
    share) cmd_share "$@" ;;
    list) cmd_list ;;
    status) cmd_status ;;
    uninstall) cmd_uninstall "$@" ;;
    help | -h | --help) usage ;;
    *) usage; exit 1 ;;
  esac
}

main "$@"
