# Ny kunde – drejebog

Systemet kan leveres på to måder med **samme kode**:

| | Fælles løsning | Egen installation |
|---|---|---|
| Hvor | Din Supabase + din Worker, ét firma pr. kunde | Kundens egne Supabase-, Cloudflare- og maildomæne-konti |
| Data adskilt | Ja, pr. firma i databasen (testet) | Helt adskilt |
| Opdateringer | Én gang for alle | Pr. kunde |
| Afregning | Pr. sending via **Forbrug** | Fast pris/licens eller pr. sending |
| Passer til | Små og mellemstore speditører | Kunder med krav om egne systemer |

## A. Ny kunde i den fælles løsning (ca. 30 min.)

1. **Aftale:** databehandleraftale underskrevet (se `IT-PAKKE.md`). Indtil da: kun fiktive data.
2. **Firma** (SQL Editor):
   ```sql
   insert into orgs (slug, name, inbound_address, allowed_senders, unit_price, free_units)
   values ('holm', 'Holm Spedition', 'holm@ind.cmr-app.dk', '{@holm.dk}', 2.50, 50);
   ```
   `unit_price` og `free_units` kan være `null`/`0`, hvis der ikke afregnes pr. sending.
3. **Indgående adresse:** tilføj en regel i Cloudflare Email Routing for `holm@ind.cmr-app.dk` → Workeren `cmr-worker`, og tilføj adressen til `INBOUND_ADDRESSES`. Dispo videresender rutemails dertil (eller Diver sender direkte).
4. **Første administrator:** opret brugeren i Supabase Auth (Invite) og knyt den til firmaet:
   ```sql
   insert into dispatchers (org_id, email, name, role)
   select id, 'mette@holm.dk', 'Mette Lund', 'admin' from orgs where slug = 'holm';
   ```
   Administratoren tilføjer selv resten af disponenterne og sætter firmaets indstillinger på dispo-siden.
5. **Chauffører:** dispo opretter dem under Chauffører og sender linket på SMS.
6. **Test:** send én fiktiv rutemail → kvittering → scan en test-CMR → mail med PDF.

Månedlig afregning: dispo-siden → Forbrug → CSV, eller for alle firmaer på én gang:
```sql
select * from usage_monthly where month = to_char(now() - interval '1 month', 'YYYY-MM') order by org_name;
```

## B. Egen installation hos kunden (ca. en halv dag)

1. Kunden opretter (eller giver dig adgang til) en Supabase-organisation i EU, en Cloudflare-konto og et underdomæne, fx `cmr.speditor.dk`.
2. Følg `OPSAETNING.md` med kundens konti. Ét firma i `orgs`.
3. Web-delen på kundens domæne (GitHub Pages med eget domæne eller Cloudflare Pages).
4. Mail ud fra kundens eget domæne: tilføj domænet i Brevo og læg DNS-posterne hos kunden.
5. Microsoft-login for dispo (`OPSAETNING.md` afsnit 7), hvis kunden bruger Microsoft 365.
6. Aftal, hvem der kører opdateringer (`supabase/migrate.sh` + `wrangler deploy`).

## Når kunden stopper

1. Eksportér deres data, hvis de ønsker det (tabeller som CSV fra Supabase), og gem forbruget til den sidste faktura.
2. `update orgs set active = false where slug = '…';` – så afvises nye rutemails, og ingen kan logge ind på firmaet.
3. Efter aftalt frist: `delete from orgs where slug = '…';` sletter alt om firmaet. Husk filerne i storage-mappen for deres chauffører.
