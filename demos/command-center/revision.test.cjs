'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { WorkspaceCore, MIN_COLUMN, MIN_PANE } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
const { condition } = require('./presentation.js');
const fresh = () => { const shell = new FixtureShell(); return { shell, core: new WorkspaceCore(shell) }; };
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };

test('transfer preserves session, selection, search and sort without a provider read', async () => {
  const { core, shell } = fresh(); await core.browse('preservation');
  core.present({ filter: 'atlas', descending: true }); core.select('p-atlas');
  const before = core.snapshot().main, calls = { ...shell.calls };
  const result = core.move('main', 'right');
  assert.equal(result.swapped, false); assert.equal(core.snapshot().main.kind, 'home');
  assert.deepEqual(core.snapshot().aside, before); assert.deepEqual(shell.calls, calls);
});
test('occupied Main replacement retains its prior view in history without swapping', async () => {
  const { core, shell } = fresh(); await core.open('preservation', 'p-atlas'); await core.browse('tasks', 'aside');
  const before = core.snapshot(), calls = { ...shell.calls };
  assert.equal(core.move('aside', 'left').swapped, false);
  assert.deepEqual(core.snapshot().main, before.aside); assert.equal(core.snapshot().aside.status, 'empty');
  core.navigateHistory('back'); assert.equal(core.snapshot().main.record.id, before.main.record.id);
  assert.notEqual(core.snapshot().main.sessionId, before.main.sessionId);
  assert.deepEqual(shell.calls, calls);
});
test('new-rightmost transfer keeps occupied neighbors and vacates the source', async () => {
  const { core } = fresh(); await core.open('preservation', 'p-atlas'); await core.browse('tasks', 'aside');
  const before = core.snapshot(); const result = core.move('main', 'right', 'new');
  assert.equal(core.paneIds().length, 3); assert.equal(result.swapped, false);
  assert.equal(core.snapshot().main.kind, 'home'); assert.deepEqual(core.snapshot().aside, before.aside);
  assert.deepEqual(core.snapshot()[result.to], before.main);
  const second = core.move(result.to, 'right');
  assert.equal(core.paneIds().length, 4); assert.equal(core.snapshot()[result.to].status, 'empty');
  assert.equal(core.snapshot()[second.to].sessionId, before.main.sessionId);
});
test('pending read follows the moved session and cannot overwrite the source', async () => {
  const { core, shell } = fresh(); const d = deferred(); const original = shell.read.bind(shell);
  shell.read = req => req.resourceId === 'p-atlas' ? d.promise : original(req);
  const pending = core.open('preservation', 'p-atlas'); const session = core.snapshot().main.sessionId;
  core.move('main', 'right'); await core.browse('tasks');
  d.resolve({ status: 'ready', observedAt: '2026-11-29T00:00:00Z', freshness: 'current', record: { id: 'p-atlas', title: 'Atlas', body: 'Fictional' } });
  assert.equal((await pending).presentation, 'applied');
  assert.equal(core.snapshot().aside.sessionId, session); assert.equal(core.snapshot().aside.record.title, 'Atlas');
  assert.equal(core.snapshot().main.catalogId, 'tasks');
});
test('closing a moved pending session discards its late result', async () => {
  const { core, shell } = fresh(); const d = deferred(); shell.read = () => d.promise;
  const pending = core.open('preservation', 'p-atlas'); core.move('main', 'right'); await core.close('aside');
  d.resolve({ status: 'unknown', message: 'Late reply' });
  assert.equal((await pending).presentation, 'ignored'); assert.equal(core.snapshot().aside.status, 'empty');
});
test('Home changes main only, and does not replay any provider operation', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); core.move('main', 'right');
  const aside = core.snapshot().aside, calls = { ...shell.calls }; core.home();
  assert.deepEqual(core.snapshot().aside, aside); assert.deepEqual(shell.calls, calls);
});
test('nonblocking failed refresh retains old content and its original observation', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); const before = core.snapshot().main;
  shell.setScenario('failed'); await core.refresh(); const p = core.snapshot().main;
  assert.equal(p.status, 'failed'); assert.equal(p.freshness, 'stale'); assert.equal(p.observedAt, before.observedAt);
  assert.deepEqual(p.rows, before.rows); assert.equal(condition(p).blocking, false);
  assert.match(condition(p).message, /Old Observation/);
});
test('fully unavailable workspace removes retained data and is the blocking condition', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); shell.setScenario('unavailable'); await core.refresh();
  const p = core.snapshot().main; assert.equal(p.rows, undefined); assert.equal(condition(p).blocking, true);
  for (const status of ['failed', 'unknown', 'loading', 'ready']) assert.equal(condition({ status }).blocking, false);
});
test('search defaults to title, supports a selected attribute and clears hidden selection', async () => {
  const { core, shell } = fresh(); await core.browse('preservation'); const calls = { ...shell.calls };
  core.present({ filter: 'Field Notes' }); assert.equal(core.rows().length, 0);
  core.present({ searchField: 'collection' }); assert.equal(core.rows().length, 3);
  core.select('p-atlas'); core.present({ filter: 'Sound' }); assert.equal(core.snapshot().main.selected, null);
  assert.deepEqual(shell.calls, calls);
});
test('column identity, minimums and pane sizing remain bounded without provider calls', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); const calls = { ...shell.calls };
  core.resizeColumn('tasks', 'title', 310); assert.equal(core.columnWidth('preservation', 'title'), 310);
  core.resizeColumn('tasks', 'area', 1); assert.equal(core.columnWidth('tasks', 'area'), MIN_COLUMN);
  core.resizePair('main', 'aside', 5, 900); assert.equal(core.paneWidth('main'), MIN_PANE);
  assert.equal(core.paneWidth('main') + core.paneWidth('aside'), 905);
  assert.throws(() => core.resizePair('missing', 'main', 300, 300));
  assert.throws(() => core.resizeColumn('tasks', 'area', NaN));
  assert.deepEqual(shell.calls, calls);
});
test('shared condition presentation supports records as well as explorers', () => {
  for (const kind of ['record', 'explorer']) {
    assert.equal(condition({ kind, status: 'unavailable', message: 'Unavailable' }).blocking, true);
    const p = condition({ kind, status: 'ready', freshness: 'stale', observedAt: '2026-01-01T00:00:00Z' });
    assert.equal(p.blocking, false); assert.match(p.message, /Old Observation/);
  }
});
test('layout shares one row/title height, reserves status inside body, and has specific alternate transfer input', () => {
  const css = fs.readFileSync(path.join(__dirname, 'style.css'), 'utf8');
  const ui = fs.readFileSync(path.join(__dirname, 'ui.js'), 'utf8');
  assert.match(css, /--title-height:27px;--row-height:30px/);
  assert.match(css, /\.control-row\{height:var\(--row-height\)/);
  assert.match(css, /\.pane-status\{position:absolute;bottom:0/);
  assert.match(css, /\.tab-strip\{[^}]*overflow-x:auto;overflow-y:hidden/);
  assert.match(css, /#tooltip\{[^}]*white-space:pre-line/);
  assert.match(css, /\.pane-rail\{[^}]*overflow-x:hidden/);
  assert.match(ui, /\[1, 2, 3\]\.map/);
  const controls = ui.slice(ui.indexOf('function controls('), ui.indexOf('function tableView('));
  assert.doesNotMatch(controls, /observedAt|\.message|pane-status|condition-overlay/);
  assert.match(ui, /button\.addEventListener\('contextmenu'/);
  assert.match(ui, /TccCore.transferIntent/);
});
