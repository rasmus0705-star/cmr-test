/*
 * CMR-API: chaufførens datalag til PWA'en. Kræver config.js (window.CMR_CONFIG). Ingen andre afhængigheder.
 *
 *   CMR.init()                      → token (fra ?t=… eller gemt) eller null. Fjerner ?t= fra adresselinjen.
 *   await CMR.load()                → { driver, vehicleIds, contacts, trips, offline, loadedAt }
 *   await CMR.submit({ shipmentId, kind:'cmr'|'nosig', files:[Blob], recipients:[…], reason, note, gps })
 *                                   → job-id. Lægges i udbakken (IndexedDB) og sendes, så snart der er net.
 *   await CMR.pending()             → jobs i udbakken: [{ id, shipmentId, kind, state:'waiting'|'failed', error, createdAt }]
 *   await CMR.discard(jobId)        → fjern et fejlet job
 *   CMR.flush()                     → prøv at sende nu (kører også automatisk)
 *   CMR.on('queue'|'sent'|'failed'|'data'|'invalid', fn)
 *   CMR.position()                  → '55.12345,10.12345,15' eller null (højst 8 sek.)
 *
 * Statusser på en sending: missing (mangler) · queued (modtaget af serveren, mail på vej) · sent · closed (lukket af dispo).
 * Lokalt: en sending med et job i udbakken vises som "Venter på net".
 */
(function (root) {
  'use strict';
  var C = root.CMR_CONFIG || {};
  var BASE = String(C.SUPABASE_URL || '').replace(/\/$/, '');
  var KEY = C.SUPABASE_ANON_KEY || '';
  var BUCKET = C.BUCKET || 'cmr';
  var LS_TOKEN = 'cmr.token', LS_DATA = 'cmr.data';
  var listeners = {}, token = null, flushing = null, timer = null, initialized = false;
  var configured = /^(https:\/\/[^/]+|http:\/\/(127[.]0[.]0[.]1|localhost)(:[0-9]+)?)$/.test(BASE)
    && /^(sb_publishable_|eyJ)/.test(KEY);
  function localGet(key) { try { return localStorage.getItem(key); } catch (e) { return null; } }
  function localSet(key,value) { try { if (value === null) localStorage.removeItem(key); else localStorage.setItem(key,value); } catch (e) {} }
  function report(error) { emit('error', error); }
  var validToken = function (value) { return /^[A-Za-z0-9_-]{8,128}$/i.test(value || ''); };


  function emit(ev, data) { (listeners[ev] || []).forEach(function (fn) { try { fn(data); } catch (e) { console.error(e); } }); }
  function headers(extra) {
    var h = { apikey: KEY };
    if (KEY.indexOf('eyJ') === 0) h.Authorization = 'Bearer ' + KEY;   // gammel anon-nøgle (JWT)
    for (var k in extra) h[k] = extra[k];
    return h;
  }
  function uuid() {
    if (root.crypto && crypto.randomUUID) return crypto.randomUUID();
    return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function (c) {
      var r = Math.random() * 16 | 0; return (c === 'x' ? r : (r & 3 | 8)).toString(16);
    });
  }

  // Fejl fra serveren: .status (HTTP), .business = true når serveren afviste indholdet (ikke netværk)
  async function call(path, opt) {
    var res;
    try { res = await fetch(BASE + path, opt); }
    catch (e) { var ne = new Error('Ingen forbindelse'); ne.network = true; throw ne; }
    var text = await res.text(), body = null;
    try { body = text ? JSON.parse(text) : null; } catch (e) { body = text; }
    if (!res.ok) {
      var err = new Error((body && (body.message || body.error)) || ('HTTP ' + res.status));
      err.status = res.status; err.body = body;
      err.business = res.status >= 400 && res.status < 500 && res.status !== 408 && res.status !== 429;
      err.invalidLink = body?.code === '28000' || /Ugyldigt link/.test(err.message);
      throw err;
    }
    return body;
  }
  function rpc(fn, args) {
    return call('/rest/v1/rpc/' + (C.RPC_PREFIX || '') + fn, { method: 'POST', headers: headers({ 'Content-Type': 'application/json' }), body: JSON.stringify(args) });
  }
  async function upload(path, blob) {
    try {
      await call('/storage/v1/object/' + BUCKET + '/' + path.split('/').map(encodeURIComponent).join('/'), {
        method: 'POST', headers: headers({ 'Content-Type': blob.type || 'application/octet-stream', 'x-upsert': 'false' }), body: blob,
      });
    } catch (e) {
      // Filen kom op i et tidligere forsøg
      if (e.status === 409 || (e.status === 400 && /exist|duplicate/i.test(e.message + JSON.stringify(e.body || '')))) return;
      throw e;
    }
  }

  // ---------- Udbakke i IndexedDB ----------
  var dbp = null;
  function db() {
    if (!dbp) dbp = new Promise(function (resolve, reject) {
      var r = indexedDB.open('cmr-outbox', 1);
      r.onupgradeneeded = function () { r.result.createObjectStore('jobs', { keyPath: 'id' }); };
      r.onsuccess = function () { resolve(r.result); };
      r.onerror = function () { dbp = null; reject(r.error); };
    });
    return dbp;
  }
  function store(mode, fn) {
    return db().then(function (d) {
      return new Promise(function (resolve, reject) {
        var tx = d.transaction('jobs', mode), st = tx.objectStore('jobs'), out;
        var req = fn(st);
        if (req) {
          var onSuccess = req.onsuccess;
          req.onsuccess = function (ev) { out = req.result; if (onSuccess) onSuccess.call(req,ev); };
        }
        tx.oncomplete = function () { resolve(out); };
        tx.onabort = function () { reject(tx.error || new Error('Udbakken kunne ikke gemmes')); };
      });
    });
  }
  var allJobs = function () { return store('readonly', function (s) { return s.getAll(); }).then(function (l) { return (l || []).filter(function (j) { return token && j.token === token; }).sort(function (a, b) { return a.createdAt - b.createdAt; }); }); };
  var putJob = function (j) { return store('readwrite', function (s) { return s.put(j); }); };
  var delJob = function (id) { return store('readwrite', function (s) { return s.delete(id); }); };

  async function emitQueue() {
    var jobs = await allJobs();
    emit('queue', { count: jobs.length, failed: jobs.filter(function (j) { return j.state === 'failed'; }).length });
    return jobs;
  }

  // ---------- Offentlige funktioner ----------
  var CMR = {
    on: function (ev, fn) { (listeners[ev] = listeners[ev] || []).push(fn); return CMR; },
    get token() { return token; },
    get configured() { return configured; },
    setToken: function (value) {
      var next = validToken(value) ? value : null;
      if (next !== localGet(LS_TOKEN)) localSet(LS_DATA,null);
      localSet(LS_TOKEN,next);
      token = next;
      return token;
    },

    init: function () {
      var u = new URL(location.href);
      if (u.searchParams.has('t')) {
        CMR.setToken(u.searchParams.get('t'));
        u.searchParams.delete('t');
        history.replaceState(null, '', u.pathname + (u.search || '') + u.hash);
      } else {
        token = localGet(LS_TOKEN) || localGet('cmr-driver-token');
        if (token) CMR.setToken(token);
      }
      if (!initialized && typeof root.addEventListener === 'function') {
        initialized = true;
        root.addEventListener('online', function () { CMR.flush().catch(report); });
        document.addEventListener('visibilitychange', function () { if (!document.hidden) CMR.flush().catch(report); });
      }
      return token;
    },

    forget: function () { CMR.setToken(null); localSet('cmr-driver-token',null); },

    cached: function () { try { return token ? JSON.parse(localGet(LS_DATA)) : null; } catch (e) { return null; } },

    load: async function () {
      if (!token) throw Object.assign(new Error('Intet link'), { invalidLink: true });
      var requested = token;
      try {
        var data = await rpc('get_driver_data', { p_token: requested });
        if (requested !== token) throw new Error('Chaufføren blev skiftet');
        data.loadedAt = new Date().toISOString(); data.offline = false;
        localSet(LS_DATA, JSON.stringify(data));
        emit('data', data);
        return data;
      } catch (e) {
        if (requested !== token) throw e;
        if (e.invalidLink) { CMR.forget(); emit('invalid', e); throw e; }
        var c = CMR.cached();
        if (c && e.network) { c.offline = true; emit('data', c); return c; }
        throw e;
      }
    },

    submit: async function (o) {
      if (!token) throw new Error('Intet link');
      if (!o || !o.shipmentId || !o.files || !o.files.length) throw new Error('Sending og fil mangler');
      if (!o.recipients || !o.recipients.length) throw new Error('Vælg mindst én modtager');
      var job = {
        id: uuid(), token: token, shipmentId: o.shipmentId, kind: o.kind === 'nosig' ? 'nosig' : 'cmr',
        files: o.files.map(function (b) { return b; }), uploaded: [], recipients: o.recipients.slice(),
        reason: o.reason || null, note: o.note || null, gps: o.gps || null, state: 'waiting', error: null,
        createdAt: Date.now(), tries: 0,
      };
      var enqueue = function () {
        return store('readwrite',function (st) {
          var request = st.getAll();
          request.onsuccess = function () {
            if (request.result.some(function (item) {return item.token === job.token && item.shipmentId === job.shipmentId;})) return;
            st.add(job);
          };
          return request;
        }).then(function (items) {
          if (items.some(function (item) {return item.token === job.token && item.shipmentId === job.shipmentId;})) {
            throw new Error('Denne sending ligger allerede i udbakken');
          }
        });
      };
      await enqueue();
      await emitQueue();
      CMR.flush().catch(report);
      return job.id;
    },

    pending: function () { return allJobs().then(function (l) { return l.map(function (j) {
      return { id: j.id, shipmentId: j.shipmentId, kind: j.kind, state: j.state, error: j.error, createdAt: j.createdAt, tries: j.tries };
    }); }); },

    discard: async function (id) {
      var jobs = await allJobs(), job = jobs.find(function (item) {return item.id === id;});
      if (job && job.state === 'failed') await delJob(id);
      await emitQueue();
    },

    retry: async function (id) {
      var jobs = await allJobs(), j = jobs.find(function (x) { return x.id === id; });
      if (j && j.state === 'failed') { j.state = 'waiting'; j.error = null; j.tries = 0; await putJob(j); await emitQueue(); CMR.flush().catch(report); }
    },

    flush: function () {
      if (!configured || !token || !navigator.onLine) return Promise.resolve();
      if (flushing) return flushing;
      var requested = token;
      var deliver = async function () {
        if (requested !== token) return;
        var jobs = await allJobs(), sent = 0;
        for (var i = 0; i < jobs.length; i++) {
          var j = jobs[i];
          if (requested !== token) break;
          if (j.state === 'failed') continue;
          try {
            for (var k = 0; k < j.files.length; k++) {
              if (j.uploaded[k]) continue;
              var f = j.files[k];
              var ext = /pdf/.test(f.type) ? 'pdf' : /png/.test(f.type) ? 'png' : 'jpg';
              var path = j.token + '/' + j.shipmentId + '/' + j.id + '-' + (k + 1) + '.' + ext;
              await upload(path, f);
              j.uploaded[k] = path;
              await putJob(j);
            }
            await rpc('submit_cmr', {
              p_token: j.token, p_shipment_id: j.shipmentId, p_kind: j.kind, p_files: j.uploaded, p_recipients: j.recipients,
              p_reason: j.reason, p_note: j.note, p_gps: j.gps, p_client_id: j.id,
            });
            await delJob(j.id);
            sent++;
            emit('sent', { id: j.id, shipmentId: j.shipmentId, kind: j.kind });
          } catch (e) {
            j.tries++;
            if (e.network) { await putJob(j); break; }          // intet net: prøv igen senere
            if (e.business || j.tries >= 5) { j.state = 'failed'; j.error = e.message; emit('failed', { id: j.id, shipmentId: j.shipmentId, error: e.message }); }
            await putJob(j);
            if (e.invalidLink && requested === token) { CMR.forget(); emit('invalid', e); break; }
          }
        }
        var left = await emitQueue();
        clearTimeout(timer);
        if (left.some(function (x) { return x.state === 'waiting'; })) timer = setTimeout(function () { CMR.flush().catch(report); }, 30000);
        if (sent) CMR.load().catch(function () {});
        return { sent: sent, left: left.length };
      };
      var work = navigator.locks ? navigator.locks.request('cmr-outbox:'+requested,deliver) : deliver();
      flushing = work.finally(function () { flushing = null; });
      return flushing;
    },

    position: function () {
      return new Promise(function (resolve) {
        if (!navigator.geolocation) return resolve(null);
        navigator.geolocation.getCurrentPosition(function (p) {
          resolve(p.coords.latitude.toFixed(5) + ',' + p.coords.longitude.toFixed(5) + ',' + Math.round(p.coords.accuracy));
        }, function () { resolve(null); }, { enableHighAccuracy: true, timeout: 8000, maximumAge: 60000 });
      });
    },
  };

  root.CMR = CMR;
})(typeof globalThis !== 'undefined' ? globalThis : this);
