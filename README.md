# FrameLab

**Precision tuning for competitive gaming.** Windows 10/11.

FrameLab e un ottimizzatore hardware-aware per il gaming competitivo. Analizza CPU,
GPU, RAM, storage, display, piano energetico, protezioni di sicurezza e giochi
installati, poi propone solo modifiche sicure, motivate e completamente reversibili.

Non e un menu di hack al registro: e un'applicazione WPF con un motore PowerShell
modulare, backup per ogni modifica e rollback a livello di singolo tweak, profilo o
sessione.

## Perche FrameLab

- **Hardware-aware.** Piano energetico diverso per Intel desktop, AMD (incluse X3D),
  laptop AC/DC, SSD/HDD e GPU NVIDIA/AMD/Intel.
- **Ogni modifica e reversibile.** Backup del registro, sessione JSON e ripristino
  completo dalla pagina Ripristino.
- **Nessuna telemetria.** Tutto resta sul PC. Nessun account, nessun server.
- **Anti-cheat safe.** Nessun timer hack, nessun bcdedit, nessun Nagle/TCPNoDelay,
  nessuna disattivazione di VBS/HVCI/Defender/Secure Boot.
- **Demo mode.** Senza privilegi di amministratore l'app resta in sola lettura e
  mostra comunque hardware, stato dei tweak e opportunita.
- **Report HTML.** Esporta una fotografia del sistema e delle modifiche.

## Requisiti

- Windows 10 2004+ oppure Windows 11 22H2+ (consigliato Windows 11 23H2+).
- PowerShell 5.1 (incluso in Windows).
- Privilegi di amministratore per applicare tweak e profili.
- .NET Framework 4.5+ (incluso in Windows 10/11).

## Installazione

Apri PowerShell e incolla:

```powershell
irm https://framelab.pro/win | iex
```

Il bootstrap:

1. scarica lo script completo (`win.ps1`) con il payload incorporato;
2. verifica l'hash SHA256 del payload;
3. estrae FrameLab in `%LOCALAPPDATA%\FrameLab\versions\2.0.0`;
4. crea le scorciatoie (Start Menu e Desktop);
5. chiede l'elevazione UAC e avvia l'app.

Rieseguire la stessa riga aggiorna l'installazione. Le versioni precedenti vengono
mantenute per il rollback (le ultime due).

### Modalita demo

Per esplorare l'interfaccia senza UAC e senza scrivere nulla:

```powershell
$env:FRAMELAB_PREVIEW=1; irm https://framelab.pro/win | iex
```

### Disinstallazione

Chiudi FrameLab, poi elimina:

- `%LOCALAPPDATA%\FrameLab` (programma e versioni)
- `%ProgramData%\FrameLab` (sessioni, backup, log, report)

Le modifiche gia applicate restano reversibili dalla pagina Ripristino finche la
cartella `%ProgramData%\FrameLab\sessions` esiste. Per ripristinare tutto prima di
disinstallare, usa **Ripristina tutto**.

## Cosa modifica

| Area | Interventi |
| --- | --- |
| Energia | Piano su misura, boost, core parking, power mode, AC/DC laptop |
| CPU | Priorita processo, MMCSS Games, SystemResponsiveness, timer resolution |
| GPU | HAGS, VRR, preferenze GPU dedicata, giochi in finestra |
| Gioco | Game Mode, Game DVR, overlay Xbox, fullscreen optimizations |
| Input | Accelerazione del puntatore, filtro input |
| Memoria | Compressione memoria, paging del kernel |
| Storage | Ottimizzazioni per SSD/NVMe, indicizzazione mirata |
| Rete | QoS, throttling, autotuning (senza toccare Nagle o protezioni) |
| Background | App all'avvio, servizi non essenziali, notifiche |
| Privacy | Suggerimenti, pubblicita, telemetria consumer |
| Giochi | Preferenze GPU e esclusioni Defender per i giochi rilevati |

I giochi vengono rilevati da Steam, Epic Games, Riot e Battle.net. Per ogni gioco
trovato FrameLab crea due tweak dinamici: preferenza GPU dedicata e esclusione
Defender limitata alla cartella del gioco.

## Profili

- **Competitivo** - latenza minima e frame time stabile.
- **Bilanciato** - prestazioni senza cambiare l'aspetto di Windows.
- **Creator** - gaming e registrazione insieme.
- **Laptop** - prestazioni in AC, batteria in DC.
- **Massimo** - tutto il sicuro, niente scorciatoie pericolose.

## Build da sorgente

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\Build.ps1
```

Output:

- `dist\FrameLab-2.0.0.zip` - pacchetto portabile;
- `dist\win.ps1` - bootstrap autonomo con payload base64 e hash SHA256;
- `FrameLab.exe` - launcher nativo con manifest `requireAdministrator`.

Opzioni utili:

```powershell
# salta la compilazione dell'EXE (usa quello esistente)
tools\Build.ps1 -SkipExe

# salta la validazione di moduli, JSON e XAML
tools\Build.ps1 -SkipValidate
```

La build verifica la sintassi di tutti i moduli PowerShell, la validita dei JSON e
la correttezza XML degli XAML prima di creare il pacchetto.

## Pubblicazione del one-liner

Il file `dist\win.ps1` e autosufficiente: contiene l'intero prodotto in base64.
Serve solo un URL HTTPS che restituisca il testo dello script.

### Opzione A - GitHub Releases (consigliata)

1. Crea un repository pubblico, ad esempio `framelab/framelab`.
2. Carica `dist\win.ps1` nel repository (o in una release).
3. Usa l'URL raw:

```text
https://raw.githubusercontent.com/<utente>/<repo>/main/dist/win.ps1
```

```powershell
irm https://raw.githubusercontent.com/<utente>/<repo>/main/dist/win.ps1 | iex
```

Se preferisci le release, allega `win.ps1` e usa l'URL dell'asset. Con `gh` installato
puoi automatizzare con `tools\Publish.ps1`.

### Opzione B - Cloudflare R2 / S3 / qualsiasi CDN

Carica `dist\win.ps1` con `Content-Type: text/plain; charset=utf-8` e usa l'URL
pubblico. Esempio:

```powershell
irm https://cdn.example.com/framelab/win.ps1 | iex
```

### Opzione C - GitHub Pages

Pubblica `dist\win.ps1` nella root di un sito GitHub Pages e usa:

```powershell
irm https://<utente>.github.io/framelab/win.ps1 | iex
```

Dopo la pubblicazione aggiorna `website` e `installUrl` in
`app\data\brand.json`, poi ricostruisci.

## Struttura del progetto

```text
FrameLab\
  FrameLab.exe              launcher nativo (generato)
  app\
    FrameLab.ps1            entry point
    modules\
      FrameLab.Core.psm1    path, registro, sessioni, restore, log
      FrameLab.Hardware.psm1 rilevamento hardware, giochi, sicurezza
      FrameLab.Engine.psm1  catalogo, apply/restore, profili, pulizia
      FrameLab.UI.psm1      WPF controller e task pump
    ui\
      Theme.xaml            tema scuro premium
      MainWindow.xaml       layout completo
    data\
      tweaks.json           catalogo tweak e profili
      brand.json            nome, versione, URL, colori
    assets\
      FrameLab.ico          icona multi-size
  tools\
    Build.ps1               build e packaging
    Publish.ps1             helper di pubblicazione
    New-Icon.ps1            generazione icona
    Launcher.cs             sorgente del launcher
    app.manifest            manifest UAC/DPI
    win.template.ps1        template del bootstrap
  dist\                     output di build
  screenshots\              screenshot delle pagine
```

## Rebranding

FrameLab e progettato per essere rinominato:

1. modifica `app\data\brand.json` (nome, prodotto, versione, URL, colori);
2. aggiorna il logo in `app\assets\FrameLab.ico` con `tools\New-Icon.ps1`;
3. eventualmente cambia la palette in `app\ui\Theme.xaml`;
4. ricostruisci con `tools\Build.ps1`.

## Sicurezza e limiti

FrameLab non modifica:

- timer di sistema con hack non supportati;
- Nagle/TCPNoDelay o stack TCP in modo permanente;
- VBS, HVCI, Defender, Secure Boot, Windows Update;
- priorita di processo tramite IFEO o interrupt affinity.

Le esclusioni Defender sono limitate alle cartelle dei giochi rilevati e vengono
registrate nella sessione di ripristino.

## Licenza

Prodotto commerciale. Il testo della licenza di vendita va definito prima della
distribuzione pubblica (vedi `LICENSE.txt`).
