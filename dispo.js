'use strict';

const $ = selector => document.querySelector(selector);
const escaped = value => String(value ?? '').replace(/[&<>"']/g, char => ({
  '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;', "'":'&#39;'
}[char]));
const content = $('#content');
const config = window.CMR_CONFIG;
const statuses = { auto:'Automatisk tildelt', manual:'Manuelt tildelt', unassigned:'Uden chauffør',
  missing:'Mangler', queued:'I kø', sent:'Sendt', cancelled:'Annulleret', pending:'Afventer mail', error:'Afsendelse fejlet' };
const languages = { da:'Dansk', en:'English', pl:'Polski', lt:'Lietuvių', lv:'Latviešu',
  ro:'Română', bg:'Български', uk:'Українська', ru:'Русский' };
const types = { truck:'Trækker', trailer:'Trailer', other:'Andet ID' };
const cdnReady = /^https:\/\/[^/]+\/?$/.test(config.SUPABASE_URL) && config.SUPABASE_ANON_KEY &&
  !config.SUPABASE_ANON_KEY.startsWith('sb_secret_') && window.supabase;
const client = cdnReady ? window.supabase.createClient(config.SUPABASE_URL, config.SUPABASE_ANON_KEY) : null;
let view = 'missing';
let draw = 0;
let drivers = [];

function notice(text, error = false) {
  const element = $('#notice');
  element.hidden = !text;
  element.className = error ? 'error' : '';
  element.textContent = text;
}

async function data(query) {
  const result = await query;
  if (result.error) throw result.error;
  return result.data;
}

const button = (action, id, label) => '<button class="link" data-action="' + action + '" data-id="' +
  escaped(id) + '">' + escaped(label) + '</button>';
const cell = value => '<td>' + escaped(value || '—') + '</td>';
const table = (heads, rows, empty, attributes = () => '') => rows.length ? '<div class="scroll"><table><thead><tr>' +
  heads.map(heading => '<th scope="col">' + escaped(heading) + '</th>').join('') +
  '</tr></thead><tbody>' + rows.map((row,i) => '<tr' + attributes(i) + '>' + row + '</tr>').join('') +
  '</tbody></table></div>' : '<p class="muted">' + escaped(empty) + '</p>';
const date = row => row.delivery_date ? (row.date_estimated ? 'ca. ' : '') +
  row.delivery_date.split('-').reverse().join('.') : 'Dato ukendt';

function assignmentForm(trip) {
  const available = drivers.filter(driver => driver.active);
  if (!available.length) return '<span class="muted">Opret en aktiv chauffør først</span>';
  return '<form data-form="assign" data-id="' + escaped(trip.id) + '"><select name="driver" required aria-label="Vælg chauffør">' +
    '<option value="">Vælg chauffør</option>' +
    available.map(driver => '<option value="' + escaped(driver.id) + '">' + escaped(driver.name) + '</option>').join('') +
    '</select><button>Tildel</button></form>';
}

async function missing() {
  const rows = await data(client.from('missing_cmr').select('*').order('days_late',{ ascending:false }).order('delivery_date'));
  const today = new Intl.DateTimeFormat('sv-SE', { timeZone:'Europe/Copenhagen', dateStyle:'short' }).format(new Date());
  return '<h1>Mangler CMR</h1>' + table(['Tur','Stop','Loading ref','Leveringsdato','Chauffør','Status'], rows.map(row => {
    const late = row.days_late > 0;
    const due = row.delivery_date === today;
    const status = row.status === 'queued' ? 'I kø' : late ?
      (row.days_late === 1 ? 'Forsinket 1 dag' : 'Forsinket ' + row.days_late + ' dage') : due ? 'I dag' : 'Mangler';
    return '<td>' + button('trip',row.trip_id,row.trip_no) + '</td>' + cell([row.stop_name,row.stop_city].filter(Boolean).join(' · ')) +
      cell(row.loading_ref || row.pickup_city) + cell(date(row)) + cell(row.driver_name) +
      '<td><span class="pill ' + (row.status === 'queued' ? '' : late ? 'late' : due ? 'today' : '') + '">' + escaped(status) + '</span></td>';
  }), 'Der mangler ingen CMR.');
}

async function readDrivers(){
  return data(client.from('drivers').select('*,driver_ids(id_norm,kind,source)').order('name'));
}

async function trips() {
  const [rows, people] = await Promise.all([
    data(client.from('trips').select('id,trip_no,truck,driver_id,assign_status,drivers(name)').order('received_at',{ascending:false})),
    readDrivers()
  ]);
  drivers = people;
  return '<h1>Ture</h1><label class="inline"><input id="unassigned" type="checkbox">Kun uden chauffør</label>' +
    table(['Tur (chartek)','Køretøj','Chauffør','Status','Tildeling'], rows.map(row =>
      '<td>' + button('trip',row.id,row.trip_no) + '</td>' + cell(row.truck) + cell(row.drivers?.name) +
      cell(statuses[row.assign_status]) + '<td>' + (row.assign_status === 'unassigned' ? assignmentForm(row) : '—') + '</td>'
    ), 'Der er endnu ingen ture.', i => ' data-unassigned="' + (rows[i].assign_status === 'unassigned') + '"');
}

function documents(items) {
  if (!items?.length) return '';
  return '<ul>' + items.map(doc => '<li>' + escaped(statuses[doc.status]) +
    (doc.error ? ' · ' + escaped(doc.error) : '') +
    (doc.files || []).map((file,i) => ' · ' + button('file',file,(doc.kind === 'cmr' ? 'Åbn PDF' : 'Åbn billede ' + (i+1)))).join('') +
    '</li>').join('') + '</ul>';
}

async function tripDetail(id) {
  const [trip, people] = await Promise.all([
    data(client.from('trips').select('id,trip_no,truck,trailer,other_id,driver_id,assign_status,drivers(name),stops(*),shipments(*,cmr_docs(id,status,kind,files,error,sent_at))').eq('id',id).single()),
    readDrivers()
  ]);
  drivers = people;
  const destination = stop => [stop.street,stop.postal||stop.city].filter(Boolean).join(', ');
  const groups = [...trip.stops].sort((a,b)=>a.seq-b.seq);
  if (trip.shipments.some(shipment=>!shipment.stop_id)) groups.push({ id:null,name:'Sendinger uden stop' });
  return '<h1>Tur ' + escaped(trip.trip_no) + '</h1><p>' + escaped([trip.truck,trip.trailer,trip.other_id].filter(Boolean).join(' / ')) +
    '</p><p>' + escaped(trip.drivers?.name || 'Uden chauffør') + ' · ' + escaped(statuses[trip.assign_status]) + '</p>' +
    assignmentForm(trip) + groups.map(stop =>
      '<section class="stop"><h2>' + escaped((stop.seq ? 'Stop ' + stop.seq + ' · ' : '') + (stop.name || '')) +
      '</h2><p>' + escaped([destination(stop),date(stop),[stop.time_from?.slice(0,5),stop.time_to?.slice(0,5)].filter(Boolean).join('–')].filter(Boolean).join(' · ')) +
      '</p>' + (stop.comment ? '<p>' + escaped(stop.comment) + '</p>' : '') +
      table(['Sending','Gods','Status','CMR'],trip.shipments.filter(shipment=>shipment.stop_id===stop.id).map(shipment =>
        cell(shipment.loading_ref || shipment.pickup_name || shipment.dest) +
        cell([shipment.goods?.qty,shipment.goods?.unit,shipment.goods?.kg == null ? '' : shipment.goods.kg+' kg'].filter(value => value != null && value !== '').join(' ')) +
        cell(statuses[shipment.status]) + '<td>' + (documents(shipment.cmr_docs) || '—') + '</td>'
      ),'Ingen sendinger') + '</section>').join('');
}

function driverUrl(driver) {
  const link = new URL('./', location.href);
  link.searchParams.set('t',driver.token);
  return link.href;
}

async function driverList() {
  drivers = await readDrivers();
  return '<h1>Chauffører</h1><button class="primary" data-action="edit-driver" data-id="">Opret chauffør</button>' +
    table(['Navn','Vognmand','ID’er','Status','Personligt link'],drivers.map(driver =>
      '<td>' + button('edit-driver',driver.id,driver.name) + '</td>' + cell(driver.hauler_name) +
        cell(driver.driver_ids.map(item=>item.id_norm).join(', ')) + cell(driver.active?'Aktiv':'Inaktiv') +
        '<td>' + (driver.active ? button('copy',driver.id,'Kopiér link') : '—') + '</td>'
    ),'Der er endnu ingen chauffører.');
}

function driverForm(id) {
  const driver = drivers.find(item=>item.id===id) || { name:'',lang:'en',active:true,driver_ids:[] };
  const input = (label,name,type='text') => '<label>' + label + '<input ' + (name==='name'?'required ':'') +
    'type="' + type + '" name="' + name + '" value="' + escaped(driver[name]) + '"></label>';
  return '<h1>' + (id?'Ret chauffør':'Opret chauffør') + '</h1><form data-form="driver" data-id="' +
    escaped(id) + '"><div class="fields">' + input('Navn','name') + input('Telefon','phone','tel') +
    input('Vognmand','hauler_name') + input('Vognmandens e-mail','hauler_email','email') +
    '<label>Sprog<select name="lang">' + Object.entries(languages).map(([code,text]) =>
      '<option value="' + code + '"' + (driver.lang===code?' selected':'') + '>' + escaped(text) + '</option>'
    ).join('') + '</select></label><label class="inline"><input type="checkbox" name="active"' +
    (driver.active?' checked':'') + '>Aktiv chauffør</label></div><fieldset><legend>Køretøjs-ID’er</legend><div class="fields">' +
    Object.entries(types).map(([type,label]) => '<label>' + label + '<input name="' + type +
      '" placeholder="Adskil flere med komma" value="' + escaped(driver.driver_ids.filter(item =>
        item.kind===type&&item.source==='manual').map(item=>item.id_norm).join(', ')) + '"></label>').join('') +
    '</div>' + (driver.driver_ids.some(item=>item.source==='learned') ? '<p>Lært ved tildeling: ' +
    escaped(driver.driver_ids.filter(item=>item.source==='learned').map(item=>item.id_norm).join(', ')) + '</p>' : '') +
    '</fieldset>' + (id?'<label class="inline"><input type="checkbox" name="rotate">Udsted nyt link og gør det gamle ugyldigt</label>':'') +
    '<div class="actions"><button class="primary">Gem chauffør</button><button type="button" data-action="list-drivers">Tilbage</button></div></form>' +
    (driver.active&&id?'<p>Personligt link <input readonly aria-label="Personligt link" value="' + escaped(driverUrl(driver)) +
    '"> ' + button('copy',id,'Kopiér link') + '</p>':'');
}

async function render(next = view, id = '') {
  view = next;
  const current = ++draw;
  $('#views').querySelectorAll('button').forEach(element => {
    const selected = element.dataset.view === ({ trip:'trips', 'edit-driver':'drivers' }[view] || view);
    if (selected) element.setAttribute('aria-current','page'); else element.removeAttribute('aria-current');
  });
  content.textContent = 'Henter data…';
  try {
    const html = await ({ missing, trips, drivers:driverList, trip:tripDetail, 'edit-driver':driverForm }[view])(id);
    if (current === draw) content.innerHTML = html;
  } catch (error) {
    if (current === draw) { content.textContent = ''; notice(error.message || 'Kunne ikke hente data.',true); }
  }
}

async function sessionChanged(session) {
  const email = session?.user?.email?.toLowerCase();
  $('#logout').hidden = !email;
  $('#login').hidden = Boolean(email);
  $('#desk').hidden = true;
  content.textContent = '';
  ++draw;
  if (!email) return;
  try {
    const authorized = await data(client.rpc('is_dispatcher'));
    if (!authorized) { notice('Denne e-mail er ikke oprettet som disponent.',true); return; }
    $('#desk').hidden = false;
    void render('missing');
  } catch (error) { notice(error.message,true); }
}

if (!client) notice('Testforbindelsen er endnu ikke sat op, eller biblioteket kunne ikke indlæses.',true);
else {
  let identity;
  client.auth.onAuthStateChange((_event, session) => {
    const next = session?.user?.id || null;
    if (next === identity) return;
    identity = next;
    setTimeout(() => { if (next === identity) void sessionChanged(session); }, 0);
  });
  $('#otp').addEventListener('submit',async event=>{
    event.preventDefault();
    const form=event.currentTarget, submit=form.querySelector('button');
    submit.disabled=true;
    try{
      const redirect=new URL('dispo.html',location.href).href;
      await data(client.auth.signInWithOtp({ email:form.elements.email.value.trim(),options:{emailRedirectTo:redirect} }));
      notice('Hvis din e-mail kan bruges til login, får du et loginlink.');
    }catch(error){notice(error.message,true)}
    finally{submit.disabled=false}
  });
  $('#logout').addEventListener('click',async ()=>{
    try { await data(client.auth.signOut()); notice('Du er logget ud.'); }
    catch(error) { notice(error.message,true); }
  });
}

$('#views').addEventListener('click',event=>{
  const selected=event.target.closest('[data-view]');
  if(selected){notice('');void render(selected.dataset.view)}
});

content.addEventListener('change',event=>{
  if(event.target.id==='unassigned'){
    content.querySelectorAll('tr[data-unassigned=false]').forEach(row=>row.hidden=event.target.checked);
  }
});

content.addEventListener('click',async event=>{
  const selected=event.target.closest('[data-action]');
  if(!selected)return;
  const {action,id}=selected.dataset;
  notice('');
  try{
    if(action==='trip'||action==='edit-driver'){await render(action,id);return}
    if(action==='list-drivers'){await render('drivers');return}
    if(action==='copy'){
      await navigator.clipboard.writeText(driverUrl(drivers.find(driver=>driver.id===id)));
      notice('Chaufførens link er kopieret.');
    }
    if(action==='file'){
      const tab=window.open('about:blank','_blank');
      if(!tab)throw new Error('Tillad pop op-vinduer for at åbne bilaget.');
      tab.opener=null;
      try{
        const signed=await data(client.storage.from('cmr').createSignedUrl(id,3600));
        tab.location.replace(signed.signedUrl);
      }catch(error){tab.close();throw error}
    }
  }catch(error){notice(error.message,true)}
});

content.addEventListener('submit',async event=>{
  event.preventDefault();
  const form=event.target, values=new FormData(form), submit=form.querySelector('button');
  submit.disabled=true;
  notice('');
  try{
    if(form.dataset.form==='assign'){
      await data(client.rpc('assign_driver',{p_trip_id:form.dataset.id,p_driver_id:values.get('driver')}));
      await render(view,form.dataset.id);
      notice('Turen er tildelt.');
    }
    if(form.dataset.form==='driver'){
      const driver=Object.fromEntries(['name','phone','lang','hauler_name','hauler_email'].map(key=>[key,values.get(key).trim()]));
      driver.active=values.has('active');
      const ids=Object.keys(types).flatMap(kind=>String(values.get(kind)).split(/[,;\n]+/).map(id=>({id:id.trim(),kind})).filter(item=>item.id));
      const id=await data(client.rpc('save_driver',{p_id:form.dataset.id||null,p_driver:driver,p_ids:ids,p_rotate:values.has('rotate')}));
      drivers=await readDrivers();
      await render('edit-driver',id);
      notice('Chaufføren er gemt.');
    }
  }catch(error){notice(error.message,true)}
  finally{submit.disabled=false}
});
