'use strict';

const DriverApi = (() => {
  const config = window.CMR_CONFIG;
  const configured = /^https:\/\/[^/]+\/?$/.test(config.SUPABASE_URL) &&
    Boolean(config.SUPABASE_ANON_KEY) && !config.SUPABASE_ANON_KEY.startsWith('sb_secret_');
  const root = config.SUPABASE_URL.replace(/\/$/, '');

  async function request(path, body, contentType) {
    const headers = { apikey: config.SUPABASE_ANON_KEY, 'Content-Type': contentType };
    if (!config.SUPABASE_ANON_KEY.startsWith('sb_publishable_')) headers.Authorization = 'Bearer ' + config.SUPABASE_ANON_KEY;
    const response = await fetch(root + path, { method: 'POST', headers, body, cache: 'no-store',
      signal: AbortSignal.timeout(25000) });
    const data = await response.json().catch(() => null);
    if (!response.ok) throw Object.assign(new Error(data?.message || 'HTTP ' + response.status),
      { status: response.status, code: data?.code, body: data });
    return data;
  }

  const rpc = (name, args) => request('/rest/v1/rpc/' + name, JSON.stringify(args), 'application/json');
  async function upload(path, blob) {
    try {
      await request('/storage/v1/object/cmr/' + path.split('/').map(encodeURIComponent).join('/'), blob, blob.type);
    } catch (error) {
      // Retry the same randomly assigned names after a successful upload with a lost response.
      if (error.status !== 409 && String(error.body?.statusCode) !== '409' &&
          error.body?.error !== 'Duplicate') throw error;
    }
  }

  let database;
  function open() {
    if (!database) {
      database = new Promise((resolve, reject) => {
        const opening = indexedDB.open('cmr-driver', 1);
        opening.onupgradeneeded = () => opening.result.createObjectStore('outbox', { keyPath: 'id' });
        opening.onsuccess = () => resolve(opening.result);
        opening.onerror = () => reject(opening.error);
      }).catch(error => { database = null; throw error; });
    }
    return database;
  }

  async function outbox(mode, operation) {
    const db = await open();
    return new Promise((resolve, reject) => {
      const transaction = db.transaction('outbox', mode);
      const result = operation(transaction.objectStore('outbox'));
      transaction.oncomplete = () => resolve(result.result);
      transaction.onabort = () => reject(transaction.error || new Error('Outbox transaction interrupted'));
    });
  }

  const pending = async token => (await outbox('readonly', store => store.getAll())).filter(item => item.token === token);
  const enqueue = item => outbox('readwrite', store => store.add(item));
  const set = item => outbox('readwrite', store => store.put(item));
  const remove = id => outbox('readwrite', store => store.delete(id));

  function pdfOf(images) {
    if (!window.jspdf) throw new Error('PDF-biblioteket er ikke hentet endnu. Åbn appen med internet og prøv igen.');
    const { jsPDF } = window.jspdf;
    const pdf = new jsPDF({ orientation: 'portrait', format: 'a4', unit: 'mm', compress: true });
    images.forEach((image, i) => {
      if (i) pdf.addPage();
      const bounds = pdf.getImageProperties(image);
      const scale = Math.min(194 / bounds.width, 281 / bounds.height);
      const width = bounds.width * scale;
      const height = bounds.height * scale;
      pdf.addImage(image, 'JPEG', (210 - width) / 2, (297 - height) / 2, width, height);
    });
    return pdf.output('blob');
  }

  return { configured, config, rpc, upload, pending, enqueue, set, remove, pdfOf };
})();
