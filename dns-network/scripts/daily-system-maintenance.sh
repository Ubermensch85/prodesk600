#!/usr/bin/env bash
# =============================================================================
#  daily-system-maintenance.sh — Manutenzione e aggiornamento autonomo
#  Eseguito quotidianamente alle 04:00 via daily-system-maintenance.timer
#  Host: HP ProDesk 600 (Perugia — Locale) | Debian 13 Trixie
# =============================================================================
set -uo pipefail

# ── Identità Host & Configurazione ───────────────────────────────────────────
HOST_HEADER="🏛️ <b>PRODESK 600 — PERUGIA</b>  <code>[LOCALE]</code>"
SEP="━━━━━━━━━━━━━━━━━━━━━━"
ROUTER_IP="192.168.1.254"
VERIFY_SCRIPT="/home/ubermensch/verify.sh"
SYNC_SCRIPT="/home/ubermensch/prodesk600/sync.sh"
DNSPROXY_BIN="/usr/local/bin/dnsproxy"
LOCK_FILE="/run/daily-system-maintenance.lock"
LOG_TAG="system-maintenance"

exec 200>"$LOCK_FILE"
flock -n 200 || { logger -t "$LOG_TAG" "Manutenzione già in corso. Esco."; exit 0; }

# ── Credenziali Telegram ─────────────────────────────────────────────────────
for conf in "/etc/dns-guardian/telegram.conf" "/home/ubermensch/.config/dns-guardian/telegram.conf"; do
  if [[ -f "$conf" ]]; then
    # shellcheck source=/dev/null
    source "$conf"
    break
  fi
done

# ── Healthchecks.io ──────────────────────────────────────────────────────────
[[ -f "/etc/dns-guardian/healthchecks.conf" ]] && source "/etc/dns-guardian/healthchecks.conf"

hc_ping() {
  local url="${1:-}" suffix="${2:-}"
  [[ -n "$url" ]] && curl -fsS -m 10 --retry 3 -o /dev/null "${url}${suffix}" 2>/dev/null || true
}

html_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

send_telegram() {
  local msg="$1"
  if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
    logger -t "$LOG_TAG" "Credenziali Telegram mancanti, impossibile inviare notifica."
    return 1
  fi
  curl -s -m 10 -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${msg}" \
    --data-urlencode "parse_mode=HTML" > /dev/null 2>&1
}

# ── Raccolta Metriche Armonizzate ────────────────────────────────────────────
ping_avg() {
  local host="$1" timeout="${2:-2}" val
  val=$(ping -c 2 -W "$timeout" "$host" 2>/dev/null | awk -F'/' 'END{if ($5 != "") printf "%.1f", $5}')
  [[ -n "$val" ]] && echo "${val}ms" || echo "N/D"
}

get_pihole_stats() {
  local row total blocked pct total_fmt
  row=$(pihole-FTL sqlite3 -csv -noheader /etc/pihole/pihole-FTL.db \
    "SELECT COUNT(*), COALESCE(SUM(CASE WHEN status IN (1,4,5,6,7,8,9,10,11,15,16) THEN 1 ELSE 0 END), 0) FROM queries WHERE timestamp >= strftime('%s','now','-24 hours');" \
    2>/dev/null | tr -d '\r' || true)
  total="${row%%,*}"
  blocked="${row##*,}"
  if [[ "$total" =~ ^[0-9]+$ && "$total" -gt 0 ]]; then
    pct=$(awk -v b="${blocked:-0}" -v t="$total" 'BEGIN{printf "%.1f", (b*100)/t}')
    total_fmt=$(awk -v n="$total" 'BEGIN{s=sprintf("%d",n); while (s ~ /[0-9][0-9][0-9][0-9]/) sub(/[0-9][0-9][0-9](\.|$)/, ".&", s); print s}')
    echo "<code>${total_fmt}</code> query · <b>${pct}%</b> bloccate"
  else
    echo "attivo (0 query 24h)"
  fi
}

check_dnssec_status() {
  local ok_rc fail_rc
  ok_rc=$(dig @127.0.0.1 -p 53 sigok.verteiltesysteme.net +dnssec +time=2 +tries=1 2>/dev/null | grep -o "status: [A-Z]*" | awk '{print $2}' | head -n1)
  fail_rc=$(dig @127.0.0.1 -p 53 sigfail.verteiltesysteme.net +time=2 +tries=1 2>/dev/null | grep -o "status: [A-Z]*" | awk '{print $2}' | head -n1)
  if [[ "$ok_rc" == "NOERROR" && "$fail_rc" == "SERVFAIL" ]]; then
    echo "🟢 DNSSEC: <b>Valido</b>"
  else
    echo "⚠️ DNSSEC: <b>Anomalia</b>"
  fi
}

check_nts_status() {
  if command -v chronyc &>/dev/null; then
    local leap
    leap=$(chronyc tracking 2>/dev/null | awk -F': ' '/Leap status/{print $2}' | xargs)
    if [[ "$leap" != "Normal" ]]; then
      chronyc waitsync 10 0 0 3 >/dev/null 2>&1 || true
      leap=$(chronyc tracking 2>/dev/null | awk -F': ' '/Leap status/{print $2}' | xargs)
    fi
    [[ "$leap" == "Normal" ]] && echo "🟢 NTS: <b>Sync</b>" || echo "⚠️ NTS: <b>${leap:-N/D}</b>"
  else
    echo "⚪ NTS: <b>N/D</b>"
  fi
}

get_cpu_temp() {
  local raw=""
  for z in /sys/class/thermal/thermal_zone*; do
    if [[ -r "$z/type" && -r "$z/temp" ]]; then
      local t
      t=$(cat "$z/type" 2>/dev/null || true)
      if [[ "$t" == *"x86_pkg_temp"* || "$t" == *"coretemp"* || "$t" == *"acpitz"* ]]; then
        raw=$(cat "$z/temp" 2>/dev/null || true)
        break
      fi
    fi
  done
  [[ -z "$raw" && -r /sys/class/thermal/thermal_zone0/temp ]] && raw=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || true)
  [[ "$raw" =~ ^[0-9]+$ ]] && echo "$((raw / 1000))°C" || echo "N/D"
}

get_uptime_short() {
  awk '{
    d=int($1/86400); h=int(($1%86400)/3600); m=int(($1%3600)/60);
    if (d>0) printf "%dg %dh", d, h;
    else if (h>0) printf "%dh %dm", h, m;
    else printf "%dm", m;
  }' /proc/uptime 2>/dev/null || echo "N/D"
}

logger -t "$LOG_TAG" "Avvio manutenzione e aggiornamento autonomo giornaliero..."
hc_ping "${HC_DAILY_MAINT_URL:-}" "/start"

# Pre-flight check DNS prima di toccare il sistema
if ! dig @127.0.0.1 -p 53 cloudflare.com +short +time=2 +tries=1 >/dev/null 2>&1; then
  DATE=$(date '+%d/%m %H:%M')
  logger -t "$LOG_TAG" "ERRORE: Risoluzione DNS locale non funzionante prima dell'update. Aggiornamento annullato."
  send_telegram "${HOST_HEADER}
⚠️ <b>Manutenzione Annullata</b> · <i>${DATE}</i>
${SEP}
La catena DNS locale presenta anomalie prima dell'aggiornamento.
Nessuna modifica effettuata per sicurezza."
  hc_ping "${HC_DAILY_MAINT_URL:-}" "/fail"
  exit 1
fi

UPDATED_ITEMS=()
ERRORS=()

# 1. Aggiornamento Debian, Kernel, librerie e repo APT (Tailscale, Plex, ecc.)
export DEBIAN_FRONTEND=noninteractive
apt-get update -y > /dev/null 2>&1
UPGRADABLE=$(apt-get -s upgrade 2>/dev/null | grep -oP '^\d+(?=\s+(aggiornat[oi]|upgraded))' || echo "0")
if [[ "${UPGRADABLE:-0}" -gt 0 ]]; then
  if apt-get dist-upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" > /dev/null 2>&1; then
    UPDATED_ITEMS+=("Debian &amp; APT: <b>${UPGRADABLE}</b> pacchetti aggiornati")
  else
    ERRORS+=("Errore durante apt-get dist-upgrade")
  fi
  apt-get autoremove -y --purge > /dev/null 2>&1 || true
  apt-get autoclean -y > /dev/null 2>&1 || true
fi

# 2. Aggiornamento Pi-hole v6 (solo se necessario)
PIHOLE_BEFORE=$(pihole -v 2>/dev/null || true)
PIHOLE_NEEDS_UP=0
while read -r line; do
  cur=$(echo "$line" | grep -oP 'version is \K[^ ]+' || true)
  lat=$(echo "$line" | grep -oP '\(Latest: \K[^)]+' || true)
  if [[ -n "$cur" && -n "$lat" && "$cur" != "$lat" && "$lat" != "ERROR" ]]; then
    PIHOLE_NEEDS_UP=1
  fi
done <<< "$PIHOLE_BEFORE"
if [[ $PIHOLE_NEEDS_UP -eq 1 ]]; then
  if pihole -up > /dev/null 2>&1; then
    UPDATED_ITEMS+=("Pi-hole v6 aggiornato")
  else
    ERRORS+=("Errore durante aggiornamento Pi-hole")
  fi
fi

# 3. Aggiornamento AdGuard dnsproxy con verifica reale porta 5353 e rollback
CURRENT_DNSPROXY=$($DNSPROXY_BIN --version 2>/dev/null | awk '{print $3}' || echo "none")
LATEST_DNSPROXY=$(curl -fsSL --max-time 10 https://api.github.com/repos/AdguardTeam/dnsproxy/releases/latest 2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' || true)

if [[ -n "$LATEST_DNSPROXY" && "$LATEST_DNSPROXY" != "$CURRENT_DNSPROXY" ]]; then
  TMP_DIR=$(mktemp -d)
  URL="https://github.com/AdguardTeam/dnsproxy/releases/download/${LATEST_DNSPROXY}/dnsproxy-linux-amd64-${LATEST_DNSPROXY}.tar.gz"
  if curl -fsSL "$URL" -o "$TMP_DIR/dnsproxy.tar.gz" && tar -xzf "$TMP_DIR/dnsproxy.tar.gz" -C "$TMP_DIR"; then
    if "$TMP_DIR/linux-amd64/dnsproxy" --version > /dev/null 2>&1; then
      cp -p "$DNSPROXY_BIN" "${DNSPROXY_BIN}.bak" 2>/dev/null || true
      systemctl stop dnsproxy
      install -m 0755 "$TMP_DIR/linux-amd64/dnsproxy" "$DNSPROXY_BIN"
      systemctl start dnsproxy
      sleep 3
      if dig @127.0.0.1 -p 5353 cloudflare.com +short +time=2 +tries=1 >/dev/null 2>&1; then
        UPDATED_ITEMS+=("dnsproxy: <code>${CURRENT_DNSPROXY}</code> → <code>${LATEST_DNSPROXY}</code>")
        rm -f "${DNSPROXY_BIN}.bak"
      else
        ERRORS+=("dnsproxy ${LATEST_DNSPROXY} non risponde su :5353 — eseguito rollback a ${CURRENT_DNSPROXY}")
        systemctl stop dnsproxy
        cp -f "${DNSPROXY_BIN}.bak" "$DNSPROXY_BIN"
        systemctl start dnsproxy
        sleep 2
      fi
    else
      ERRORS+=("Binario dnsproxy scaricato non valido")
    fi
  else
    ERRORS+=("Download release dnsproxy fallito")
  fi
  rm -rf "$TMP_DIR"
fi

# 4. Aggiornamento yt-dlp se presente
if [[ -x /usr/local/bin/yt-dlp ]]; then
  YTDLP_OUT=$(/usr/local/bin/yt-dlp -U 2>&1 || true)
  if echo "$YTDLP_OUT" | grep -qi "Updated yt-dlp to"; then
    UPDATED_ITEMS+=("yt-dlp aggiornato")
  fi
fi

# 5. Verifica approfondita catena (verify.sh) e auto-healing
VERIFY_OUTPUT=$(bash "$VERIFY_SCRIPT" 2>&1)
VERIFY_EXIT=$?

if [[ $VERIFY_EXIT -ne 0 ]]; then
  logger -t "$LOG_TAG" "Anomalia rilevata dopo manutenzione. Tentativo auto-healing..."
  systemctl restart dnsproxy
  sleep 2
  systemctl restart pihole-FTL
  sleep 2
  if ! tailscale status >/dev/null 2>&1; then
    systemctl restart tailscaled
    sleep 2
  fi
  VERIFY_OUTPUT=$(bash "$VERIFY_SCRIPT" 2>&1)
  VERIFY_EXIT=$?
fi

# 6. Sincronizzazione configurazioni su GitHub
if [[ -x "$SYNC_SCRIPT" ]]; then
  COMMIT_MSG="Manutenzione automatica giornaliera: tutto aggiornato"
  if [[ ${#UPDATED_ITEMS[@]} -gt 0 ]]; then
    CLEAN_ITEMS=$(printf '%s; ' "${UPDATED_ITEMS[@]}" | sed -E 's/<[^>]+>//g; s/&amp;/\&/g; s/; $//')
    COMMIT_MSG="Manutenzione e aggiornamento autonomo: ${CLEAN_ITEMS}"
  fi
  sudo -u ubermensch "$SYNC_SCRIPT" "$COMMIT_MSG" > /dev/null 2>&1 || true
fi

# 7. Raccolta metriche e invio Report Telegram Armonizzato
DATE=$(date '+%d/%m %H:%M')
PING_ROUTER=$(ping_avg "$ROUTER_IP" 1)
PING_QUAD9=$(ping_avg "9.9.9.9" 2)
PING_CF=$(ping_avg "1.1.1.2" 2)
INSTALLED_DNSPROXY=$($DNSPROXY_BIN --version 2>/dev/null | awk '{print $3}' || echo "N/D")
TAILSCALE_IP=$(tailscale ip -4 2>/dev/null | head -n1 || echo "N/D")
TS_ICON="🟢"; tailscale status >/dev/null 2>&1 || TS_ICON="🔴"
PIHOLE_STATS=$(get_pihole_stats)
DNSSEC_STR=$(check_dnssec_status)
NTS_STR=$(check_nts_status)
CPU_TEMP=$(get_cpu_temp)
RAM_PCT=$(free -m | awk '/Mem:/ {printf "%d%%", ($3/$2)*100}')
DISK_PCT=$(df -h / | awk 'NR==2 {print $5}')
UPTIME_STR=$(get_uptime_short)

REBOOT_BLOCK=""
if [[ -f /var/run/reboot-required ]]; then
  REBOOT_BLOCK="
🔄 <b>Riavvio programmato</b> alle 04:30 (nuovo kernel/librerie)."
fi

if [[ $VERIFY_EXIT -ne 0 || ${#ERRORS[@]} -gt 0 ]]; then
  CLEAN=$(echo "$VERIFY_OUTPUT" | sed 's/\x1b\[[0-9;]*m//g')
  FAILS=$(html_escape "$(echo "$CLEAN" | grep "\[ FAIL \]" | sed 's/^[[:space:]]*//' | sed 's/\[ FAIL \] /❌ /')")
  ERR_TXT=""
  if [[ ${#ERRORS[@]} -gt 0 ]]; then
    ERR_TXT=$(printf "❌ %s\n" "${ERRORS[@]}")
  fi

  MSG="${HOST_HEADER}
🚨 <b>Manutenzione con Anomalie</b> · <i>${DATE}</i>
${SEP}
${ERR_TXT}${FAILS:+
${FAILS}}

⚡ Router <code>${PING_ROUTER}</code> · Quad9 <code>${PING_QUAD9}</code> · CF <code>${PING_CF}</code>
🖥️ CPU <code>${CPU_TEMP}</code> · RAM <code>${RAM_PCT}</code> · Disco <code>${DISK_PCT}</code>${REBOOT_BLOCK}"
  send_telegram "$MSG"
elif [[ ${#UPDATED_ITEMS[@]} -gt 0 || -n "$REBOOT_BLOCK" ]]; then
  if [[ ${#UPDATED_ITEMS[@]} -gt 0 ]]; then
    UPDATE_BLOCK=$(printf "• %s\n" "${UPDATED_ITEMS[@]}")
  else
    UPDATE_BLOCK="└ Tutti i pacchetti e componenti già aggiornati."
  fi

  MSG="${HOST_HEADER}
✅ <b>Manutenzione Giornaliera</b> · <i>${DATE}</i>
${SEP}

🔐 <b>Rete &amp; Sicurezza DNS</b>
├ 🟢 Pi-hole v6: ${PIHOLE_STATS}
├ 🟢 dnsproxy: <code>${INSTALLED_DNSPROXY}</code> (DoQ + DoH/H2)
├ ${DNSSEC_STR} · ${NTS_STR}
└ ${TS_ICON} Tailscale: <code>${TAILSCALE_IP}</code> (Exit Node)

⚡ <b>Latenze</b>
└ Router <code>${PING_ROUTER}</code> · Quad9 <code>${PING_QUAD9}</code> · CF <code>${PING_CF}</code>

🖥️ <b>Sistema</b>
└ CPU <code>${CPU_TEMP}</code> · RAM <code>${RAM_PCT}</code> · Disco <code>${DISK_PCT}</code> · Up <code>${UPTIME_STR}</code>

📦 <b>Aggiornamenti</b>
${UPDATE_BLOCK}${REBOOT_BLOCK}"
  send_telegram "$MSG"
else
  logger -t "$LOG_TAG" "Nessun aggiornamento né anomalia: notifica Telegram omessa (stato OK confermato via Healthchecks.io)."
fi

if [[ $VERIFY_EXIT -eq 0 && ${#ERRORS[@]} -eq 0 ]]; then
  hc_ping "${HC_DAILY_MAINT_URL:-}"
else
  hc_ping "${HC_DAILY_MAINT_URL:-}" "/fail"
fi

logger -t "$LOG_TAG" "Manutenzione completata con exit code $VERIFY_EXIT."
exit $VERIFY_EXIT
