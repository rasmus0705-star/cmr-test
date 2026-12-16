# CMR-appen – information til IT og databeskyttelse

## Hvad systemet gør

Chaufføren fotograferer fragtbrevet (CMR) med telefonen og trykker send. Appen laver en PDF og mailer den til disponenten. Disponenten videresender rutemailen fra Diver til appen som i dag – resten sker automatisk. Disponenten kan følge manglende CMR'er og rette ture på en webside.

| Del | Teknik | Indhold |
|---|---|---|
| Chauffør-app | Web-app (PWA) i telefonens browser, intet fra app-butikker | Personligt link pr. chauffør |
| Dispo-side | Webside med login | Oversigt, ture, chauffører, indstillinger |
| Server | Database, fillager og mailbehandling i skyen | Ingen installation hos jer |

## Dataflow

```
Diver → disponentens Outlook → (videresend) → appens mailadresse → server → database (EU)
Chaufførens telefon → foto → PDF → server → mail med PDF til disponent (+ faste kopi-modtagere)
```

## Hvilke data

| Data | Om hvem | Hvor længe (standard, kan ændres) |
|---|---|---|
| Rutemailens tekst | Afsender/modtager-firmaer, adresser, reg.nr. | 7 dage |
| Ture, stop, sendinger, log | Firmaer, reg.nr., chaufførnavn | 90 dage efter afslutning |
| CMR-billeder/PDF | Kan indeholde navne og underskrifter | 30 dage efter afsendelse |
| Chauffører | Navn, mobilnr., vognmand, reg.nr., sprog | Til deaktivering + 90 dage |
| Disponenter | Navn, mail | Så længe de er brugere |
| Position | Kun ved levering uden underskrift, hvis chaufføren tillader det | Som CMR'en |
| Forbrug | Antal ture og sendinger pr. måned (afregning) | 6 år |

Ingen følsomme personoplysninger. Appen er en postkasse, ikke et arkiv: CMR'en arkiveres i jeres eget system (bogføringsloven).

## Hvor data ligger (underdatabehandlere)

| Leverandør | Bruges til | Placering |
|---|---|---|
| Supabase | Database, fillager, login | EU-region |
| Cloudflare | Modtagelse og behandling af rutemails, planlagte job | Gemmer kun korte driftslogs |
| Brevo | Udgående mails | EU |
| GitHub Pages | Selve websiderne (ingen data) | – |
| Microsoft 365 (valgfrit) | Login for disponenter med jeres egne konti | Jeres tenant |

## Sikkerhed

- **Kryptering:** al trafik går over HTTPS. Data ligger krypteret hos Supabase.
- **Adskillelse:** hvert firma ser kun egne data. Det håndhæves i databasen og er testet.
- **Adgang:** disponenter logger ind (adgangskode eller Microsoft-login). To roller: disponent og administrator. Chauffører har et personligt link, der kan spærres eller udskiftes med det samme.
- **Mail ind:** kun godkendte afsendere (mails eller jeres domæne) kan oprette ture. Andre mails afvises.
- **Filer:** åbnes kun via tidsbegrænsede links af disponenter i jeres firma.
- **Hemmelige nøgler** ligger kun på serveren, aldrig i browseren eller i koden.
- **Log:** alle ændringer på en tur logges med tid og person.
- **Overvågning:** alarm ved manglende rutemails eller fejl i afsendelsen, og en status-side til ekstern overvågning.

## Det skal jeres IT gøre

**Standard (vores løsning):**
1. Tillad, at disponenterne videresender rutemails til appens adresse – eller lad Diver sende direkte dertil.
2. Oplys, hvilke mailadresser eller hvilket domæne rutemails kommer fra.
3. Underskriv databehandleraftalen.

**Valgfrit:**
- **Eget domæne**, fx `cmr.firma.dk`: én CNAME-post.
- **Mails fra jeres domæne:** 3–4 DNS-poster (SPF/DKIM/DMARC) til mailudbyderen.
- **Login med Microsoft:** én app-registrering i Entra ID, begrænset til jeres tenant.
- **Egen installation:** systemet kan installeres i jeres egne konti, så I ejer alle data og nøgler.

## Spørgsmål til jer

1. Bruger I Microsoft 365, og ønsker I Microsoft-login for disponenterne?
2. Må data ligge hos de nævnte leverandører i EU, eller skal det ligge i jeres egne konti?
3. Kan Diver sende rutemailen direkte til en fast adresse?
4. Hvem skal have CMR'en ud over disponenten (fx en arkiv-postkasse)?
5. Er slettefristerne ovenfor passende?
6. Hvem underskriver databehandleraftalen, og hvem er kontakt ved sikkerhedshændelser?

## Hændelser, backup og ophør

- **Sikkerhedshændelser:** vi giver besked hurtigst muligt og senest inden for 24 timer, så I kan anmelde til Datatilsynet inden for 72 timer.
- **Backup:** databasen tages backup af hos Supabase efter den valgte plan. CMR'en ligger desuden i modtagernes mailbokse.
- **Ophør:** I kan få jeres data udleveret. Derefter slettes alt om firmaet.
