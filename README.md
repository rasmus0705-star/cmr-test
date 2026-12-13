# CMR · Test v1

[Chaufførappen](https://rasmus0705-star.github.io/cmr-test/), [eksempeldemoen](https://rasmus0705-star.github.io/cmr-test/?demo=1) og [dispo-siden](https://rasmus0705-star.github.io/cmr-test/dispo.html) bruger samme GitHub Pages-site. Demoen bruger eksempeldata og simulerer mails. Så længe testforbindelsen ikke er sat op, åbner det almindelige link eksempeldemoen. Den tilsluttede app kræver et personligt chaufførlink.

## Sæt testforbindelsen op

1. Kør `supabase/schema.sql`, derefter `supabase/storage.sql`, i et dedikeret Supabase-testprojekt. Tilføj disponentens e-mail med små bogstaver i `dispatchers`. Brug eventuelt tabellens editor. Under **Authentication → URL Configuration** sættes **Site URL** til appens rod og `https://rasmus0705-star.github.io/cmr-test/dispo.html` til en tilladt redirect. Til magic links til eksterne testere skal Auth have en mailleverandør, der kan levere til dem.
2. Udfyld projektets URL og **publishable**- eller **anon**-nøgle i `config.js`. `CC_DEFAULT` er valgfri. `config.js` er offentlig, så brug kun den offentlige API-nøgle. Ved en ny udgivelse opdateres cachenavnet i `sw.js`.
3. Opret et Google Apps Script-projekt med Gmail-testkontoen. Kopiér `Code.gs`, `diverParser.gs` og manifestet fra `apps-script/`. Angiv `SUPABASE_URL`, `SUPABASE_SERVICE_KEY`, `APP_URL`, `ALLOWED_SENDERS` og `ADMIN_EMAIL` i **Script Properties**. Kør `setup()` og godkend Gmail-adgangen. Jobbet sender hverdagsoversigten ved første opnåelige kørsel fra kl. 07.30 dansk tid.
4. Log ind på dispo-siden. Opret testchaufførerne og kopiér deres personlige links. På en installeret PWA kan chaufføren indsætte hele sit link på adgangsskærmen, hvis browseren og hjemmeskærmsappen har hver sin lokale lagring.
5. Gennemfør scenarie 1 fra spec’en ved at videresende én testmail fra dispos Outlook med Gmail-testadressen på cc. Kontrollér både chaufførens fane og dispo-siden, før resten af testplanen køres.

Apps Script gemmer sin service-nøgle i Script Properties. Brug kun anonymiserede rutemails i det offentlige repository. Oprindelige rutemails håndteres af testkontoen og den private database.

## Detaljer om testen

- Chaufføren kan sende én A4-PDF pr. sending eller JPEG’er med tidsstempel og GPS, når telefonen giver adgang til position. Udbakken gemmer bilag lokalt, indtil Supabase har accepteret indsendelsen.
- Tildelingslinket åbner en side med chaufførens navn. Tildelingen sker, når disponenten trykker **Bekræft tildeling**. Linket forbruges efter tildeling.
- `node parser/diverParser.test.js` kører de fem anonymiserede parser-tests.
- [Spec og testplan](SPEC-cmr-test-v1.md) beskriver de 12 scenarier.
