'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { WorkspaceCore, transferIntent } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
const { condition } = require('./presentation.js');
const fresh = () => { const shell = new FixtureShell(); return { shell, core: new WorkspaceCore(shell) }; };
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };

test('copy retains source and independently preserves loaded exploration state without a read or read-event', async () => {
  const { core, shell } = fresh(); await core.browse('preservation');
  core.present({ filter: 'atlas', descending: true }); core.select('p-atlas');
  core.rememberViewport(core.snapshot().main.sessionId, { top: 42, left: 20 });
  const source = core.snapshot().main, history = core.historyState(), calls = { ...shell.calls }, events = core.journal.read();
  const result = core.clone('main', 'right'), copied = core.snapshot().aside;
  assert.equal(result.copied, true); assert.deepEqual(core.snapshot().main, source); assert.deepEqual(core.historyState(), history);
  assert.notEqual(copied.sessionId, source.sessionId); assert.notEqual(copied.logScopeId, source.logScopeId); assert.equal(copied.requestId, undefined);
  assert.equal(copied.selected, source.selected); assert.equal(copied.filter, source.filter); assert.equal(copied.descending, source.descending);
  assert.deepEqual(copied.rows, source.rows); assert.deepEqual(copied.viewport, source.viewport);
  assert.equal(copied.observedAt, source.observedAt); assert.equal(copied.freshness, 'stale'); assert.match(condition(copied).message, /Copied Display.*Not Refreshed.*Old Observation/);
  assert.deepEqual(shell.calls, calls); assert.deepEqual(core.journal.read(), events); assert.deepEqual(core.journal.read(copied.logScopeId), []);
  core.present({ filter: '' }, 'aside'); core.rememberViewport(copied.sessionId, { top: 7, left: 0 });
  core.pane('aside').rows[0].title = 'Local independence check';
  assert.deepEqual(core.snapshot().main, source);
});

test('copied record has independent data and refresh/log scope; no duplicate original events', async () => {
  const { core, shell } = fresh(); await core.open('tasks', 't-reader'); const source = core.snapshot().main;
  core.clone('main', 'right'); const cloned = core.snapshot().aside, oldEvents = core.journal.read(source.logScopeId);
  core.pane('aside').record.body = 'Only the copy changes'; assert.equal(core.snapshot().main.record.body, source.record.body);
  const count = shell.calls.read; await core.refresh('aside');
  assert.equal(shell.calls.read, count + 1); assert.equal(core.snapshot().aside.sessionId, cloned.sessionId);
  assert.equal(core.snapshot().aside.logScopeId, cloned.logScopeId); assert.equal(core.snapshot().aside.copied, undefined);
  assert.equal(core.journal.read(cloned.logScopeId).length, 2); assert.deepEqual(core.journal.read(source.logScopeId), oldEvents);
  assert.deepEqual(core.snapshot().main, source);
});

test('original pending reply never resolves a copied loading display, even after original moves', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  const pending = core.open('tasks', 't-reader'); const sourceSession = core.snapshot().main.sessionId;
  core.clone('main', 'right'); const copyTab = core.tabs('aside')[0].id, copied = core.snapshot().aside;
  assert.equal(copied.status, 'unknown'); assert.match(copied.message, /unfinished read.*Refresh explicitly/);
  core.move('main', 'right');
  d.resolve({ status: 'unknown', message: 'Original reply only' }); assert.equal((await pending).presentation, 'applied');
  assert.equal(core.snapshot().aside.sessionId, sourceSession); assert.equal(core.snapshot().aside.message, 'Original reply only');
  core.activateTab('aside', copyTab); assert.deepEqual(core.snapshot().aside, copied);
});

test('copy of a pending refresh retains old data honestly; closing source does not revive its request', async () => {
  const { core, shell } = fresh(); await core.browse('tasks', 'aside'); const original = core.snapshot().aside;
  const d = deferred(); shell.list = () => d.promise; const pending = core.refresh('aside');
  const destination = core.clone('aside', 'right').to, copied = core.snapshot()[destination];
  assert.equal(copied.status, 'unknown'); assert.equal(copied.freshness, 'stale'); assert.deepEqual(copied.rows, original.rows);
  core.closeWindow('aside'); d.resolve({ status: 'failed', message: 'Late' });
  assert.equal((await pending).presentation, 'ignored'); assert.deepEqual(core.snapshot()[destination], copied);
  assert.deepEqual(core.journal.read(copied.logScopeId), []);
});

test('copy preserves failed, partial and unavailable conditions instead of claiming a new success', async () => {
  const { core, shell } = fresh(); const list = shell.list.bind(shell);
  shell.list = async q => ({ ...(await list(q)), complete: false }); await core.browse('tasks');
  core.clone('main', 'right'); assert.equal(core.snapshot().aside.complete, false); assert.match(condition(core.snapshot().aside).message, /Partial Result/);
  shell.list = async () => ({ status: 'failed', message: 'Read failed' }); await core.refresh(); core.clone('main', 'right');
  assert.equal(core.snapshot().aside.status, 'failed'); assert.equal(core.snapshot().aside.retained, true); assert.match(condition(core.snapshot().aside).message, /Read failed/);
  shell.list = async () => ({ status: 'unavailable', message: 'Disabled by fictional provider' }); await core.refresh(); core.clone('main', 'right');
  assert.equal(core.snapshot().aside.rows, undefined); assert.equal(condition(core.snapshot().aside).blocking, true);
});

test('copy destination ordering, side-to-side identity and Main displacement retain source tabs', async () => {
  const { core, shell } = fresh(); await core.browse('tasks', 'aside'); const first = core.tabs('aside')[0];
  await core.open('preservation', 'p-atlas'); core.clone('main', 'right');
  const tabs = core.tabs('aside'); assert.equal(tabs.length, 2); assert.equal(tabs[0].active, true); assert.equal(tabs[1].id, first.id);
  const source = core.snapshot().aside, tabState = core.tabs('aside'), far = core.clone('aside', 'right').to;
  assert.deepEqual(core.tabs('aside'), tabState); assert.notEqual(core.tabs(far)[0].id, tabs[0].id);
  await core.browse('tasks'); const displaced = core.snapshot().main, calls = { ...shell.calls };
  core.clone('aside', 'left'); assert.deepEqual(core.snapshot().aside, source); assert.notEqual(core.snapshot().main.sessionId, source.sessionId);
  core.navigateHistory('back'); assert.equal(core.snapshot().main.catalogId, displaced.catalogId); assert.deepEqual(shell.calls, calls);
});

test('copies skip condensed windows and respect explicit new/farthest destinations and blocked left', async () => {
  const { core } = fresh(); await core.browse('tasks'); core.collapseWindow('aside');
  const far = core.clone('main', 'right').to; assert.notEqual(far, 'aside'); assert.equal(core.tabs('aside').length, 0); assert.equal(core.isCollapsed('aside'), true);
  const newest = core.clone('main', 'right', 'new').to; assert.notEqual(newest, far);
  assert.equal(core.clone('main', 'right', 'farthest').to, newest);
  core.collapseWindow('main'); core.collapseWindow(far); const state = core.snapshot(), order = core.paneIds();
  assert.equal(core.clone(newest, 'left').copied, false); assert.deepEqual(core.snapshot(), state); assert.deepEqual(core.paneIds(), order);
});

test('empty/Home and invalid copies do not add destinations or mutate source state', async () => {
  const { core } = fresh(); assert.equal(core.clone('aside', 'right').copied, false);
  core.home(); assert.equal(core.clone('main', 'right').copied, false);
  await core.browse('tasks'); const before = core.snapshot(), panes = core.paneIds();
  assert.throws(() => core.clone('main', 'left', 'new')); assert.throws(() => core.clone('main', 'right', 'invalid'));
  assert.deepEqual(core.snapshot(), before); assert.deepEqual(core.paneIds(), panes);
});

test('Ctrl retains the same adjacent/farthest/new destination map; unsupported gestures remain inert', () => {
  for (const input of [{ button: 0 }, { key: 'Enter' }, { key: ' ' }]) assert.equal(transferIntent({ ...input, ctrlKey: true }, 'right'), 'adjacent');
  for (const input of [{ button: 2 }, { key: 'Enter', altKey: true }]) assert.equal(transferIntent({ ...input, ctrlKey: true }, 'right'), 'farthest');
  assert.equal(transferIntent({ button: 0, ctrlKey: true, shiftKey: true }, 'right'), 'new');
  for (const input of [{ button: 1, ctrlKey: true }, { button: 0, metaKey: true }, { key: 'Enter', ctrlKey: true, shiftKey: true }]) assert.equal(transferIntent(input, 'left'), null);
});
