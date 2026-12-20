// Run with Node; exercises the actual generation-capability native bridge.
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const path = require('node:path');
const { webcrypto } = require('node:crypto');
const source = fs.readFileSync(path.join(__dirname, '../Scripts/UI/Controls/WebViewEditor/minerva_bridge.gd'), 'utf8')
  .split('"""')[1].replace('<script>', '').replace('</script>', '')
  .replaceAll('__MINERVA_DOCUMENT_CAPABILITY__', 'fixture-capability');

(async () => {
  let sends = 0, dataSends = 0, api;
  let refusal = null;
  let lastMessage;
  const deliver = raw => {
    sends++;
    const message = JSON.parse(raw);
    lastMessage = message;
    assert.equal(message.capability, 'fixture-capability');
    queueMicrotask(() => api._ipcReply(refusal
      ? {id: message.id, success: false, ...refusal}
      : {id: message.id, success: true, result: {ok: true, type: message.type}}));
  };
  const window = {sendIpcMessage: deliver, sendIpcData: raw => { dataSends++; deliver(raw); }};
  const context = {window, TextEncoder, console, crypto: webcrypto,
    setTimeout, clearTimeout, queueMicrotask};
  vm.runInNewContext(source, context);
  api = window.minerva;
  assert.deepEqual(await api.call('minerva_probe', {}), {ok: true, type: 'minerva.call'});
  assert.deepEqual(await api.pluginIPC('probe', {}), {ok: true, type: 'probe'});
  await assert.rejects(api.call('minerva_probe', {text: '🙂'.repeat(17000)}), /payload_too_large/);
  await assert.rejects(api.pluginIPC('probe', {text: '🙂'.repeat(17000)}), /payload_too_large/);
  assert.equal(sends, 2, 'oversize requests never send native IPC');
  window.__MINERVA_PANEL = {paired_document: true, bulk_payload_bytes: 8 * 1024 * 1024 - 5};
  const text = '🙂'.repeat(17000);
  assert.deepEqual(await api.pluginIPC('probe', {text}, {bulk: true}), {ok: true, type: 'probe'});
  assert.equal(lastMessage.bulk, true);
  assert.equal(lastMessage.payload.text, text);
  await api.document.replace(text, 17);
  assert.equal(lastMessage.type, 'minerva.document.edit');
  assert.deepEqual(lastMessage.payload, {text, version: 17});
  await assert.rejects(api.pluginIPC('probe', {text: 'x'.repeat(8 * 1024 * 1024)}, {bulk: true}), /payload_too_large/);
  assert.equal(sends, 4, 'requests above the bulk budget never send native IPC');
  assert.equal(dataSends, 2, 'only opted-in requests use the native data channel');
  assert.equal(api.getSpreadsheet, undefined);
  assert.equal(api.updateSpreadsheet, undefined);
  for (const code of ['tool_not_found', 'capability_not_granted', 'provider_stopped', 'payload_too_large']) {
    refusal = {error_code: code, error_message: 'native ' + code};
    await assert.rejects(api.call('minerva_sheets_get_data', {}), error =>
      error.code === code && error.message === refusal.error_message);
  }
  refusal = {error: 'Legacy failure message'};
  await assert.rejects(api.call('minerva_probe', {}), error =>
    error.message === refusal.error && error.code === undefined);
  let failures = 0;
  api.onIPCError(() => failures++);
  api._dispatchIPCError({error_code: 'payload_too_large'});
  assert.equal(failures, 1, 'delivery failure is explicit, separate from state');
  console.log('PASS: CEF native calls, capability framing, bounds and replies');
})().catch(error => { console.error(error); process.exitCode = 1; });
