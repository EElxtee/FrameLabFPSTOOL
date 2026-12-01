# FrameLab - note commerciali

Documento di lavoro, non pubblicato nel pacchetto. Serve a trasformare il
prodotto tecnico in un'offerta vendibile.

## Posizionamento

**FrameLab Pro** - ottimizzazione gaming hardware-aware, reversibile, senza
telemetria e senza hack pericolosi. Il pubblico principale:

- giocatori competitivi su PC (Valorant, CS2, Fortnite, Apex, LoL, Warzone);
- possessori di laptop gaming che vogliono prestazioni in AC e autonomia in DC;
- utenti stanchi dei "debloat script" che rompono Windows o l'anti-cheat;
- tecnici e piccoli studi che preparano PC per clienti.

Differenziatori da comunicare subito:

1. **Non e un menu di registry hack.** Ogni tweak ha una motivazione CPU/GPU/RAM
   e un backup.
2. **Ripristino completo.** Sessione, singolo tweak, profilo o tutto.
3. **Anti-cheat safe.** Nessun timer hack, nessun bcdedit, nessun Nagle.
4. **Nessuna telemetria.** Privacy come argomento di vendita.
5. **Hardware-aware.** Intel/AMD/X3D, laptop AC/DC, SSD/HDD, GPU dedicata.

## Offerta consigliata

| Piano | Prezzo | Contenuto |
| --- | --- | --- |
| Demo | Gratis | Sola lettura, report, anteprima tweak |
| Pro | 12,99 EUR una tantum | Tutti i tweak, profili, pulizia, aggiornamenti 2.x |
| Pro 3 PC | 24,99 EUR una tantum | 3 attivazioni, uso familiare |
| Studio | 49,99 EUR/anno | 10 PC, priorita supporto, report brandizzabili |

Prezzo di lancio: **8,99 EUR** per i primi 200 acquirenti, con coupon
`EARLYFRAME`. Evita abbonamenti per un tool locale: riducono la conversione.

## Canali

- Sito proprio con Stripe Checkout o Lemon Squeezy (gestisce IVA UE).
- GitHub Release pubblica per il bootstrap, pagina di vendita separata.
- YouTube/TikTok: prima/dopo su Valorant e CS2, 1% low e frame time, non solo FPS.
- Community italiane (Telegram/Discord), streamer piccoli con codice sconto.
- Reddit: r/GlobalOffensive, r/Valorant, r/pcgaming (solo con casi reali e dati).

## Funnel

1. Video/articolo: "Il tuo DDR5 gira a 4800? Ecco quanto perdi" (XMP/EXPO).
2. Landing con demo one-liner e screenshot.
3. Checkout.
4. Email di benvenuto con guida al primo profilo e link al ripristino.
5. Richiesta recensione dopo 7 giorni.

## Licenza (roadmap)

La v1 non ha DRM: il codice PowerShell e leggibile e qualsiasi protezione
client-side e aggirabile. La monetizzazione deve reggersi su:

- aggiornamenti e supporto;
- report e funzioni Pro (pulizia, profili avanzati, report brandizzati);
- licenza firmata offline (JSON + chiave pubblica) per ridurre la condivisione
  casuale, senza telemetria.

Prossimi passi tecnici per la licenza:

1. generare coppia di chiavi (privata sul venditore, pubblica nell'app);
2. `license.json` con piano, scadenza, fingerprint macchina, firma;
3. attivazione offline via file o codice;
4. trial di 7 giorni basato su `trial.json` (facilmente aggirabile, ma sufficiente
   per il funnel);
5. nessun controllo remoto, nessuna telemetria.

## Checklist di lancio

- [ ] Dominio e sito con checkout.
- [ ] `brand.json` aggiornato con URL definitivo.
- [ ] Release GitHub con `win.ps1` e ZIP.
- [ ] Test su Windows 10 22H2, Windows 11 23H2/24H2, Intel/AMD, NVIDIA/AMD/Intel.
- [ ] Test su laptop con batteria e su HDD.
- [ ] Firma del codice (certificato EV) per ridurre SmartScreen.
- [ ] EULA definitiva revisionata.
- [ ] Video demo 60-90 secondi.
- [ ] 10 beta tester con report prima/dopo.
- [ ] Pagina FAQ: anti-cheat, ripristino, disinstallazione, privacy.

## Rischi

- **SmartScreen/UAC**: uno script PowerShell non firmato spaventa. Mitigare con
  video, hash pubblico, codice sorgente trasparente e certificato di firma.
- **Anti-cheat**: non toccare driver o kernel. Comunicare che non vengono
  disattivati VBS/HVCI/Defender.
- **Supporto**: ogni PC e diverso. Il report HTML e i log sono lo strumento di
  diagnosi; chiedere sempre `%ProgramData%\FrameLab\logs`.
- **Pirateria**: accettare un certo tasso di condivisione; competere su valore,
  non su DRM.
