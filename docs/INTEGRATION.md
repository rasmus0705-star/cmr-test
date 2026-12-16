# Kobl chauffør-PWA'en (v0.2) til rigtige data

PWA'en (index.html, sw.js m.m., som Codex har lavet) skal bruge to små biblioteker. De er uden afhængigheder og virker offline:

| Fil | Gør |
|---|---|
| `config.js` | Supabase-adresse, offentlig nøgle og app-adresse |
| `js/cmr-api.js` | Token, hent data, udbakke (IndexedDB), upload, indsendelse → global `CMR` |
| `js/cmr-pdf.js` | Én PDF ud af JPEG-billeder (A4, en side pr. billede) → global `CMRPDF` |

jsPDF fra CDN skal ikke bruges længere. `cmr-pdf.js` lægger JPEG'erne direkte i PDF'en, så kvaliteten bevares og det virker uden net.

## 1. Indlæs scripts i `index.html` (før app-koden)

```html
<script src="config.js"></script>
<script src="js/cmr-api.js"></script>
<script src="js/cmr-pdf.js"></script>
```

## 2. Opstart

```js
const demo = new URLSearchParams(location.search).has('demo');   // behold demo-data under ?demo=1
const token = CMR.init();            // læser ?t=… første gang, gemmer det og fjerner det fra adresselinjen
if (!token && !demo) showNoLink();   // "Brug linket fra din disponent"

CMR.on('invalid', showNoLink);                         // linket er spærret eller udskiftet
CMR.on('data', render);                                // nye data (også fra cache: data.offline === true)
CMR.on('queue', q => setQueueBadge(q.count, q.failed)); // antal i udbakken
CMR.on('sent', job => markSent(job.shipmentId));
CMR.on('failed', job => showJobError(job));            // serveren afviste (fx sendingen er flyttet)

if (token) {
  CMR.load().catch(showError);
  setInterval(() => { if (!document.hidden) CMR.load().catch(() => {}); }, 60000);
}
```

## 3. Data fra `CMR.load()`

```json
{
  "org": { "name": "Holm Spedition" },
  "driver": { "id": "…", "name": "Marek Nowak", "lang": "pl", "hauler": "Holm Transport" },
  "vehicleIds": [ { "id": "BC11AAA", "kind": "truck" }, { "id": "BC22AAA", "kind": "trailer" } ],
  "contacts": [ { "email": "kunde@firma.dk", "name": null } ],
  "trips": [ {
    "id": "…", "tripNo": "26I99990003", "truck": "BC11AAA", "trailer": "BC22AAA", "km": 1185,
    "dispoEmail": "dispo@speditor.dk",
    "recipients": ["dispo@speditor.dk"],
    "stops": [ { "id": "…", "seq": 1, "name": "MODTAGER 1", "street": "…", "postal": "DK-9632 MØLDRUP", "city": "MØLDRUP",
                 "date": "2026-12-14", "dateEstimated": false, "from": "06:00:00", "to": null, "comment": "…" } ],
    "shipments": [ { "id": "…", "stopId": "…", "loadingRef": "40000-11", "pickupName": "…", "pickupCity": "TILBURG",
                     "goods": { "qty": 32, "unit": "PLL", "kg": 5674, "ldm": 9, "content": "" },
                     "dest": "DK-9632 MØLDRUP", "status": "missing", "lastSubmitted": null } ]
  } ],
  "offline": false, "loadedAt": "2026-12-14T12:00:00Z"
}
```

- Kun chaufførens egne sendinger er med. Flytter dispo en sending til en anden chauffør, forsvinder den ved næste `load()`.
- Ture vises, så længe der er åbne sendinger, og 14 dage efter sidste ændring.
- `recipients` er dispo's valg for turen (normalt dispo's egen mail).
- Firmaets faste kopi-modtagere (fx arkiv) lægges på af serveren og vises ikke for chaufføren.
- `org.name` er speditørens navn – vis det diskret i toppen.

## 4. Skærmene

**Mangler CMR** (startskærm): sendinger med `status === 'missing'`, hvis stoppets dato ≤ i morgen. Sendinger med et job i udbakken vises som "Venter på net" (hent med `await CMR.pending()`). Sortering: forsinket → i dag → i morgen → venter på net. Stop findes med `trip.stops.find(s => s.id === ship.stopId)`. `dateEstimated` vises som "ca." foran datoen.

| `status` | Tekst til chaufføren |
|---|---|
| `missing` | Mangler |
| (job i udbakken) | Venter på net |
| `queued` | Sendt – på vej |
| `sent` | Sendt ✓ |
| `closed` | Lukket af dispo |

**Mine ture**: alle ture fra `data.trips`. "2 af 6 CMR sendt" = antal med `queued`/`sent`/`closed` ud af alle.

**Min bil**: `data.driver` og `data.vehicleIds` (kun visning – ændringer sker via dispo). Sprog gemmes lokalt (`localStorage['cmr.lang']`), standard er `data.driver.lang`.

## 5. Scan → send

```js
// pages = canvas-elementer fra scanneren (efter beskæring/"scan"-filter)
const jpgs = await Promise.all(pages.map(c => new Promise(r => c.toBlob(r, 'image/jpeg', 0.8))));
// billeder fra galleriet (File-objekter) kan lægges direkte i listen
const pdf = await CMRPDF.fromImages(jpgs, { title: `CMR ${trip.tripNo} ${ship.loadingRef || ''}` });

await CMR.submit({
  shipmentId: ship.id,
  kind: 'cmr',
  files: [pdf],
  recipients: chosenRecipients,     // mindst én
});
// Vis "Sendt" med det samme. Udbakken uploader og prøver igen ved net, ved 'online' og hvert 30. sek.
```

**Uden underskrift**: samme kald med `kind: 'nosig'`, `reason` (`refused` = modtager ville ikke skrive under · `closed` = lukket/ingen til stede · `drop` = aftalt aflæsning uden kvittering · `other`), `note` (fritekst) og `gps: await CMR.position()`. Fotos af godset samles også i én PDF. Tegn gerne dato, tid, turnr. og loading ref på billedet (canvas) før `toBlob`.

**Modtagere**: forudfyld med `trip.recipients`. Vis `data.contacts` (tidligere brugte adresser) som valg, der er slået fra. Chaufføren kan skrive en ny adresse. Serveren renser listen og afviser ugyldige adresser.

**Fejlede jobs**: `CMR.pending()` giver `state: 'failed'` og `error`. Vis fejlen med knapperne "Prøv igen" (`CMR.retry(id)`) og "Slet" (`CMR.discard(id)`).

## 6. Service worker

API-kald til Supabase må aldrig caches. Lad kun service workeren håndtere GET på appens eget domæne:

```js
self.addEventListener('fetch', (e) => {
  const u = new URL(e.request.url);
  if (e.request.method !== 'GET' || u.origin !== location.origin) return;   // Supabase går altid direkte på nettet
  // … eksisterende logik (navigate: network-first, resten: cache-first)
});
```

Tilføj `config.js`, `js/cmr-api.js` og `js/cmr-pdf.js` til listen over filer, der caches. Fjern jsPDF fra listen. Hæv `VERSION`.
`dispo.html` og `assign.html` skal ikke caches (de kræver net).

## 7. Tjekliste

- [ ] `?t=<token>` fra dispo-siden åbner chaufførens egne ture, og linket forsvinder fra adresselinjen
- [ ] Forkert token → "Brug linket fra din disponent"
- [ ] Flytilstand: scan + send → "Venter på net" → slå net til → mail kommer
- [ ] Genstart appen uden net: udbakken er der stadig
- [ ] Dispo flytter en sending → den forsvinder hos chaufføren ved næste opdatering
- [ ] `?demo=1` viser stadig demo-data
