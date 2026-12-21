#!/usr/bin/env bash
# =============================================================================
#  dns-sentinel.sh — Monitoraggio, Auto-Healing e Status Report (ProDesk 600)
#  Catena: Debian 13 -> Pi-hole v6 -> dnsproxy (DoQ/DoH-H2) -> Tailscale
#  Host: HP ProDesk 600 (Perugia — Locale) | ISP: Iliad FTTH EPON 5/900
# =============================================================================
set -uo pipefail

# ── Identità Host & Configurazione ───────────────────────────────────────────
HOST_HEADER="🏛️ <b>PRODESK 600 — PERUGIA</b>  <code>[LOCALE]</code>"
SEP="━━━━━━━━━━━━━━━━━━━━━━"
ROUTER_IP="192.168.1.254"
VERIFY_SCRIPT="/home/ubermensch/verify.sh"
STATE_DIR="/var/lib/misc"
UPDATE_STATE_FILE="${STATE_DIR}/dns-sentinel-state.json"
ALERT_STATE_FILE="/run/dns-sentinel-alert.state"
ALERT_COOLDOWN_SEC=3600

mkdir -p "$STATE_DIR"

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
    logger -t dns-sentinel "Credenziali Telegram mancanti, impossibile inviare notifica."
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

check_updates() {
  INSTALLED_DNSPROXY=$(/usr/local/bin/dnsproxy --version 2>/dev/null | awk '{print $3}' || echo "N/D")
  LATEST_DNSPROXY=$(curl -fsSL --max-time 5 https://api.github.com/repos/AdguardTeam/dnsproxy/releases/latest 2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' || true)

  PIHOLE_VERSIONS=$(pihole -v 2>/dev/null || true)
  PIHOLE_UPDATE=0
  while read -r line; do
    cur=$(echo "$line" | grep -oP 'version is \K[^ ]+' || true)
    lat=$(echo "$line" | grep -oP '\(Latest: \K[^)]+' || true)
    if [[ -n "$cur" && -n "$lat" && "$cur" != "$lat" && "$lat" != "ERROR" ]]; then
      PIHOLE_UPDATE=1
    fi
  done <<< "$PIHOLE_VERSIONS"

  TAILSCALE_IP=$(tailscale ip -4 2>/dev/null | head -n1 || echo "N/D")
  DEBIAN_UPDATES=$(apt-get -s upgrade 2>/dev/null | grep -oP '^\d+(?=\s+(aggiornat[oi]|upgraded))' || echo "0")
  REBOOT_REQUIRED=0
  [[ -f /var/run/reboot-required ]] && REBOOT_REQUIRED=1
}

benchmark_network() {
  PING_ROUTER=$(ping_avg "$ROUTER_IP" 1)
  PING_QUAD9=$(ping_avg "9.9.9.9" 2)
  PING_CF=$(ping_avg "1.1.1.2" 2)
}

check_gateway() {
  ping -c 1 -W 1 "$ROUTER_IP" >/dev/null 2>&1
}

check_wan() {
  ping -c 1 -W 2 9.9.9.9 >/dev/null 2>&1 || ping -c 1 -W 2 1.1.1.2 >/dev/null 2>&1
}

try_heal() {
  local reason="$1"
  logger -t dns-sentinel "Rilevata anomalia (${reason}). Avvio procedura di auto-healing..."
  systemctl restart dnsproxy
  sleep 2
  systemctl restart pihole-FTL
  sleep 2
  if ! tailscale status >/dev/null 2>&1; then
    systemctl restart tailscaled
    sleep 2
  fi
}

# ── Esecuzione Principale ────────────────────────────────────────────────────
ACTION="${1:---cron}"
DATE=$(date '+%d/%m %H:%M')

# Controllo preventivo Tailscale anche in esecuzione normale
TS_HEALED=0
if ! tailscale status >/dev/null 2>&1; then
  logger -t dns-sentinel "Tailscale disconnesso, tentativo ripristino..."
  systemctl restart tailscaled
  sleep 3
  if tailscale status >/dev/null 2>&1; then
    TS_HEALED=1
    send_telegram "${HOST_HEADER}
🔄 <b>Tailscale Ripristinato</b> · <i>${DATE}</i>
${SEP}
🔗 Nodo ProDesk nuovamente connesso alla mesh Tailscale."
  fi
fi

# Verifica completa catena DNS
OUTPUT=$(bash "$VERIFY_SCRIPT" 2>&1)
EXIT_CODE=$?
HEALED=0

if [[ $EXIT_CODE -ne 0 ]]; then
  if ! check_gateway; then
    logger -t dns-sentinel "Router Iliadbox (${ROUTER_IP}) non raggiungibile. Possibile riavvio router: skip auto-healing."
    exit 0
  fi
  if ! check_wan; then
    logger -t dns-sentinel "Connessione WAN FTTH assente (PON non allineato). In attesa di connettività."
    exit 0
  fi

  try_heal "Verifica fallita con codice $EXIT_CODE"
  OUTPUT=$(bash "$VERIFY_SCRIPT" 2>&1)
  EXIT_CODE=$?
  [[ $EXIT_CODE -eq 0 ]] && HEALED=1
fi

CLEAN=$(echo "$OUTPUT" | sed 's/\x1b\[[0-9;]*m//g')
check_updates
benchmark_network

# Gestione stato alert & notifiche
if [[ $EXIT_CODE -ne 0 ]]; then
  NOW=$(date +%s)
  SHOULD_ALERT=1
  if [[ -f "$ALERT_STATE_FILE" ]]; then
    LAST_ALERT=$(cat "$ALERT_STATE_FILE" 2>/dev/null || echo 0)
    if (( NOW - LAST_ALERT < ALERT_COOLDOWN_SEC )); then
      SHOULD_ALERT=0
    fi
  fi

  if [[ $SHOULD_ALERT -eq 1 ]]; then
    echo "$NOW" > "$ALERT_STATE_FILE"
    FAILS=$(html_escape "$(echo "$CLEAN" | grep "\[ FAIL \]" | sed 's/^[[:space:]]*//' | sed 's/\[ FAIL \] /❌ /')")
    WARNS=$(html_escape "$(echo "$CLEAN" | grep "\[ WARN \]" | sed 's/^[[:space:]]*//' | sed 's/\[ WARN \] /⚠️ /')")

    MSG="${HOST_HEADER}
🚨 <b>ALLERTA CRITICA DNS</b> · <i>${DATE}</i>
${SEP}
Auto-healing non riuscito.

${FAILS}${WARNS:+
${WARNS}}

⚡ Router <code>${PING_ROUTER}</code> · Quad9 <code>${PING_QUAD9}</code> · CF <code>${PING_CF}</code>
🔧 Verifica: <code>sudo systemctl status dnsproxy pihole-FTL</code>"
    send_telegram "$MSG"
  fi
  [[ "${ACTION:-}" == "--cron" ]] && hc_ping "${HC_DNS_SENTINEL_URL:-}" "/fail"
  exit $EXIT_CODE
fi

# Se c'era un alert attivo ora rientrato, o se auto-healing è riuscito
if [[ -f "$ALERT_STATE_FILE" ]]; then
  rm -f "$ALERT_STATE_FILE"
  send_telegram "${HOST_HEADER}
✅ <b>Catena DNS Ripristinata</b> · <i>${DATE}</i>
${SEP}
Tutti i servizi DNS (Pi-hole v6, dnsproxy, Tailscale) sono tornati operativi.
⚡ Router <code>${PING_ROUTER}</code> · Quad9 <code>${PING_QUAD9}</code> · CF <code>${PING_CF}</code>"
elif [[ $HEALED -eq 1 ]]; then
  send_telegram "${HOST_HEADER}
🔄 <b>Auto-Healing Riuscito</b> · <i>${DATE}</i>
${SEP}
Rilevata anomalia temporanea: <code>dnsproxy</code> e <code>pihole-FTL</code> riavviati e verificati con successo.
⚡ Router <code>${PING_ROUTER}</code> · Quad9 <code>${PING_QUAD9}</code> · CF <code>${PING_CF}</code>"
fi

# Digest programmato (Domenica ore 20) o report manuale (--report)
if [[ "$ACTION" == "--report" ]] || [[ $(date +%u) -eq 7 && $(date +%H) -eq 20 ]]; then
  PIHOLE_STATS=$(get_pihole_stats)
  DNSSEC_STR=$(check_dnssec_status)
  NTS_STR=$(check_nts_status)
  CPU_TEMP=$(get_cpu_temp)
  RAM_PCT=$(free -m | awk '/Mem:/ {printf "%d%%", ($3/$2)*100}')
  DISK_PCT=$(df -h / | awk 'NR==2 {print $5}')
  UPTIME_STR=$(get_uptime_short)
  TS_ICON="🟢"; tailscale status >/dev/null 2>&1 || TS_ICON="🔴"

  UPDATE_LINES=()
  if [[ -n "$LATEST_DNSPROXY" && "$LATEST_DNSPROXY" != "$INSTALLED_DNSPROXY" ]]; then
    UPDATE_LINES+=("• dnsproxy: nuova versione <code>${LATEST_DNSPROXY}</code> (attuale <code>${INSTALLED_DNSPROXY}</code>)")
  fi
  if [[ $PIHOLE_UPDATE -eq 1 ]]; then
    UPDATE_LINES+=("• Pi-hole v6: aggiornamento disponibile")
  fi
  if [[ "${DEBIAN_UPDATES:-0}" -gt 0 ]]; then
    UPDATE_LINES+=("• Debian: <b>${DEBIAN_UPDATES}</b> pacchetti in attesa (alle 04:00)")
  fi

  if [[ ${#UPDATE_LINES[@]} -eq 0 ]]; then
    UPDATE_BLOCK="└ Tutti i pacchetti e componenti già aggiornati."
  else
    UPDATE_BLOCK=$(printf "%s\n" "${UPDATE_LINES[@]}")
  fi

  REBOOT_BLOCK=""
  if [[ $REBOOT_REQUIRED -eq 1 ]]; then
    REBOOT_BLOCK="
🔄 <b>Riavvio programmato</b> alle 04:30 (nuovo kernel/librerie)."
  fi

  REPORT_TITLE="Report Settimanale"
  [[ "$ACTION" == "--report" ]] && REPORT_TITLE="Status Report"

  MSG="${HOST_HEADER}
✅ <b>${REPORT_TITLE}</b> · <i>${DATE}</i>
${SEP}

🔐 <b>Rete &amp; Sicurezza DNS</b>
├ 🟢 Pi-hole v6: ${PIHOLE_STATS}
├ 🟢 dnsproxy: <code>${INSTALLED_DNSPROXY}</code> (Quad9 DoH/H2)
├ ${DNSSEC_STR} · ${NTS_STR}
└ ${TS_ICON} Tailscale: <code>${TAILSCALE_IP}</code> (Exit Node)

⚡ <b>Latenze</b>
└ Router <code>${PING_ROUTER}</code> · Quad9 <code>${PING_QUAD9}</code> · CF <code>${PING_CF}</code>

🖥️ <b>Sistema</b>
└ CPU <code>${CPU_TEMP}</code> · RAM <code>${RAM_PCT}</code> · Disco <code>${DISK_PCT}</code> · Up <code>${UPTIME_STR}</code>

📦 <b>Aggiornamenti</b>
${UPDATE_BLOCK}${REBOOT_BLOCK}"
  send_telegram "$MSG"

elif [[ -n "$LATEST_DNSPROXY" && "$LATEST_DNSPROXY" != "$INSTALLED_DNSPROXY" ]]; then
  # Notifica aggiornamento dnsproxy una sola volta per versione
  if [[ ! -f "$UPDATE_STATE_FILE" ]] || ! grep -q "$LATEST_DNSPROXY" "$UPDATE_STATE_FILE"; then
    echo "{\"last_notified_dnsproxy\": \"$LATEST_DNSPROXY\"}" > "$UPDATE_STATE_FILE"
    MSG="${HOST_HEADER}
🔔 <b>Aggiornamento Disponibile</b> · <i>${DATE}</i>
${SEP}
📦 Componente: <b>AdGuard dnsproxy</b>
├ Versione attuale: <code>${INSTALLED_DNSPROXY}</code>
└ Nuova release: <code>${LATEST_DNSPROXY}</code>
ℹ️ Verrà applicato automaticamente con rollback alle 04:00."
    send_telegram "$MSG"
  fi
fi

[[ "${ACTION:-}" == "--cron" ]] && hc_ping "${HC_DNS_SENTINEL_URL:-}"
exit 0
