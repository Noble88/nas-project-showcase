'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { WorkspaceCore } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
async function setup() {
  const shell = new FixtureShell(), core = new WorkspaceCore(shell);
  await core.browse('tasks', 'aside');
  await core.browse('preservation'); core.move('main', 'right');
  await core.open('preservation', 'p-atlas'); core.move('main', 'right');
  return { core, shell, ids: core.tabs('aside').map(t => t.id) };
}
test('reordering preserves active context, all tab identities, display state and read/event counts', async () => {
  const { core, shell, ids: [a, b, c] } = await setup();
  const tabs = core.tabs('aside'), state = core.snapshot(), calls = { ...shell.calls };
  const layout = structuredClone(core.layout), history = core.historyState(), events = core.journal.read();
  assert.equal(core.reorderTab('aside', c, a), true);
  assert.deepEqual(core.tabs('aside').map(t => t.id), [c, a, b]);
  for (const t of tabs) assert.deepEqual(core.tabs('aside').find(x => x.id === t.id), t);
  assert.deepEqual(core.snapshot(), state); assert.deepEqual(core.layout, layout);
  assert.deepEqual(core.historyState(), history); assert.deepEqual(core.journal.read(), events); assert.deepEqual(shell.calls, calls);
  assert.equal(core.reorderTab('aside', c), true); assert.deepEqual(core.tabs('aside').map(t => t.id), [a, b, c]);
});
test('reordering active and inactive tabs retains loaded selection/search/scroll and shared columns', async () => {
  const { core, ids: [a, b, c] } = await setup();
  core.activateTab('aside', b); core.select('p-atlas', 'aside'); core.present({ filter: 'Atlas' }, 'aside');
  core.rememberViewport(core.pane('aside').sessionId, { top: 70, left: 30 });
  const current = structuredClone(core.pane('aside')), choices = core.columnChoices('preservation');
  core.reorderTab('aside', b, a); core.reorderTab('aside', c, b);
  assert.deepEqual(core.pane('aside'), current); assert.deepEqual(core.columnChoices('preservation'), choices);
});
test('unknown, stale, collapsed and already-in-position requests are harmless and emit nothing', async () => {
  const { core, ids: [a, b, c] } = await setup(); let updates = 0; core.subscribe(() => updates++);
  const before = core.tabs('aside'); const initial = updates;
  for (const args of [['main', a], ['missing', a], ['toString', a], ['aside', 'missing'], ['aside', a, 'missing'], ['aside', a, a], ['aside', a, b], ['aside', c], ['aside', c, a, { sessionId: 'old' }]]) {
    assert.equal(core.reorderTab(...args), false);
  }
  assert.deepEqual(core.tabs('aside'), before); assert.equal(updates, initial);
  core.collapseWindow('aside'); const collapsedUpdates = updates;
  assert.equal(core.reorderTab('aside', c, a), false); assert.equal(updates, collapsedUpdates);
  core.closeWindow('aside'); assert.equal(core.reorderTab('aside', c, a), false);
});
test('late replies after reorder remain with their identified inactive tab and do not refresh the active tab', async () => {
  const { core, shell, ids: [a, b, c] } = await setup();
  const original = await shell.read({ catalogId: 'preservation', resourceId: 'p-atlas' });
  let finish; shell.read = () => new Promise(resolve => { finish = resolve; });
  const pending = core.refresh('aside'), loading = structuredClone(core.pane('aside'));
  core.activateTab('aside', b); const displayed = core.snapshot().aside;
  core.reorderTab('aside', a); finish(original); await pending;
  assert.equal(core.tabs('aside').at(-1).workspace.sessionId, loading.sessionId);
  assert.equal(core.tabs('aside').at(-1).workspace.requestId, loading.requestId);
  assert.equal(core.tabs('aside').at(-1).workspace.status, 'ready'); assert.deepEqual(core.snapshot().aside, displayed);
  assert.deepEqual(core.tabs('aside').map(t => t.id), [b, c, a]);
});
test('reordered tabs still transfer and close by identity with current ordering used for neighbor activation', async () => {
  const { core, ids: [a, b, c] } = await setup(); core.reorderTab('aside', c, a);
  core.closeTab('aside', a); assert.equal(core.tabs('aside').find(t => t.active).id, b);
  const destination = core.addPane(); const subject = core.transferSubject('aside', c);
  core.transferTo('aside', destination, { tabId: c, sessionId: subject.workspace.sessionId });
  assert.equal(core.tabs(destination)[0].id, c); assert.deepEqual(core.tabs('aside').map(t => t.id), [b]);
});
