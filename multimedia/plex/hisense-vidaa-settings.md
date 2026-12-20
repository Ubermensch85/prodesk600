# Plex — Configurazione Ottimale Server & TV Hisense (VIDAA)

Documentazione delle impostazioni verificate per lo streaming locale tra **HP ProDesk 600 G3** (**Plex Free**, Intel Core i5-6500T, no hardware transcoding) e **TV Hisense `50A56FEVS_0010`** (`192.168.1.119`, OS **VIDAA**).

---

## 1. Contesto Tecnico & Diagnosi Misurata

Dai test reali su LAN Gigabit (`eno1` 1000 Mbps, latenza `~1,2 ms`, packet loss `< 0,01%`) è emerso che il collo di bottiglia non è la rete né il server, ma la **CPU/buffer TCP del player VIDAA** su MKV complessi in HTTPS (`TLS`):

| Modalità sull'app TV | Throughput misurato verso TV | Comportamento su 1080p pesanti (es. BluRay 13–18 GB) | Carico CPU ProDesk |
|---|---|---|---|
| **Riproduzione diretta (Direct Play): Sì** | `~18,4 Mbps` (`rwnd_limited: 96%`, `snd_wnd: 24 KB`) | Buffering ricorrente oltre i 17–18 Mbps su MKV multi-traccia | Minimo |
| **Riproduzione diretta: No + Flusso diretto (Direct Stream): Sì** | **`26–32 Mbps`** (picchi fino a **`50 Mbps`**) | **Fluido, zero buffering** (video copiato `-codec:0 copy`, invio HLS pulito con solo video + 1 traccia audio) | Molto basso |

---

## 2. Impostazioni App Plex su TV Hisense (VIDAA)

### Video
- **Qualità locale / Streaming domestico:** `Originale` / `Massima`
- **Massima qualità remota:** `Originale` / `Massima` *(in LAN non interviene perché il client è riconosciuto come `location=lan`)*
- **Riproduzione diretta (Direct Play):** **`No`** *(Disattivo — forza Direct Stream HLS, evitando il collo di bottiglia del demuxer MKV della TV)*
- **Flusso diretto (Direct Stream):** **`Sì`** *(Attivo — copia il video H.264 senza ricodificarlo sull'i5-6500T)*
- **Livello massimo H.264:** `4.1` o `5.1` (consigliato)

### Audio
- **Codec supportati / spunte:** **solo `AC3`** attivo *(lasciare spenti DTS / DTS-HD / EAC3 / TrueHD; lo script [`optimize-mkv-audio.py`](../scripts/optimize-mkv-audio.py) imposta già AC-3 come traccia italiana di default negli MKV)*

### Sottotitoli
- **Masterizza sottotitoli (Burn Subtitles):** **`Mai`** *(evita sempre la transcodifica video CPU su i5-6500T; gli `.srt` restano supportati senza transcoding. Passare a `Solo formati immagine` solo se servono sottotitoli PGS/VOBSUB forzati non visibili sulla TV)*

### Rete / Avanzate
- **Consenti connessioni non sicure:** `Sulla stessa rete`
- **Includi connessione IPv6:** **`No`** *(Disattivo — la TV `192.168.1.119` è intenzionalmente filtrata IPv4-only da [`dnsproxy-tv.service`](../../debian-system/systemd/dnsproxy-tv.service) e [`before.rules`](../../debian-system/ufw/before.rules) per evitare problemi IPv6 su VIDAA)*

---

## 3. Impostazioni Plex Media Server (ProDesk 600)

Parametri verificati attivi sul server (Plex Free su i5-6500T):
- **Rete → Connessioni sicure:** `Preferite` (`secureConnections = 1`), porta `32400/tcp` chiusa su WAN e aperta solo su LAN (`192.168.1.0/24`) e Tailscale (`tailscale0`).
- **Transcodificatore → Directory temporanea:** `/dev/shm/plex-transcode` (RAM `tmpfs`, 7,8 GB).
- **Transcodificatore → Qualità:** `Preferisci velocità maggiore` (`TranscoderQuality = 2`).
- **Transcodificatore → Preset x264:** `veryfast` (`TranscoderH264Preset = veryfast`, background `superfast`).
- **Transcodificatore → Buffer throttle:** `180` secondi (`TranscoderThrottleBuffer = 180`).

---

## 4. Linee Guida sui File 1080p

- **Ottimali (zero problemi):** file `1080p` **H.264 (`x264`)** WEB-DL o BluRay rip fino a **15–18 GB** (`<= 25 Mbps` medi) con audio **AC3 / EAC3 / AAC** e sottotitoli testuali **SRT**.
- **Da evitare se possibile:** **BluRay Remux integrali** (`25–35 GB`, picchi continui `35–40 Mbps`), video **10-bit** (`Hi10P` / `HEVC 10-bit` non nativi) e sottotitoli immagine (**PGS / VOBSUB**) che forzano la transcodifica video software via CPU.
- **Workaround rapido in caso di file anomalo:** abbassare temporaneamente la qualità nel player TV a `1080p – 12 Mbps` (o `10 Mbps`).
