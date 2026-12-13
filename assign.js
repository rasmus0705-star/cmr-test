'use strict';

(async () => {
  const url = new URL(location.href);
  const link = url.searchParams.get('l');
  const driverId = url.searchParams.get('d');
  for (const key of ['l','d']) url.searchParams.delete(key);
  history.replaceState(null, '', url);
  const message = document.querySelector('#assignment');
  const confirm = document.querySelector('#confirm');
  if (!DriverApi.configured) {
    message.textContent = 'Testforbindelsen er endnu ikke sat op.';
    return;
  }
  if (!/^[a-f0-9]{24,64}$/i.test(link || '') || !/^[a-f0-9-]{36}$/i.test(driverId || '')) {
    message.textContent = 'Linket er ugyldigt.';
    return;
  }
  const args = { p_link_token: link, p_driver_id: driverId };
  let assignment;
  try {
    assignment = await DriverApi.rpc('preview_assignment', args);
    if (!assignment) { message.textContent = 'Linket er brugt eller udløbet.'; return; }
  } catch {
    message.textContent = 'Kunne ikke hente tildelingen. Åbn linket fra mailen igen.';
    return;
  }
  message.textContent = 'Giv tur ' + assignment.tripNo + ' til ' + assignment.driver + '?';
  confirm.hidden = false;
  confirm.addEventListener('click', async () => {
    confirm.disabled = true;
    try {
      const tripNo = await DriverApi.rpc('assign_by_link', args);
      message.textContent = 'Tur ' + tripNo + ' er givet til ' + assignment.driver + '.';
      confirm.hidden = true;
    } catch (error) {
      message.textContent = error.message || 'Tildelingen kunne ikke gennemføres.';
      confirm.disabled = false;
    }
  });
})();
