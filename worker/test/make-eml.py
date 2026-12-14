# Laver test-mails (.eml) ud fra de anonymiserede fixtures. Kør: python3 worker/test/make-eml.py
import os, quopri
from email.message import EmailMessage
from email.policy import SMTP
here = os.path.dirname(os.path.abspath(__file__))
fx = os.path.join(here, '..', '..', 'parser', 'fixtures')
out = os.path.join(here, 'fixtures')

def fixture(name):
    raw = open(os.path.join(fx, name), encoding='utf-8').read()
    head, _, body = raw.partition('\n\n')
    return head.replace('Subject:', '').strip(), body

def write(name, frm, to, cc, subject, text, html=False, charset='windows-1252'):
    m = EmailMessage(policy=SMTP)
    m['From'] = frm; m['To'] = to
    if cc: m['Cc'] = cc
    m['Subject'] = subject; m['Message-ID'] = f'<{name}@test.local>'; m['Date'] = 'Mon, 14 Dec 2026 08:00:00 +0100'
    m.set_content(text, charset=charset, cte='quoted-printable')
    if html:
        esc = text.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;').replace('\n', '<br>\n')
        m.add_alternative(f'<html><body><p style="font-family:Calibri">{esc}</p></body></html>', subtype='html', charset=charset, cte='quoted-printable')
    open(os.path.join(out, name), 'wb').write(m.as_bytes())

s, b = fixture('trip1.txt')
write('trip1.eml', 'Test Dispo <dispo@test.dk>', 'haul2@test.dk', 'cmr-test@beersniffer.dk', s, b)
s, b = fixture('trip2.txt')
write('trip2.eml', 'Test Dispo <dispo@test.dk>', 'Vognmand 1 <haul1@test.dk>', 'cmr-test@beersniffer.dk', s, b, html=True)
s, b = fixture('trip2-forwarded.txt')
write('trip2-forwarded.eml', 'Test Dispo <dispo@test.dk>', 'cmr-test@beersniffer.dk', None, s, b, html=True)
write('not-route.eml', 'Test Dispo <dispo@test.dk>', 'cmr-test@beersniffer.dk', None, 'Frokost?', 'Skal vi spise kl. 12?')
s, b = fixture('trip1.txt')
write('spoof.eml', 'Fremmed <fremmed@example.com>', 'cmr-test@beersniffer.dk', None, s, b)
print('ok', sorted(os.listdir(out)))
