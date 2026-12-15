# Mail i den delte CMR-pilot

Piloten bruger det private skema `cmr_pilot` i Rom-sniffers Supabase-projekt og bucket `cmr-pilot`. Cloudflare Worker `cmr-pilot-worker` bruger Edge Function `cmr-pilot-mail` til et begrænset sæt CMR-operationer.
Edge Function bruger projektets interne nøgle til én RPC og til signerede CMR-bilag. Workeren får en særskilt pilotspecifik nøgle.

## Udgivelse og test

1. Kør `supabase/pilot-mail.sql` efter `supabase/pilot-access.sql`. Deploy Edge Function med dens egen headergodkendelse.
2. Sæt samme tilfældige, pilotspecifikke nøgle i Supabase-hemmeligheden `CMR_PILOT_GATEWAY_TOKEN` og Worker-hemmeligheden `PILOT_GATEWAY_TOKEN`. Sæt også de øvrige Worker-hemmeligheder, der er angivet i `worker/wrangler.pilot.toml`.
3. Deploy med `wrangler.pilot.toml` og `MAIL_MODE=hold`. Kontrollér `/health` og den tokenbeskyttede `POST /ingest` med en anonymiseret fixture. Hold lader udgående dokumenter og meddelelser blive i kø.
4. Sæt Email Routing for `cmr-test@beersniffer.dk` til Workeren, når den tekniske test er gennemført. Workeren videresender almindelige mails og mails, der ikke kan behandles, til den eksisterende verificerede Gmail-destination.
5. En afgrænset automatisk pilottest sender til rutemailens afsender, når den oprindelige afsender er blandt de godkendte afsendere og er verificeret hos Cloudflare. Senere indlæsninger ændrer ikke den registrerede returadresse. Den øvrige pilotmail kan sættes til `MAIL_MODE=cloudflare` med fast testmodtager i `PILOT_MAIL_TO`. Test kun med fiktive rutemails og PDF'er. Pilotens afsender er `cmr@cmr-mail.beersniffer.dk`. Underdomænet er oprettet til Email Sending i Cloudflare.
6. Brug [dispo-siden](https://rasmus0705-star.github.io/cmr-test/dispo.html) til at se turen og kopiere chaufførlinket. Scan et fiktivt fragtbrev, kontrollér PDF'en i dispo, og kontrollér pilotens Gmail for den udgående mail, når afsendelse er slået til.

Automatisk sletning af filer og ture er slået fra i den delte pilot.
Det almindelige Worker-setup til et dedikeret Supabase-projekt kan stadig findes i [OPSAETNING.md](OPSAETNING.md).

Ved en senere virksomhedsopsætning skal afsenderen altid have PDF'en. Virksomheden skal kunne tilføje sin fælles indbakke som ekstra modtager.

Den tidsstyrede pilotafsendelse understøtter både almindelige CMR'er og PDF'er uden underskrift. Sidstnævnte indeholder chaufførens billeder, og mailen angiver årsagen.

På virksomhedens eget Worker-setup vælger "CMR_RECIPIENT_MODE" med værdien "order_sender" den oprindelige ordreafsender. En eventuel "CMR_SHARED_INBOX" får samme CMR som ekstra modtager. Lad feltet stå tomt, hvis kun afsenderen skal have PDF'en.
