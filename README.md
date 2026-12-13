# CMR – test-PWA (v0.3)

Klikbar prototype af chaufførappen. Kører kun i browseren med eksempeldata – der sendes ingen mails.

## Filer
| Fil | Indhold |
|---|---|
| `index.html` | Hele appen (HTML, CSS, JS) |
| `manifest.webmanifest` | Navn, ikon og farver til "føj til hjemmeskærm" |
| `sw.js` | Service worker: appen kan åbnes uden net |
| `icon-192.png`, `icon-512.png`, `apple-touch-icon.png` | Ikoner |

## Læg den på GitHub Pages
1. Opret et nyt **public** repo på GitHub, fx `cmr-test`.
2. Upload alle filerne i roden af repoet (Add file → Upload files, eller `git push`).
3. Settings → Pages → Source: *Deploy from a branch* → Branch: `main` / `(root)` → Save.
4. Efter et minuts tid ligger den på `https://<brugernavn>.github.io/cmr-test/`.

## Installér på telefonen
- **iPhone (Safari):** Åbn linket → Del-knappen → *Føj til hjemmeskærm*.
- **Android (Chrome):** Åbn linket → menuen ⋮ → *Installer app* / *Føj til startskærm*.
- Første gang du trykker på *Scan CMR*, spørger telefonen om adgang til kameraet – tryk *Tillad*.

## Hvad der kan testes
- Live-kamera med ramme over billedet (kræver HTTPS – virker på GitHub Pages, ikke når filen åbnes lokalt).
- Kvalitetstjek: lys, skarphed og om fragtbrevet fylder rammen. Tallene vises under billedet.
- Lommelygte-knap (vises kun på telefoner, der understøtter det – typisk Android).
- Galleri-knap: test med billeder du allerede har taget.
- Uden underskrift, modtagere, mail-preview, sprogskift, offline-kø.
- Demo under Min bil (tryk på nummerpladen): simulér mail fra dispo, +1 dag (påmindelse), offline.

## Justér kvalitetstjekket
Øverst i scriptet i `index.html`:
```js
const CFG={minLight:80,maxLight:238,maxClip:.45,minFill:.45,minSharp:60};
```
- `minSharp` – laveste skarphed før billedet afvises som utydeligt
- `minLight` / `maxLight` – for mørkt / for lyst (gennemsnit 0–255)
- `maxClip` – andel helt hvide pixels (genskin)
- `minFill` – andel lyse pixels i rammen (papiret skal fylde)

## Opdatering
Når du ændrer filerne: hæv `VERSION` i `sw.js` (fx `cmr-test-v0.2`), så telefonerne henter den nye version. Luk og åbn appen to gange, hvis den gamle stadig vises.

Nulstil eksempeldata: Demo → *Nulstil demo*.
