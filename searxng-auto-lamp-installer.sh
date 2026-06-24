#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "[!] Run as root: sudo $0"
    exit 1
fi

read -rp "Enter domain or IP for SearXNG: " HOST
read -rp "Enter SSL email [admin@yourdomain.com]: " EMAIL

EMAIL="${EMAIL:-YOUREMAILADDRESS@GOESHEREFORTHESSLCERTRENEWALINFOMATION___IREALLYREALLYHOPEYOUREADTHISPARTANDDONTJUSTIGNOREIT__THATISWHYIMADETHISLINESOOOOOLONG}"
HOST="$(echo "${HOST}" | xargs)"

if [[ -z "${HOST}" ]]; then
    echo "[!] Domain or IP cannot be empty."
    exit 1
fi

INSTALL_DIR="/opt/searxng"
SEARXNG_PORT="8888"
INSTANCE_NAME="NAME_YOUR_SEARXNG_INSTANCE_HERE_AGAIN_CHANGE_THIS_TEXT"
SECRET_KEY="$(openssl rand -hex 32)"

if [[ "${HOST}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    IS_IP=true
    PUBLIC_SCHEME="http"
else
    IS_IP=false
    PUBLIC_SCHEME="https"
fi

BASE_URL="${PUBLIC_SCHEME}://${HOST}/"

echo "[*] Host: ${HOST}"
echo "[*] Base URL: ${BASE_URL}"

echo "[*] Updating packages..."
apt update

echo "[*] Installing dependencies..."
apt install -y \
    apache2 \
    certbot \
    python3-certbot-apache \
    docker.io \
    docker-compose-v2 \
    curl \
    openssl \
    ca-certificates

echo "[*] Starting Docker..."
systemctl enable --now docker

echo "[*] Preparing install directory..."
mkdir -p "${INSTALL_DIR}/searxng"

echo "[*] Writing docker-compose.yml..."
cat > "${INSTALL_DIR}/docker-compose.yml" <<EOF
services:
  searxng:
    image: searxng/searxng:latest
    container_name: searxng
    restart: unless-stopped
    ports:
      - "127.0.0.1:${SEARXNG_PORT}:8080"
    volumes:
      - ./searxng:/etc/searxng:rw
    environment:
      - SEARXNG_BASE_URL=${BASE_URL}
      - SEARXNG_SETTINGS_PATH=/etc/searxng/settings.yml
    depends_on:
      - valkey

  valkey:
    image: valkey/valkey:8-alpine
    container_name: searxng-valkey
    restart: unless-stopped
    volumes:
      - valkey-data:/data

volumes:
  valkey-data:
EOF

echo "[*] Writing SearXNG settings.yml..."
cat > "${INSTALL_DIR}/searxng/settings.yml" <<EOF
use_default_settings: true

general:
  instance_name: "${INSTANCE_NAME}"

search:
  safe_search: 0
  autocomplete: "google"
  formats:
    - html
    - json

server:
  secret_key: "${SECRET_KEY}"
  bind_address: "0.0.0.0"
  port: 8080
  base_url: "${BASE_URL}"
  image_proxy: true
  limiter: false

ui:
  static_use_hash: true

enabled_plugins:
  - 'Hash plugin'
  - 'Self Information'
  - 'Tracker URL remover'

valkey:
  url: valkey://valkey:6379/0
EOF

echo "[*] Starting SearXNG containers..."
cd "${INSTALL_DIR}"
docker compose down || true
docker compose pull
docker compose up -d

echo "[*] Waiting for SearXNG..."
sleep 8

if ! curl -fsS "http://127.0.0.1:${SEARXNG_PORT}/" >/dev/null; then
    echo "[!] SearXNG is not responding locally."
    echo "[*] Docker logs:"
    docker compose logs --tail=100
    exit 1
fi

echo "[*] Enabling Apache modules..."
a2enmod proxy proxy_http headers rewrite ssl >/dev/null

echo "[*] Removing conflicting default Apache site..."
a2dissite 000-default.conf >/dev/null 2>&1 || true

echo "[*] Writing Apache vhost..."
cat > /etc/apache2/sites-available/searxng.conf <<EOF
<VirtualHost *:80>
    ServerName ${HOST}

    ProxyPreserveHost On
    ProxyRequests Off

    RequestHeader set X-Forwarded-Proto "http"
    RequestHeader set X-Forwarded-Port "80"

    ProxyPass / http://127.0.0.1:${SEARXNG_PORT}/
    ProxyPassReverse / http://127.0.0.1:${SEARXNG_PORT}/

    ErrorLog \${APACHE_LOG_DIR}/searxng_error.log
    CustomLog \${APACHE_LOG_DIR}/searxng_access.log combined
</VirtualHost>
EOF

a2ensite searxng.conf >/dev/null

echo "[*] Validating Apache config..."
apachectl configtest

echo "[*] Reloading Apache..."
systemctl reload apache2

echo "[*] Testing HTTP reverse proxy..."
if ! curl -fsS "http://127.0.0.1/" >/dev/null; then
    echo "[!] Apache local reverse proxy test failed."
    apachectl -S
    exit 1
fi

if [[ "${IS_IP}" == "false" ]]; then
    echo "[*] Requesting Let's Encrypt SSL certificate..."

    certbot --apache \
        --non-interactive \
        --agree-tos \
        --redirect \
        -m "${EMAIL}" \
        -d "${HOST}"

    echo "[*] Reloading Apache after SSL..."
    systemctl reload apache2

    BASE_URL="https://${HOST}/"

    echo "[*] Updating SearXNG base_url to HTTPS..."
    sed -i "s|base_url: .*|base_url: \"${BASE_URL}\"|g" "${INSTALL_DIR}/searxng/settings.yml"
    sed -i "s|SEARXNG_BASE_URL=.*|SEARXNG_BASE_URL=${BASE_URL}|g" "${INSTALL_DIR}/docker-compose.yml"

    docker compose up -d
else
    echo "[*] IP address detected. Skipping Certbot."
fi

echo
echo "======================================================"
echo " SEARXNG INSTALL COMPLETE"
echo "======================================================"
echo "Public URL:"
echo "  ${BASE_URL}"
echo
echo "Open WebUI Search URL:"
echo "  ${BASE_URL}search?q=<query>"
echo
echo "Open WebUI JSON Test:"
echo "  ${BASE_URL}search?q=test&format=json"
echo
echo "Secret key:"
echo "  ${SECRET_KEY}"
echo
echo "Useful checks:"
echo "  docker ps"
echo "  apachectl -S"
echo "  curl -I http://127.0.0.1:${SEARXNG_PORT}"
echo "  curl -I ${BASE_URL}"
echo "======================================================"
