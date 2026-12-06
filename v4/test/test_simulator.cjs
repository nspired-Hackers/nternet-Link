// Run from v4: node --test test/test_simulator.cjs
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const html = fs.readFileSync(process.env.NLINK_SIMULATOR_HTML || path.join(__dirname, '../tools/gui_simulator.html'), 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];

// Exercise the offline page's keyboard, controls and wire with a deterministic
// clock. The DOM and canvas stand-ins leave drawing to separate browser checks.
function boot() {
  let now = 0;
  const scheduled = [];
  const noop = () => {};
  const canvas = new Proxy({measureText: t => ({width: t.length * 5})}, {get: (obj, k) => obj[k] || noop});
  const elements = new Map();
  function byId(id) {
    if (!elements.has(id)) elements.set(id, {value: id === 'latency' ? '1500' : '', style: {},
      innerHTML: '', textContent: '', focus: noop, appendChild: noop, addEventListener: noop, getContext: () => canvas});
    return elements.get(id);
  }
  const task = (fn, ms, repeat) => scheduled.push({fn, at: now + ms, repeat});
  function advance(ms) {
    const until = now + ms;
    while (scheduled.length) {
      scheduled.sort((a, b) => a.at - b.at);
      if (scheduled[0].at > until) break;
      const t = scheduled.shift();
      now = t.at;
      t.fn();
      if (t.repeat) task(t.fn, t.repeat, t.repeat);
    }
    now = until;
  }
  const context = vm.createContext({document: {getElementById: byId, createElement: () => ({})}, TextEncoder, TextDecoder, performance: {now: () => now},
    setInterval: (fn, ms) => task(fn, ms, ms), setTimeout: (fn, ms) => task(fn, ms, 0)});
  const run = code => vm.runInContext(code, context);
  run(script);
  advance(1000);
  const key = k => run(`keyHandler({key: ${JSON.stringify(k)}, preventDefault() {}})`);
  const click = id => byId(id).onclick({target: byId(id)});
  function join() {
    key('w'); advance(1000); key('Enter'); key('Enter'); advance(1300);
    assert.equal(run('S.wifiConnected'), true);
  }
  function ask(text) {
    key('t'); for (const ch of text) key(ch); key('Enter'); advance(50);
  }
  return {run, key, click, join, ask, advance};
}

test('unplug during a request discards the old reply and permits a fresh request', () => {
  const s = boot(); s.join(); s.ask('old');
  assert.equal(s.run('S.processing'), true);
  s.click('btnAttach'); s.click('btnAttach'); s.advance(2000);
  assert.equal(s.run('S.processing'), false);
  assert.equal(s.run("S.messages.filter(m => m.role === 'assistant').length"), 0);
  assert.equal(s.run('device.sd.chats.length'), 0);
  s.join(); s.ask('new'); s.advance(2000);
  assert.equal(s.run("S.messages.filter(m => m.role === 'assistant').length"), 1);
});

test('failed replacement Wi-Fi join leaves both endpoints offline', () => {
  const s = boot(); s.join(); s.click('btnWifiFail');
  s.key('w'); s.advance(1000); s.key('Enter'); s.key('Enter'); s.advance(1300);
  assert.equal(s.run('S.wifiConnected'), false);
  assert.equal(s.run('device.wifi'), false);
  s.join();
});

test('question and response preserve UTF-8 bytes even across a chunk boundary', () => {
  const s = boot(); s.join();
  const answer = 'a'.repeat(359) + 'π 🧮';
  s.run(`sampleAnswer = () => ${JSON.stringify(answer)}`);
  s.ask('cuánto es π 🧮'); s.advance(2000);
  assert.ok(s.run('device.chatFile.text').includes('cuánto es π 🧮'));
  assert.equal(s.run('S.messages.at(-1).text'), answer);
});

test('CRC fault in a photo reply recovers the body without a second capture', () => {
  const s = boot(); s.join();
  s.key('Enter'); s.advance(50); // A, PROCESSING and SAVED have arrived
  s.click('btnCorrupt'); s.advance(2500);
  assert.equal(s.run('device.sd.photos.length'), 1);
  assert.equal(s.run("S.messages.filter(m => m.role === 'assistant').length"), 1);
});

test('lost first NEWCHAT status repeats the same sequence and opens only one transcript', () => {
  const s = boot();
  s.run(`const deliver = wire.deliver; let dropped = false;
    wire.deliver = function(from, raw, handler) {
      if (from === "esp" && !dropped) { dropped = true; return; }
      deliver.call(this, from, raw, handler);
    }`);
  s.key('n'); s.advance(4000);
  assert.equal(s.run('device.sd.chats.length'), 1);
  assert.equal(s.run('calcClient.pending'), null);
});

test('an acknowledged operation with a lost end frame eventually leaves the thinking screen', () => {
  const s = boot(); s.join();
  s.run(`const deliver = wire.deliver;
    wire.deliver = function(from, raw, handler) {
      if (from === "esp" && raw.startsWith("~1E")) return;
      deliver.call(this, from, raw, handler);
    }`);
  s.ask('slow answer'); s.advance(122000);
  assert.equal(s.run('S.processing'), false);
  assert.equal(s.run('S.statusKind'), 'err');
  s.key('p'); s.advance(100); assert.match(s.run('S.status'), /Pong/);
});

test('overlong UTF-8 input stays editable and sends no partial question', () => {
  const s = boot(); s.join();
  s.ask('π'.repeat(180)); // ASK prefix + 360 UTF-8 bytes exceeds the 363-byte limit
  assert.equal(s.run('S.status'), 'COMMAND_TOO_LONG');
  assert.equal(s.run('S.inputMode'), true);
  assert.equal(s.run('device.sd.chats.length'), 0);
  s.key('Backspace'); s.key('Enter'); s.advance(2000);
  assert.equal(s.run("S.messages.filter(m => m.role === 'assistant').length"), 1);
});

test('dropping Wi-Fi during a photo keeps the JPEG and permits a new request after joining', () => {
  const s = boot(); s.join();
  s.key('Enter'); s.advance(50); s.click('btnDropWifi'); s.advance(2000);
  assert.equal(s.run('S.processing'), false);
  assert.equal(s.run('S.status'), 'NO_WIFI');
  assert.equal(s.run('device.sd.photos.length'), 1);
  assert.equal(s.run('device.sd.chats.length'), 0);
  s.join(); s.ask('new'); s.advance(2000);
  assert.equal(s.run("S.messages.filter(m => m.role === 'assistant').length"), 1);
});

test('BUSY and provider errors finish the request and the following ask succeeds', () => {
  const s = boot(); s.join();
  s.click('btnBusy'); s.ask('busy');
  assert.equal(s.run('S.status'), 'BUSY');
  s.click('btnApiFail'); s.ask('try again'); s.advance(2000);
  assert.match(s.run('S.status'), /HTTP 429/);
  assert.equal(s.run('S.processing'), false);
  s.ask('now'); s.advance(2000);
  assert.equal(s.run("S.messages.filter(m => m.role === 'assistant').length"), 1);
});

test('damaged END type recovers complete response after an intact data frame', () => {
  const s = boot(); s.join();
  s.run(`const deliver = wire.deliver; let sent = false;
    wire.deliver = function(from, raw, handler) {
      if (!sent && from === "esp" && raw.startsWith("~1E")) { raw = raw.replace("~1E", "~1D"); sent = true; }
      deliver.call(this, from, raw, handler);
    }`);
  s.ask('question'); s.advance(4000);
  assert.equal(s.run("S.messages.filter(m => m.role === 'assistant').length"), 1);
});
