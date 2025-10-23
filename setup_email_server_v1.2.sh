#!/usr/bin/env bash
# setup_email_server_v1.2.sh
# Minimal SMTP Outbound Server (Ubuntu/Debian)
# Postfix + Dovecot (SASL auth only) + OpenDKIM + Let's Encrypt
# FIXES: proper master.cf services, DKIM TXT extraction from default.txt, HOSTNAME_FQDN var
set -euo pipefail

log() { printf "\033[1;32m[INFO]\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m[WARN]\033[0m %s\n" "$*"; }
err()  { printf "\033[1;31m[ERR ]\033[0m %s\n" "$*" >&2; }

require_root() {
  if [ "$(id -u)" != "0" ]; then
    err "Run as root (sudo)."
    exit 1
  fi
}

ask() {
  local var="$1"; local prompt="$2"; local def="${3:-}"; local val
  if [ -n "${!var-}" ]; then
    echo "${!var}"
  else
    if [ -n "$def" ]; then
      read -rp "$prompt [$def]: " val
      echo "${val:-$def}"
    else
      read -rp "$prompt: " val
      echo "$val"
    fi
  fi
}

require_root

if ! grep -Eqi 'ubuntu|debian' /etc/os-release; then
  warn "This script was tested on Ubuntu 20.04/22.04/24.04 and Debian 11/12."
  read -rp "Continue anyway? (y/N): " yn
  [[ "${yn,,}" == "y" ]] || exit 1
fi

DOMAIN="$(ask DOMAIN 'Base domain (e.g., example.com)')"
HOSTNAME_FQDN="$(ask HOSTNAME_FQDN 'Server hostname FQDN' "mail.${DOMAIN}")"
ADMIN_EMAIL="$(ask ADMIN_EMAIL 'Admin email for Let’s Encrypt' "postmaster@${DOMAIN}")"
SMTP_USER="$(ask SMTP_USER 'SMTP username (linux user for auth)' 'sender')"
SMTP_PASS="$(ask SMTP_PASS 'SMTP password (stored locally)')"

if [[ -z "$DOMAIN" || -z "$HOSTNAME_FQDN" || -z "$ADMIN_EMAIL" || -z "$SMTP_USER" || -z "$SMTP_PASS" ]]; then
  err "Missing required inputs."
  exit 1
fi

log "Setting hostname to ${HOSTNAME_FQDN}"
hostnamectl set-hostname "$HOSTNAME_FQDN"

log "Updating packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get upgrade -y

log "Installing core packages"
apt-get install -y \
  postfix postfix-pcre libsasl2-modules \
  dovecot-core \
  opendkim opendkim-tools \
  certbot ufw ca-certificates curl

# Firewall openings
if command -v ufw >/dev/null 2>&1; then
  log "Configuring UFW rules (80/25/465/587)"
  ufw allow 80/tcp || true
  ufw allow 25/tcp || true
  ufw allow 465/tcp || true
  ufw allow 587/tcp || true
fi

# Let's Encrypt on :80 standalone
log "Requesting Let's Encrypt certificate for ${HOSTNAME_FQDN}"
systemctl stop postfix || true
certbot certonly --standalone -d "$HOSTNAME_FQDN" --agree-tos -m "$ADMIN_EMAIL" --non-interactive --no-eff-email || {
  err "Failed to obtain certificate for ${HOSTNAME_FQDN}. Ensure DNS A record points to this server and port 80 is reachable."
  exit 1
}
systemctl start postfix || true

CRT="/etc/letsencrypt/live/${HOSTNAME_FQDN}/fullchain.pem"
KEY="/etc/letsencrypt/live/${HOSTNAME_FQDN}/privkey.pem"
if [ ! -f "$CRT" ] || [ ! -f "$KEY" ]; then
  err "Certificate files not found at ${CRT} / ${KEY}"
  exit 1
fi

# OpenDKIM
log "Configuring OpenDKIM"
mkdir -p /etc/opendkim/keys/"$DOMAIN"
chown -R opendkim:opendkim /etc/opendkim
chmod go-rwx /etc/opendkim/keys

if [ ! -f "/etc/opendkim/keys/$DOMAIN/default.private" ]; then
  pushd /etc/opendkim/keys/"$DOMAIN" >/dev/null
  opendkim-genkey -s default -d "$DOMAIN"
  chown opendkim:opendkim default.private
  chmod 600 default.private
  popd >/dev/null
fi

cat >/etc/opendkim/KeyTable <<EOF
default._domainkey.$DOMAIN $DOMAIN:default:/etc/opendkim/keys/$DOMAIN/default.private
EOF

cat >/etc/opendkim/SigningTable <<EOF
*@${DOMAIN} default._domainkey.${DOMAIN}
EOF

cat >/etc/opendkim/TrustedHosts <<'EOF'
127.0.0.1
localhost
::1
EOF

# opendkim.conf tweaks
sed -i 's/^[#]*\s*Canonicalization.*/Canonicalization        relaxed\/simple/' /etc/opendkim.conf || true
sed -i 's/^[#]*\s*Mode.*/Mode                    sv/' /etc/opendkim.conf || true
sed -i 's/^[#]*\s*SubDomains.*/SubDomains              no/' /etc/opendkim.conf || true

# Socket for Postfix milters
if ! grep -q 'SOCKET=' /etc/default/opendkim 2>/dev/null; then
  cat >>/etc/default/opendkim <<'EOF'

# Postfix will use inet milter (localhost:12301)
SOCKET="inet:12301@localhost"
EOF
else
  sed -i 's|^SOCKET=.*|SOCKET="inet:12301@localhost"|' /etc/default/opendkim
fi

systemctl enable --now opendkim

# Dovecot (auth only)
log "Configuring Dovecot (auth socket only)"
mkdir -p /etc/dovecot/conf.d/

cat >/etc/dovecot/conf.d/10-master.conf <<'EOF'
service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0660
    user = postfix
    group = postfix
  }
}
EOF

if [ ! -f /etc/dovecot/conf.d/10-auth.conf ]; then
  cat >/etc/dovecot/conf.d/10-auth.conf <<'EOF'
disable_plaintext_auth = yes
auth_mechanisms = plain login
!include auth-system.conf.ext
EOF
else
  sed -i 's/^disable_plaintext_auth.*/disable_plaintext_auth = yes/' /etc/dovecot/conf.d/10-auth.conf || true
  if grep -q '^auth_mechanisms' /etc/dovecot/conf.d/10-auth.conf; then
    sed -i 's/^auth_mechanisms.*/auth_mechanisms = plain login/' /etc/dovecot/conf.d/10-auth.conf
  else
    echo 'auth_mechanisms = plain login' >> /etc/dovecot/conf.d/10-auth.conf
  fi
  if ! grep -q 'auth-system.conf.ext' /etc/dovecot/conf.d/10-auth.conf; then
    echo '!include auth-system.conf.ext' >> /etc/dovecot/conf.d/10-auth.conf
  fi
fi

systemctl enable --now dovecot

# Create system user for SMTP auth (nologin shell)
log "Creating SMTP auth user: ${SMTP_USER}"
if ! id -u "$SMTP_USER" >/dev/null 2>&1; then
  useradd -m -s /usr/sbin/nologin "$SMTP_USER"
fi
echo "$SMTP_USER:$SMTP_PASS" | chpasswd

# Postfix base config
log "Configuring Postfix (TLS, SASL, DKIM milter)"
postconf -e "myhostname = ${HOSTNAME_FQDN}"
postconf -e "mydomain = ${DOMAIN}"
postconf -e "myorigin = \$mydomain"
postconf -e 'inet_interfaces = all'
postconf -e 'inet_protocols = ipv4'
postconf -e 'mydestination ='
postconf -e 'relay_domains ='
postconf -e 'mynetworks = 127.0.0.0/8'
postconf -e 'smtpd_banner = $myhostname ESMTP'
postconf -e 'biff = no'
postconf -e 'append_dot_mydomain = no'
postconf -e 'readme_directory = no'

# TLS
postconf -e "smtpd_tls_cert_file = ${CRT}"
postconf -e "smtpd_tls_key_file = ${KEY}"
postconf -e 'smtpd_use_tls = yes'
postconf -e 'smtp_tls_security_level = may'
postconf -e 'smtpd_tls_security_level = may'
postconf -e 'smtpd_tls_auth_only = yes'
postconf -e 'smtpd_tls_mandatory_protocols = TLSv1.2, TLSv1.3'
postconf -e 'smtpd_tls_protocols = !SSLv2, !SSLv3, !TLSv1, !TLSv1.1'

# SASL via Dovecot
postconf -e 'smtpd_sasl_type = dovecot'
postconf -e 'smtpd_sasl_path = private/auth'
postconf -e 'smtpd_sasl_auth_enable = yes'

# Recipient restrictions
postconf -e 'smtpd_recipient_restrictions = permit_mynetworks, permit_sasl_authenticated, reject_unauth_destination'
postconf -e 'smtpd_helo_required = yes'

# DKIM milter
if ! postconf smtpd_milters | grep -q '12301'; then
  postconf -e 'smtpd_milters = inet:localhost:12301'
  postconf -e 'non_smtpd_milters = inet:localhost:12301'
fi
postconf -e 'milter_default_action = accept'
postconf -e 'milter_protocol = 2'

# Ensure submission (587) and smtps (465) entries in master.cf
MASTER_CF="/etc/postfix/master.cf"

ensure_service() {
  local name="$1"
  local block="$2"
  if ! grep -q "^[[:space:]]*${name}[[:space:]]\\+inet" "$MASTER_CF" 2>/dev/null; then
    printf "\n%s\n" "$block" >> "$MASTER_CF"
    log "Added master.cf block for ${name}"
  else
    log "master.cf already has ${name} service"
  fi
}

SUBMISSION_BLOCK='submission inet n       -       y       -       -       smtpd
  -o syslog_name=postfix/submission
  -o smtpd_tls_security_level=encrypt
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_recipient_restrictions=permit_sasl_authenticated,reject
  -o milter_macro_daemon_name=ORIGINATING'

SMTPS_BLOCK='smtps     inet n       -       y       -       -       smtpd
  -o syslog_name=postfix/smtps
  -o smtpd_tls_wrappermode=yes
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_recipient_restrictions=permit_sasl_authenticated,reject
  -o milter_macro_daemon_name=ORIGINATING'

ensure_service "submission" "$SUBMISSION_BLOCK"
ensure_service "smtps" "$SMTPS_BLOCK"

systemctl restart opendkim dovecot postfix

# DKIM TXT extraction from default.txt (produced by opendkim-genkey)
DKIM_TXT_FILE="/etc/opendkim/keys/${DOMAIN}/default.txt"
DKIM_VALUE=""
if [ -f "$DKIM_TXT_FILE" ]; then
  # Extract the p= value (strip quotes and semicolons)
  DKIM_VALUE="$(grep -o 'p=[^\";]*' "$DKIM_TXT_FILE" | head -n1 | sed 's/^p=//')"
fi

PUBIP="$(curl -4s https://ipv4.icanhazip.com || true)"
PUBIP="${PUBIP//$'\n'/}"

cat <<EOF

============================================================
 SMTP MINIMAL SERVER READY  🎉
============================================================

1) Publish these DNS records (adjust TTL low during setup):

A  : ${HOSTNAME_FQDN}  -> ${PUBIP:-YOUR_IPv4}
MX : ${DOMAIN}         -> ${HOSTNAME_FQDN} (priority 10)

SPF (TXT at ${DOMAIN}):
  v=spf1 a mx${PUBIP:+ ip4:${PUBIP}} ~all

DMARC (TXT at _dmarc.${DOMAIN}):
  v=DMARC1; p=none; rua=mailto:${ADMIN_EMAIL}

DKIM (TXT at default._domainkey.${DOMAIN}):
  v=DKIM1; k=rsa; p=${DKIM_VALUE:-PASTE_VALUE_FROM_/etc/opendkim/keys/${DOMAIN}/default.txt}

PTR/rDNS:
  Ask your IP provider to set rDNS of ${PUBIP:-YOUR_IP} -> ${HOSTNAME_FQDN}

2) Client/App SMTP settings:
   Host   : ${HOSTNAME_FQDN}
   Port   : 587 (STARTTLS) or 465 (SSL/TLS)
   User   : ${SMTP_USER}
   Pass   : (the one you set)
   From   : anything@${DOMAIN} (signed with DKIM)

3) Warm-up tips:
   - Start with 20–50 emails/day, increase gradually.
   - Keep bounces < 2% and complaints < 0.1%.
   - Use real, engaged recipients.

4) Renewals:
   - certbot.timer handles auto-renew. Check with: systemctl list-timers | grep certbot

Logs:
  - Postfix:  journalctl -u postfix -f
  - Dovecot:  journalctl -u dovecot -f
  - OpenDKIM: journalctl -u opendkim -f

Done.
============================================================
EOF
