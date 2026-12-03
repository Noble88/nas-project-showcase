'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const read = name => fs.readFileSync(path.join(__dirname, name), 'utf8');

test('shipped viewer has only declared local inputs and no connected/native/persistent surface', () => {
  const html = read('index.html');
  assert.deepEqual([...html.matchAll(/(?:src|href)="([^"]+)"/g)].map(m => m[1]).sort(), ['core.js', 'fixture-shell.js', 'presentation.js', 'style.css', 'ui.js']);
  for (const directive of ["default-src 'none'", "connect-src 'none'", "form-action 'none'", "object-src 'none'", "frame-src 'none'"]) assert.ok(html.includes(directive));
  const forbidden = /\b(fetch|XMLHttpRequest|WebSocket|EventSource|Worker|SharedWorker|ServiceWorker|localStorage|sessionStorage|indexedDB|eval|Function|require|importScripts|sendBeacon|showOpenFilePicker|showSaveFilePicker)\s*[.(]|\bimport\s*\(|\b(innerHTML|outerHTML|cookie)\b|https?:\/\/|(?:NASProcesses|169\.254\.|100\.96\.|TaskSystemDB\.sqlite)/;
  for (const name of ['core.js', 'fixture-shell.js', 'presentation.js', 'ui.js']) assert.equal(forbidden.test(read(name)), false, name);
  assert.equal(/@import|url\s*\(/.test(read('style.css')), false);
});

test('actual Core and fixture Shell execute without filesystem, process or networking globals', async () => {
  const context = vm.createContext({ structuredClone, setTimeout }, { codeGeneration: { strings: false, wasm: false } });
  for (const name of ['core.js', 'fixture-shell.js']) new vm.Script(read(name), { filename: name }).runInContext(context);
  await new vm.Script(`
    globalThis.shell = new TccFixtures.FixtureShell();
    globalThis.core = new TccCore.WorkspaceCore(shell);
    core.browse('tasks').then(() => core.open('tasks', 't-reader', 'aside'));
  `).runInContext(context);
  assert.equal(context.core.snapshot().aside.status, 'ready');
  for (const name of ['process', 'require', 'fetch', 'WebSocket']) assert.equal(new vm.Script('typeof ' + name).runInContext(context), 'undefined');
});
