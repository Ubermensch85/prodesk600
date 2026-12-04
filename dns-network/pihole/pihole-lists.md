# Pi-hole v6 — Liste di Blocco e Regole Personalizzate

Questo documento descrive le adlist e le eccezioni DNS configurate in `/etc/pihole/gravity.db`.
I dump aggiornati vengono esportati automaticamente da `sync.sh` (senza contatori o timestamp volatili) nei file:
- [`adlists.csv`](./adlists.csv)
- [`domainlist.csv`](./domainlist.csv)

---

## 1. Adlist Attive (Formato Adblock nativo Pi-hole v6)

Vengono utilizzate esclusivamente **2 liste HaGeZi** in formato `adblock/` (`||domain^`), che copre nativamente anche i sottodomini con minimo impatto su memoria e tempi di aggiornamento:

| Lista | URL | Scopo |
| :--- | :--- | :--- |
| **HaGeZi Multi PRO** | `https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/adblock/pro.txt` | Blocco bilanciato di pubblicità, tracker, telemetria e domini malevoli senza compromettere la navigazione quotidiana. |
| **HaGeZi TIF Medium** | `https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/adblock/tif.medium.txt` | Threat Intelligence Feeds (malware, phishing, C2, domini malevoli) a integrazione locale di Quad9 e Cloudflare Security su `dnsproxy`. |

---

## 2. Regole Personalizzate (`domainlist`)

### Exact Allow (`type = 0`)
| Dominio | Motivo |
| :--- | :--- |
| `cdnb.mediasetinfinity.mediaset.it` | **Fix Mediaset Infinity (`PLAYBACK-AV--1000` su iOS)**: il dominio CDN balancer punta via CNAME a `gnsnpaw.com` (NPAW/Youbora), bloccato da HaGeZi Multi PRO tramite deep CNAME inspection. L'eccezione puntuale sblocca lo stream senza aprire `gnsnpaw.com` globalmente. |
| `dpm.demdex.net` | Adobe Audience Manager (eccezione mirata su `demdex.net`). |
| `adobedc.demdex.net` | Adobe Experience Cloud (eccezione mirata su `demdex.net`). |
| `gslb-2.demdex.net` | Adobe Audience Manager GSLB (eccezione mirata su `demdex.net`). |
| `firebase-settings.crashlytics.com` | Firebase Crashlytics (configurazione app). |
| `crashlyticsreports-pa.googleapis.com` | Firebase Crashlytics (invio report). |
| `firebaselogging-pa.googleapis.com` | Firebase Logging (telemetria app). |
| `sentry.io` | Sentry error tracking (compatibilità app/siti). |
| `webanalytics.regione.umbria.it` | Analytics portale Regione Umbria. |

### Exact Deny (`type = 1`)
| Dominio | Motivo |
| :--- | :--- |
| `nrdp.nccp.netflix.com` | Blocco endpoint Netflix (NRDP/NCCP). |

### Regex Allow (`type = 2`)
| Regex | Motivo |
| :--- | :--- |
| `(\.\|^)online-metrix\.net$` | ThreatMetrix antifrode bancario e pagamenti (Poste/banche). |
| `(\.\|^)app-measurement\.com$` | Google Analytics for Firebase (compatibilità app). |
| `(\.\|^)app-analytics-services\.com$` | Google App Analytics Services (compatibilità app). |

---

## 3. Storico Interventi Principali

- **2026-11-30**: Pulizia `domainlist` (rimozione 15 regole tra duplicati, contraddizioni su `demdex.net`/`online-metrix.net`/`netflix` e whitelist inattive non più presenti in gravity), aggiunta commenti descrittivi su tutte le regole rimanenti e aggiunta esportazione CSV in `sync.sh`.
- **2026-12-04**: Aggiunta eccezione `cdnb.mediasetinfinity.mediaset.it` per risolvere l'errore di riproduzione `PLAYBACK-AV--1000` sull'app Mediaset Infinity (iOS) causato dal blocco CNAME su `gnsnpaw.com`.
