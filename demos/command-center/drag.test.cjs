'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { WorkspaceCore, NARROW_PANE } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
const fresh = () => {
  const shell = new FixtureShell(), result = shell.result.bind(shell);
  shell.result = async () => { const r = await result(); if (r.status === 'ready') r.observedAt = '2026-11-29T12:00:00Z'; return r; };
  return { shell, core: new WorkspaceCore(shell, () => '2026-11-29T12:00:00Z') };
};
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };

test('arrow and direct receiving operations agree for movement and copies without extra reads', async () => {
  for (const clone of [false, true]) {
    const a = fresh(), b = fresh();
    for (const { core } of [a, b]) { await core.browse('tasks', 'aside'); await core.open('preservation', 'p-atlas'); }
    const calls = { ...a.shell.calls };
    a.core[clone ? 'clone' : 'move']('main', 'right');
    b.core.transferTo('main', 'aside', { clone, sessionId: b.core.snapshot().main.sessionId });
    assert.deepEqual(b.core.snapshot(), a.core.snapshot()); assert.deepEqual(b.core.tabs('aside'), a.core.tabs('aside'));
    assert.deepEqual(b.core.historyState(), a.core.historyState()); assert.deepEqual(a.shell.calls, calls); assert.deepEqual(b.shell.calls, calls);
  }
});

test('direct movement of an inactive tab retains the source active tab and the moved tab identity', async () => {
  const { core, shell } = fresh(); await core.browse('tasks', 'aside'); const inactive = core.tabs('aside')[0];
  await core.open('preservation', 'p-atlas'); core.move('main', 'right'); const active = core.snapshot().aside;
  const destination = core.addPane(), calls = { ...shell.calls };
  const result = core.transferTo('aside', destination, { tabId: inactive.id, sessionId: inactive.workspace.sessionId });
  assert.equal(result.moved, true); assert.deepEqual(core.snapshot().aside, active);
  assert.equal(core.tabs(destination)[0].id, inactive.id); assert.equal(core.tabs(destination)[0].active, true);
  assert.equal(core.snapshot()[destination].sessionId, inactive.workspace.sessionId); assert.deepEqual(shell.calls, calls);
});

test('a direct drop alone can reveal a collapsed target narrowly while preserving its restore width', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); core.fitPanes(1500);
  const width = core.paneWidth('aside'), calls = { ...shell.calls }; core.collapseWindow('aside');
  const before = core.snapshot(), layout = structuredClone(core.layout);
  assert.equal(core.canTransferTo('main', 'aside'), false); assert.equal(core.transferTo('main', 'aside').moved, false);
  assert.deepEqual(core.snapshot(), before); assert.deepEqual(core.layout, layout);
  assert.equal(core.canTransferTo('main', 'aside', { reveal: true }), true); assert.deepEqual(core.layout, layout);
  assert.equal(core.transferTo('main', 'aside', { reveal: true }).moved, true);
  assert.equal(core.isCollapsed('aside'), false); assert.equal(core.paneWidth('aside'), NARROW_PANE);
  assert.equal(core.layout.folds.aside.rememberedWidth, width); assert.equal(core.canRestoreWidth('aside'), true);
  core.restoreWindowWidth('aside'); assert.equal(core.paneWidth('aside'), width); assert.deepEqual(shell.calls, calls);
});

test('deliberate drop into condensed Main preserves displaced display and incoming pending ownership', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); const prior = core.snapshot().main;
  const d = deferred(); shell.read = () => d.promise; const pending = core.open('preservation', 'p-atlas', 'aside');
  const source = core.snapshot().aside; core.collapseWindow('main');
  core.transferTo('aside', 'main', { reveal: true, sessionId: source.sessionId });
  assert.equal(core.isCollapsed('main'), false); assert.equal(core.snapshot().main.sessionId, source.sessionId);
  d.resolve({ status: 'unknown', message: 'Reply follows its moved workspace' }); assert.equal((await pending).presentation, 'applied');
  assert.equal(core.snapshot().main.message, 'Reply follows its moved workspace');
  const calls = { ...shell.calls }; core.navigateHistory('back'); assert.equal(core.snapshot().main.catalogId, prior.catalogId); assert.deepEqual(shell.calls, calls);
});

test('closed, replaced, same-window and invalid direct targets cannot mutate or reveal anything', async () => {
  const { core } = fresh(); await core.browse('tasks', 'aside'); const old = core.tabs('aside')[0];
  await core.open('tasks', 't-reader', 'aside'); core.collapseWindow('main');
  const before = core.snapshot(), layout = structuredClone(core.layout), tabs = core.tabs('aside');
  for (const [source, destination, options] of [
    ['aside', 'main', { tabId: old.id, sessionId: old.workspace.sessionId, reveal: true }],
    ['aside', 'main', { tabId: 'closed-tab', reveal: true }],
    ['missing', 'main', { reveal: true }], ['aside', 'missing', { reveal: true }], ['aside', 'aside', { reveal: true }]
  ]) assert.equal(core.transferTo(source, destination, options).moved, false);
  assert.throws(() => core.transferTo('aside', 'main', { reveal: 'yes' }));
  assert.deepEqual(core.snapshot(), before); assert.deepEqual(core.layout, layout); assert.deepEqual(core.tabs('aside'), tabs);
});

test('direct transfer uses the identified workspace current display when a read finishes before drop', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  const pending = core.open('tasks', 't-reader'), sessionId = core.snapshot().main.sessionId;
  d.resolve({ status: 'unknown', message: 'Current completed result' }); await pending;
  core.transferTo('main', 'aside', { sessionId }); assert.equal(core.snapshot().aside.message, 'Current completed result');
  assert.equal(core.snapshot().aside.sessionId, sessionId);
});

test('Ctrl-equivalent direct copy reveals target, retains original, and does not inherit its pending result', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  const pending = core.open('tasks', 't-reader'); const original = core.snapshot().main; core.collapseWindow('aside');
  core.transferTo('main', 'aside', { sessionId: original.sessionId, clone: true, reveal: true });
  const copied = core.snapshot().aside;
  assert.deepEqual(core.snapshot().main, original); assert.equal(copied.status, 'unknown'); assert.equal(core.isCollapsed('aside'), false);
  assert.notEqual(copied.sessionId, original.sessionId); assert.notEqual(copied.logScopeId, original.logScopeId);
  d.resolve({ status: 'failed', message: 'Only original' }); await pending; assert.deepEqual(core.snapshot().aside, copied);
});

test('source close after drag identity capture leaves no transfer and never recreates the window', async () => {
  const { core } = fresh(); await core.browse('tasks', 'aside'); const tab = core.tabs('aside')[0]; core.closeWindow('aside');
  const state = core.snapshot(), order = core.paneIds();
  assert.equal(core.transferTo('aside', 'main', { tabId: tab.id, sessionId: tab.workspace.sessionId, reveal: true }).moved, false);
  assert.deepEqual(core.snapshot(), state); assert.deepEqual(core.paneIds(), order);
});
