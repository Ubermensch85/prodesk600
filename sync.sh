#!/usr/bin/env bash
# =============================================================================
#  sync.sh — Sincronizzazione automatica configurazioni ProDesk600 -> GitHub
# =============================================================================
set -e

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

echo "=== Sincronizzazione configurazioni HP ProDesk 600 ==="

# 1. Debian & Systemd
echo "[+] Copia configurazioni di sistema..."
cp /etc/systemd/system/dnsproxy.service "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/dnsproxy-tv.service "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/pihole-FTL.service.d/override.conf "$REPO_DIR/debian-system/systemd/pihole-FTL-override.conf" 2>/dev/null || true
cp /etc/systemd/system/dns-check.service "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/dns-check.timer "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/daily-system-maintenance.service "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/daily-system-maintenance.timer "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/healthchecks-heartbeat.service "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/healthchecks-heartbeat.timer "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/transmission-update-trackers.service "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/system/transmission-update-trackers.timer "$REPO_DIR/debian-system/systemd/" 2>/dev/null || true
cp /etc/systemd/journald.conf.d/00-log2ram.conf "$REPO_DIR/debian-system/systemd/journald-00-log2ram.conf" 2>/dev/null || true
cp /etc/dhcpcd.conf "$REPO_DIR/debian-system/network/" 2>/dev/null || true
mkdir -p "$REPO_DIR/debian-system/chrony"
cp /etc/chrony/conf.d/99-nts.conf "$REPO_DIR/debian-system/chrony/" 2>/dev/null || true
sudo ufw status verbose > "$REPO_DIR/debian-system/ufw/ufw-status.txt" 2>/dev/null || true
cp /home/ubermensch/ufw-setup.sh "$REPO_DIR/debian-system/ufw/" 2>/dev/null || true
sudo cat /etc/ufw/before.rules > "$REPO_DIR/debian-system/ufw/before.rules" 2>/dev/null || true

# Zsh (sanitizzato)
mkdir -p "$REPO_DIR/debian-system/zsh"
if [[ -f /home/ubermensch/.zshrc ]]; then
  sed -e 's/GEMINI_API_KEY=".*"/GEMINI_API_KEY="<REDACTED>"/' \
      /home/ubermensch/.zshrc > "$REPO_DIR/debian-system/zsh/.zshrc"
fi

# 2. DNS & Network
echo "[+] Copia stack DNS & dnsproxy..."
cp /etc/dnsproxy/config.yaml "$REPO_DIR/dns-network/dnsproxy/" 2>/dev/null || true

# Sanitizzazione Pi-hole
if [[ -f /etc/pihole/pihole.toml ]]; then
  sudo sed -e 's/pwhash = .*/pwhash = "<REDACTED>"/' \
           -e 's/totp_secret = .*/totp_secret = "<REDACTED>"/' \
           -e 's/app_pwhash = .*/app_pwhash = "<REDACTED>"/' \
           /etc/pihole/pihole.toml > "$REPO_DIR/dns-network/pihole/pihole.toml"
fi

# Esportazione liste e regole personalizzate Pi-hole (senza contatori/timestamp volatili)
if [[ -f /etc/pihole/gravity.db ]]; then
  sudo pihole-FTL sqlite3 -header -csv /etc/pihole/gravity.db \
    "SELECT id, enabled, type, address, comment FROM adlist ORDER BY id;" \
    > "$REPO_DIR/dns-network/pihole/adlists.csv"
  sudo pihole-FTL sqlite3 -header -csv /etc/pihole/gravity.db \
    "SELECT id, type, enabled, domain, comment FROM domainlist ORDER BY type, id;" \
    > "$REPO_DIR/dns-network/pihole/domainlist.csv"
fi

cp /home/ubermensch/verify.sh "$REPO_DIR/dns-network/scripts/" 2>/dev/null || true
cp /home/ubermensch/update-dnsproxy.sh "$REPO_DIR/dns-network/scripts/" 2>/dev/null || true

# Sanitizzazione Script Telegram
if [[ -f /usr/local/bin/dns-sentinel.sh ]]; then
  sed -e 's/BOT_TOKEN=".*"/BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-YOUR_BOT_TOKEN}"/' \
      -e 's/CHAT_ID=".*"/CHAT_ID="${TELEGRAM_CHAT_ID:-YOUR_CHAT_ID}"/' \
      /usr/local/bin/dns-sentinel.sh > "$REPO_DIR/dns-network/scripts/dns-sentinel.sh"
fi

if [[ -f /usr/local/bin/dns-report-telegram.sh ]]; then
  sed -e 's/BOT_TOKEN=".*"/BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-YOUR_BOT_TOKEN}"/' \
      -e 's/CHAT_ID=".*"/CHAT_ID="${TELEGRAM_CHAT_ID:-YOUR_CHAT_ID}"/' \
      /usr/local/bin/dns-report-telegram.sh > "$REPO_DIR/dns-network/scripts/dns-report-telegram.sh"
fi

if [[ -f /usr/local/bin/daily-system-maintenance.sh ]]; then
  sed -e 's/BOT_TOKEN=".*"/BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-YOUR_BOT_TOKEN}"/' \
      -e 's/CHAT_ID=".*"/CHAT_ID="${TELEGRAM_CHAT_ID:-YOUR_CHAT_ID}"/' \
      /usr/local/bin/daily-system-maintenance.sh > "$REPO_DIR/dns-network/scripts/daily-system-maintenance.sh"
fi

# 3. Multimedia Stack
echo "[+] Copia configurazioni multimedia (Samba, Transmission, Plex)..."
cp /etc/samba/smb.conf "$REPO_DIR/multimedia/samba/" 2>/dev/null || true

if [[ -f /var/lib/transmission-daemon/.config/transmission-daemon/settings.json ]]; then
  sudo sed -e 's/"rpc-password": .*/"rpc-password": "<REDACTED>",/' \
           /var/lib/transmission-daemon/.config/transmission-daemon/settings.json > "$REPO_DIR/multimedia/transmission/settings.json"
fi

cp /var/lib/transmission-daemon/torrent-done.sh "$REPO_DIR/multimedia/transmission/" 2>/dev/null || true
cp /usr/local/bin/update-transmission-trackers.py "$REPO_DIR/multimedia/transmission/" 2>/dev/null || true
cp /usr/local/bin/plex-media-watcher.py "$REPO_DIR/multimedia/plex/" 2>/dev/null || true
mkdir -p "$REPO_DIR/multimedia/jellyfin/ScheduledTasks"
sudo cp /etc/jellyfin/encoding.xml /etc/jellyfin/network.xml "$REPO_DIR/multimedia/jellyfin/" 2>/dev/null || true
sudo bash -c "cp /etc/jellyfin/ScheduledTasks/*.js '$REPO_DIR/multimedia/jellyfin/ScheduledTasks/'" 2>/dev/null || true
sudo chown -R ubermensch:ubermensch "$REPO_DIR/multimedia/jellyfin" 2>/dev/null || true
cp /usr/local/bin/sort-plex-media.py "$REPO_DIR/multimedia/scripts/" 2>/dev/null || true
cp /usr/local/bin/optimize-mkv-audio.py "$REPO_DIR/multimedia/scripts/" 2>/dev/null || true
cp /home/ubermensch/scaricamp3.sh "$REPO_DIR/multimedia/scripts/" 2>/dev/null || true

# 4. Git commit & push
git add .

if git diff --staged --quiet; then
  echo "✔ Nessuna modifica rilevata. Il repository è già allineato."
else
  echo "[+] Modifiche rilevate. Creazione commit..."
  COMMIT_MSG="${1:-Auto-backup configurazioni ProDesk600: $(date '+%Y-%m-%d %H:%M')}"
  git commit -m "$COMMIT_MSG"
  echo "[+] Esecuzione push su GitHub..."
  git push origin main
  echo "✔ Backup caricato con successo su GitHub!"
fi
