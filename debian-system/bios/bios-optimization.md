# HP ProDesk 600 G3 DM — Audit e Ottimizzazione BIOS/UEFI

Questo documento registra il baseline del firmware, le ottimizzazioni BIOS/UEFI applicate da Linux tramite il driver kernel `hp-bioscfg` (`/sys/class/firmware-attributes/hp-bioscfg/attributes/`) e il dump completo sanitizzato in [`bios-dump.txt`](./bios-dump.txt).

> **Nota applicativa**: Le modifiche scritte tramite `hp-bioscfg` vengono salvate nella NVRAM del BIOS e diventano effettive al **riavvio successivo**.

---

## 1. Baseline Hardware & Firmware

| Componente | Valore rilevato |
|---|---|
| **Modello** | HP ProDesk 600 G3 DM (Scheda madre `829E`, KBC `06.29`, Super I/O `6.2.29`) |
| **BIOS** | `P22 Ver. 02.50` (`07/14/2024`) |
| **Intel ME Firmware** | `11.8.50.3425` |
| **CPU** | Intel Core i5-6500T @ 2.50 GHz (4C/4T, 35 W TDP, Microcode `0xF0`, C-state fino a `C8`, ~26 °C in idle) |
| **RAM** | 16 GB DDR4-2133 (1×16 GB su `DIMM3`, single channel) |
| **Storage interno** | WD PC SN740 NVMe 256 GB (`nvme0n1`), nessun disco SATA collegato |
| **Modalità Boot** | UEFI puro (`\EFI\debian\shimx64.efi`), Legacy disabilitato, Fast Boot attivo |

---

## 2. Ottimizzazioni applicate via `hp-bioscfg`

| Attributo BIOS | Prima | Dopo | Motivazione |
|---|---|---|---|
| `After Power Loss` | `Previous State` | **`Power On`** | Server 24/7 collegato alla stessa presa elettrica dell'Iliadbox: garantisce la riaccensione automatica dopo qualsiasi blackout. |
| `PCI Express Power Management` | `Enable` | **`Disable`** | Risolve gli errori PCIe AER (`Correctable`, Physical/Data Link Layer) rilevati in `dmesg` tra il root port Q270 (`00:1d.0`) e l'SSD NVMe Gen4 `WD PC SN740` (`02:00.0`). |
| `Active Management (AMT)` | `Enable` | **`Disable`** | Riduce l'overhead del Management Engine e chiude la superficie d'attacco out-of-band (gestione remota già coperta da SSH + Tailscale). |
| `SATA1` | `Enable` | **`Disable`** | Nessun disco SATA interno collegato (lo storage multimediale è esterno USB): velocizza il POST e spegne il controller `00:17.0`. |
| `Audio Device` | `Enable` | **`Disable`** | Server headless (`Internal Speakers` già disabilitato): spegne il controller `00:1f.3 Intel PCH HD Audio`. |
| `Wake on WLAN` | `Enable` | **`Disable`** | Server connesso esclusivamente via Ethernet (`eno1`). |
| `Wireless Manageability` | `Enable` | **`Disable`** | Inutilizzato in assenza di gestione wireless/AMT. |
| `Update BIOS via Network` | `Enable` | **`Disable`** | Non utilizzato su Debian; riduce l'esposizione di rete in fase pre-boot. |
| `Prompt on Memory Size Change` | `Enable` | **`Disable`** | Evita blocchi al POST in attesa di `F1` su server headless in caso di futuri upgrade RAM. |

---

## 3. Impostazioni da disabilitare manualmente da BIOS (`F10`)

I seguenti due attributi contengono il carattere `/` nel nome WMI nativo HP (`M.2 WLAN/BT` e `M.2 USB / Bluetooth`), che il driver Linux `hp-bioscfg` trasforma in `!` causando l'errore WMI `0x4 (Invalid command type)` in scrittura:

| Attributo BIOS | Stato attuale | Azione consigliata al prossimo accesso fisico (`F10`) |
|---|---|---|
| `M.2 WLAN/BT` (`01:00.0 Intel Wireless 7265`) | `Enable` | Impostare su **`Disable`** (*Advanced → Built-In Device Options / Port Options*) per risparmiare ~1–2 W e spegnere la radio Wi-Fi. |
| `M.2 USB / Bluetooth` (`USB 8087:0a2a`) | `Enable` | Impostare su **`Disable`** nello stesso menu per spegnere il modulo Bluetooth inutilizzato. |

---

## 4. Impostazioni mantenute intenzionalmente

- **`Extended Idle Power States = Enable`**, **`Runtime Power Management = Enable`**, **`Turbo-boost = Enable`**, **`Multi-processor = Enable`**: garantiscono consumi minimi in idle (stato `C8`) e massima reattività su picchi (transcodifica / query DNS).
- **`Video Memory Size = 32 MB`**: ottimale per `i915` su Linux (allocazione dinamica memoria condivisa; GuC e HuC per QuickSync risultano caricati e autenticati).
- **`Wake On LAN = Boot to Hard Drive`** (`S5 Maximum Power Savings = Disable`): mantenuto come paracadute per accensione da LAN/Iliadbox in caso di spegnimento.
- **`Virtualization Technology (VTx) = Enable`** e **`VT-d = Enable`**: mantenuti attivi per compatibilità futura con container/VM e isolamento DMA.
- **`Configure Legacy Support and Secure Boot = Legacy Support Disable and Secure Boot Disable`**: mantenuto invariato per evitare rischi di mancato boot su server headless remoto.
- **`USB Storage Boot = Enable`**: mantenuto per eventuale recovery di emergenza da chiavetta (con `HDD:M.2:1` comunque primo in `UEFI Boot Order`).

---

## 5. Comandi utili (`hp-bioscfg`)

### Verifica stato di un attributo
```bash
cat "/sys/class/firmware-attributes/hp-bioscfg/attributes/After Power Loss/current_value"
```

### Dump rapido sanitizzato
```bash
for d in /sys/class/firmware-attributes/hp-bioscfg/attributes/*/; do
  printf "%-48s | %s\n" "$(basename "$d")" "$(cat "${d}current_value" 2>/dev/null)"
done | sort
```

### Verifica post-riavvio degli errori PCIe AER sull'NVMe
```bash
sudo dmesg | grep -iE "aer|pcie bus error|02:00\.0"
```
