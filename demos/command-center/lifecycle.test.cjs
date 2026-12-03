'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { WorkspaceCore, HISTORY_LIMIT, transferIntent, fitPaneWidths, MIN_PANE } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
const { condition } = require('./presentation.js');
const fresh = () => { const shell = new FixtureShell(); return { shell, core: new WorkspaceCore(shell) }; };
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };

test('incoming tabs are leftmost/active and preserve existing workspaces and tab identity', async () => {
  const { core, shell } = fresh(); await core.browse('tasks', 'aside');
  const old = core.tabs('aside')[0]; await core.open('preservation', 'p-atlas');
  const session = core.snapshot().main.sessionId, calls = { ...shell.calls };
  core.move('main', 'right'); const tabs = core.tabs('aside');
  assert.equal(tabs.length, 2); assert.equal(tabs[0].workspace.sessionId, session); assert.equal(tabs[0].active, true);
  assert.equal(tabs[1].id, old.id); assert.deepEqual(tabs[1].workspace, old.workspace);
  core.activateTab('aside', old.id); assert.deepEqual(core.snapshot().aside, old.workspace);
  assert.deepEqual(shell.calls, calls);
});

test('farthest destination is consistent across Main and Work Windows, without automatic second-window special case', async () => {
  const { core } = fresh(); await core.browse('tasks');
  assert.equal(core.move('main', 'right', 'farthest').to, 'aside'); assert.equal(core.paneIds().length, 2);
  await core.browse('preservation'); const far = core.move('main', 'right', 'new').to;
  await core.open('tasks', 't-reader'); assert.equal(core.move('main', 'right', 'farthest').to, far);
  assert.equal(core.move('aside', 'right', 'farthest').to, far); assert.equal(core.paneIds().length, 3);
  assert.equal(core.move(far, 'left', 'farthest').to, 'main');
  assert.equal(core.snapshot().main.catalogId, 'tasks');
});

test('moving a tab between side windows preserves its identity and activates the next source tab', async () => {
  const { core } = fresh(); await core.browse('tasks', 'aside');
  const remaining = core.tabs('aside')[0]; await core.open('preservation', 'p-atlas'); core.move('main', 'right');
  const moved = core.tabs('aside')[0], far = core.move('aside', 'right').to;
  assert.deepEqual(core.tabs(far)[0], moved); assert.equal(core.tabs('aside')[0].id, remaining.id);
  assert.equal(core.tabs('aside')[0].active, true); assert.equal(core.snapshot().aside.catalogId, 'tasks');
});

test('late read resolves its inactive tab, never the active neighbor', async () => {
  const { core, shell } = fresh(), d = deferred(); const original = shell.read.bind(shell);
  shell.read = q => q.resourceId === 'p-atlas' ? d.promise : original(q);
  const pending = core.open('preservation', 'p-atlas'); core.move('main', 'right'); const waiting = core.tabs('aside')[0].id;
  await core.browse('tasks'); core.move('main', 'right'); const active = core.snapshot().aside;
  d.resolve({ status: 'unknown', message: 'Simulated uncertain read' }); assert.equal((await pending).presentation, 'applied');
  assert.deepEqual(core.snapshot().aside, active);
  core.activateTab('aside', waiting); assert.equal(core.snapshot().aside.status, 'unknown');
});

test('closing an inactive pending tab discards its late result without changing active state', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  const pending = core.open('preservation', 'p-atlas'); core.move('main', 'right'); const old = core.tabs('aside')[0].id;
  await core.browse('tasks'); core.move('main', 'right'); const active = core.snapshot().aside;
  core.closeTab('aside', old); d.resolve({ status: 'failed', message: 'Late' });
  assert.equal((await pending).presentation, 'ignored'); assert.deepEqual(core.snapshot().aside, active);
});

test('whole-window close removes only that window; late responses cannot recreate it', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  const pending = core.open('tasks', 't-reader', 'aside'); await core.browse('tasks');
  const far = core.move('main', 'right', 'new').to, retained = core.snapshot()[far];
  core.closeWindow('aside'); assert.deepEqual(core.paneIds(), ['main', far]);
  d.resolve({ status: 'failed', message: 'Late' }); assert.equal((await pending).presentation, 'ignored');
  assert.deepEqual(core.snapshot()[far], retained); assert.throws(() => core.closeWindow('main'), /cannot close/);
  core.resizePair('main', far, 400, 400); assert.equal(core.paneWidth(far), 400);
});

test('last-tab close leaves an empty removable window; next tab selection stays deterministic', async () => {
  const { core } = fresh();
  for (const source of ['tasks', 'preservation', 'tasks']) { await core.browse(source); core.move('main', 'right'); }
  let tabs = core.tabs('aside'); core.activateTab('aside', tabs[1].id); core.closeTab('aside', tabs[1].id);
  assert.equal(core.tabs('aside').find(t => t.active).id, tabs[2].id);
  core.close('aside'); assert.equal(core.tabs('aside').find(t => t.active).id, tabs[0].id);
  core.close('aside'); assert.equal(core.snapshot().aside.status, 'empty'); assert.ok(core.paneIds().includes('aside'));
});

test('Main history restores prior search/selection/viewport as old observations without provider calls', async () => {
  const { core, shell } = fresh(); await core.browse('preservation');
  core.present({ filter: 'atlas', descending: true }); core.select('p-atlas');
  core.rememberViewport(core.snapshot().main.sessionId, { top: 90, left: 30 }); const previous = core.snapshot().main;
  await core.openSelected(); const calls = { ...shell.calls };
  assert.equal(core.navigateHistory('back'), true); const restored = core.snapshot().main;
  assert.equal(restored.filter, 'atlas'); assert.equal(restored.selected, 'p-atlas'); assert.equal(restored.descending, true);
  assert.deepEqual(restored.viewport, { top: 90, left: 30 }); assert.equal(restored.observedAt, previous.observedAt);
  assert.equal(restored.freshness, 'stale'); assert.equal(restored.historical, true); assert.notEqual(restored.sessionId, previous.sessionId);
  assert.match(condition(restored).message, /History View/);
  core.navigateHistory('forward'); assert.equal(core.snapshot().main.record.id, 'p-atlas'); assert.deepEqual(shell.calls, calls);
});

test('incoming Main replacement captures the displaced view; moving Main out does not clone it into history', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); const tasks = core.snapshot().main;
  await core.open('preservation', 'p-atlas', 'aside'); const moved = core.snapshot().aside;
  core.move('aside', 'left'); assert.equal(core.snapshot().main.sessionId, moved.sessionId);
  core.navigateHistory('back'); assert.equal(core.snapshot().main.catalogId, tasks.catalogId);
  const count = core.historyState().back; const calls = { ...shell.calls }; const current = core.snapshot().main.sessionId;
  core.move('main', 'right'); assert.equal(core.historyState().back, count); assert.equal(core.historyState().forward, 0);
  assert.equal(core.snapshot().aside.sessionId, current); assert.equal(core.snapshot().main.kind, 'home'); assert.deepEqual(shell.calls, calls);
});

test('Main history is bounded and a new branch discards forward states', async () => {
  const { core } = fresh();
  for (let i = 0; i < HISTORY_LIMIT + 8; i++) await core.browse(i % 2 ? 'tasks' : 'preservation');
  assert.equal(core.historyState().back, HISTORY_LIMIT);
  core.navigateHistory('back'); core.navigateHistory('back'); assert.equal(core.historyState().forward, 2);
  await core.open('tasks', 't-reader'); assert.equal(core.historyState().forward, 0);
  assert.equal(core.navigateHistory('forward'), false);
});

test('restoring a pending Main view never revives or replays its abandoned request', async () => {
  const { core, shell } = fresh(), d = deferred(); const original = shell.list.bind(shell);
  shell.list = q => q.catalogId === 'preservation' ? d.promise : original(q);
  const pending = core.browse('preservation'); await core.browse('tasks'); const calls = { ...shell.calls };
  core.navigateHistory('back'); const restored = core.snapshot().main;
  assert.equal(restored.status, 'unknown'); assert.match(restored.message, /Refresh explicitly/);
  d.resolve({ status: 'unavailable', message: 'Late reply' }); assert.equal((await pending).presentation, 'ignored');
  assert.deepEqual(core.snapshot().main, restored); assert.deepEqual(shell.calls, calls);
});

test('refresh of a history view is explicit and does not create a history entry', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); await core.browse('preservation'); core.navigateHistory('back');
  const counts = core.historyState(), calls = shell.calls.list; await core.refresh();
  assert.equal(shell.calls.list, calls + 1); assert.deepEqual(core.historyState(), counts);
  assert.equal(core.snapshot().main.freshness, 'current'); assert.notEqual(core.snapshot().main.historical, true);
});

test('supported mouse/keyboard transfer intents agree and unsupported gestures do nothing', () => {
  for (const direction of ['left', 'right']) {
    assert.equal(transferIntent({ button: 0 }, direction), 'adjacent');
    assert.equal(transferIntent({ key: 'Enter' }, direction), 'adjacent');
    assert.equal(transferIntent({ key: ' ' }, direction), 'adjacent');
    assert.equal(transferIntent({ button: 2 }, direction), 'farthest');
    assert.equal(transferIntent({ key: 'Enter', altKey: true }, direction), 'farthest');
    assert.equal(transferIntent({ button: 0, ctrlKey: true }, direction), 'adjacent');
    assert.equal(transferIntent({ key: 'Enter', ctrlKey: true }, direction), 'adjacent');
    for (const input of [{ button: 1 }, { button: 2, metaKey: true }, { button: 0, altKey: true }, { key: 'Escape' }]) assert.equal(transferIntent(input, direction), null);
  }
  assert.equal(transferIntent({ button: 0, shiftKey: true }, 'right'), 'new');
  assert.equal(transferIntent({ button: 2, shiftKey: true }, 'right'), 'new');
  assert.equal(transferIntent({ key: 'Enter', shiftKey: true }, 'right'), 'new');
  assert.equal(transferIntent({ button: 0, shiftKey: true }, 'left'), null);
});

test('invalid targets/modes leave window order and all state untouched', async () => {
  const { core } = fresh(); await core.browse('tasks'); const before = core.snapshot(), order = core.paneIds();
  assert.throws(() => core.move('main', 'left', 'new'));
  assert.throws(() => core.move('main', 'right', 'clone'));
  assert.throws(() => core.activateTab('aside', 'missing'));
  assert.throws(() => core.closeTab('main', 'missing'));
  assert.deepEqual(core.snapshot(), before); assert.deepEqual(core.paneIds(), order);
});

test('pane fitting consumes exactly the available width, stays nonnegative and respects feasible minimums', () => {
  for (const count of [1, 2, 3, 8, 20]) {
    for (const available of [0, 1, 119, 279, 600, 801, 1400, 10000]) {
      const widths = Array.from({ length: count }, (_, i) => i % 3 === 0 ? 0 : 130 + i * 17);
      const fitted = fitPaneWidths(widths, available);
      assert.equal(fitted.reduce((a, b) => a + b, 0), available);
      assert.ok(fitted.every(w => Number.isInteger(w) && w >= 0));
      if (available >= count * MIN_PANE) assert.ok(fitted.every(w => w >= MIN_PANE));
      assert.deepEqual(fitPaneWidths(fitted, available), fitted);
    }
  }
  assert.throws(() => fitPaneWidths([100], NaN)); assert.throws(() => fitPaneWidths([-1], 300));
  assert.throws(() => fitPaneWidths([], 300));
});

test('condensing retains tabs and state, restores width, and narrow reopening preserves full-width memory', async () => {
  const { core, shell } = fresh(); await core.browse('tasks', 'aside'); await core.browse('preservation'); core.move('main', 'right');
  core.fitPanes(1200); core.resizePair('main', 'aside', 700, 500);
  const tabs = core.tabs('aside'), state = core.snapshot(), calls = { ...shell.calls };
  core.collapseWindow('aside'); assert.equal(core.paneWidth('aside'), 36); assert.equal(core.paneWidth('main'), 1164);
  assert.deepEqual(core.tabs('aside'), tabs); assert.deepEqual(core.snapshot(), state);
  core.reopenWindow('aside', 'narrow'); assert.equal(core.paneWidth('aside'), 280);
  core.collapseWindow('aside'); core.reopenWindow('aside'); assert.equal(core.paneWidth('aside'), 500);
  core.resizePair('main', 'aside', 750, 450); core.collapseWindow('aside'); core.reopenWindow('aside'); assert.equal(core.paneWidth('aside'), 450);
  assert.deepEqual(shell.calls, calls); assert.deepEqual(core.snapshot(), state);
});

test('condensed windows remain fitted on tiny/large hosts and restore constrained widths without losing the remembered target', () => {
  const { core } = fresh(); const other = core.addPane();
  core.fitPanes(1500); core.resizePair('main', 'aside', 500, 500); core.collapseWindow('aside'); core.collapseWindow(other);
  for (const width of [0, 1, 40, 100, 280, 600, 1500]) {
    core.fitPanes(width); const before = core.paneIds().map(id => core.paneWidth(id));
    assert.equal(before.reduce((n, v) => n + v, 0), width); assert.ok(before.every(v => Number.isFinite(v) && v >= 0));
    core.fitPanes(width); assert.deepEqual(core.paneIds().map(id => core.paneWidth(id)), before);
  }
  core.fitPanes(180); core.reopenWindow('aside'); assert.ok(core.paneWidth('aside') < 500);
  core.collapseWindow('aside'); core.fitPanes(1500); core.reopenWindow('aside'); assert.equal(core.paneWidth('aside'), 500);
  core.reopenWindow(other, 'narrow'); assert.equal(core.paneWidth(other), 280);
  assert.equal(core.paneIds().reduce((n, id) => n + core.paneWidth(id), 0), 1500);
});

test('collapse does not cancel a pending read or disturb another workspace', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  await core.browse('tasks'); const main = core.snapshot().main;
  const pending = core.open('preservation', 'p-atlas', 'aside'), tab = core.tabs('aside')[0].id;
  core.collapseWindow('aside'); d.resolve({ status: 'unknown', message: 'Unconfirmed fictional reply' });
  assert.equal((await pending).presentation, 'applied'); assert.equal(core.isCollapsed('aside'), true);
  assert.equal(core.tabs('aside')[0].id, tab); assert.equal(core.snapshot().aside.status, 'unknown'); assert.deepEqual(core.snapshot().main, main);
  core.reopenWindow('aside'); assert.equal(core.snapshot().aside.message, 'Unconfirmed fictional reply');
});

test('rightward moves skip a condensed destination, creating a new window when none is expanded', async () => {
  const { core, shell } = fresh(); await core.browse('tasks', 'aside'); const tabs = core.tabs('aside');
  core.fitPanes(1200); core.collapseWindow('aside'); await core.open('preservation', 'p-atlas'); const calls = { ...shell.calls };
  const memory = structuredClone(core.layout.folds.aside), session = core.snapshot().main.sessionId;
  const result = core.move('main', 'right'); assert.notEqual(result.to, 'aside');
  assert.equal(core.isCollapsed('aside'), true); assert.deepEqual(core.tabs('aside'), tabs);
  assert.deepEqual(core.layout.folds.aside, memory); assert.equal(core.tabs(result.to)[0].workspace.sessionId, session);
  assert.deepEqual(shell.calls, calls);
});

test('condensed boundaries reject resize, Main stays permanent and closing a side removes its layout memory', () => {
  const { core } = fresh(); core.collapseWindow('main'); assert.equal(core.isCollapsed('main'), true);
  assert.throws(() => core.closeWindow('main'), /cannot close/); core.reopenWindow('main');
  core.fitPanes(1200); core.collapseWindow('aside'); const before = structuredClone(core.layout);
  assert.throws(() => core.resizePair('main', 'aside', 800, 400), /Expand adjacent/); assert.deepEqual(core.layout, before);
  assert.throws(() => core.reopenWindow('aside', 'invalid'), /Invalid/); assert.deepEqual(core.layout, before);
  core.closeWindow('aside'); assert.equal(core.layout.folds.aside, undefined); core.fitPanes(1200);
  assert.ok(core.paneWidth('main') <= 1200); assert.equal(core.isCollapsed('main'), false);
});

test('Main condenses without losing display/history; all windows can remain condensed', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); await core.open('preservation', 'p-atlas');
  const main = core.snapshot().main, history = core.historyState(), calls = { ...shell.calls };
  core.fitPanes(1200); core.collapseWindow('main'); core.collapseWindow('aside');
  assert.deepEqual(core.snapshot().main, main); assert.deepEqual(core.historyState(), history);
  for (const width of [0, 1, 40, 100, 1200]) {
    core.fitPanes(width); const sizes = core.paneIds().map(id => core.paneWidth(id));
    assert.ok(sizes.every(v => Number.isFinite(v) && v >= 0)); assert.ok(sizes.reduce((a, b) => a + b, 0) <= width);
    core.fitPanes(width); assert.deepEqual(core.paneIds().map(id => core.paneWidth(id)), sizes);
  }
  core.reopenWindow('main', 'narrow'); assert.equal(core.paneWidth('main'), 280);
  core.fitPanes(1200); assert.equal(core.paneWidth('main'), 280); assert.equal(core.isCollapsed('aside'), true);
  assert.deepEqual(shell.calls, calls); assert.deepEqual(core.snapshot().main, main);
});

test('adjacent/farthest routing chooses expanded destinations directly and never mutates skipped tabs', async () => {
  const { core } = fresh(); const middle = core.addPane(), far = core.addPane();
  for (const id of core.paneIds()) await core.browse(id === middle ? 'preservation' : 'tasks', id);
  core.collapseWindow('aside'); core.collapseWindow(far);
  const skipped = { aside: core.tabs('aside'), far: core.tabs(far) };
  assert.equal(core.moveDestination('main', 'right'), middle); assert.equal(core.moveDestination('main', 'right', 'farthest'), middle);
  assert.equal(core.move('main', 'right', 'farthest').to, middle);
  assert.deepEqual(core.tabs('aside'), skipped.aside); assert.deepEqual(core.tabs(far), skipped.far);
  core.collapseWindow('main'); const before = core.snapshot(), order = core.paneIds();
  assert.equal(core.move(middle, 'left').moved, false); assert.deepEqual(core.snapshot(), before); assert.deepEqual(core.paneIds(), order);
  core.reopenWindow('aside'); assert.equal(core.move(middle, 'left', 'farthest').to, 'aside');
  assert.equal(core.isCollapsed('main'), true);
});

test('right-click width restoration survives automatic fitting but manual resizing clears it', async () => {
  const { core } = fresh(); await core.browse('tasks');
  core.fitPanes(1200); core.resizePair('main', 'aside', 650, 550); core.collapseWindow('main');
  core.reopenWindow('main', 'narrow'); assert.equal(core.paneWidth('main'), 280); assert.equal(core.canRestoreWidth('main'), true);
  core.fitPanes(400); assert.equal(core.layout.folds.main.rememberedWidth, 650);
  core.fitPanes(1200); core.restoreWindowWidth('main'); assert.equal(core.paneWidth('main'), 650); assert.equal(core.canRestoreWidth('main'), false);
  core.collapseWindow('main'); core.reopenWindow('main', 'narrow');
  core.resizePair('main', 'aside', 430, 770); assert.equal(core.canRestoreWidth('main'), false);
  assert.equal(core.restoreWindowWidth('main'), false); assert.equal(core.paneWidth('main'), 430);
  assert.equal(core.layout.folds.main.rememberedWidth, undefined); assert.equal(core.layout.folds.aside.rememberedWidth, undefined);
  core.collapseWindow('main'); core.reopenWindow('main'); assert.equal(core.paneWidth('main'), 430);
});

test('narrow windows and remembered restoration do not expand to fill unused space', () => {
  const { core } = fresh(); core.fitPanes(1200); core.resizePair('main', 'aside', 700, 500);
  core.collapseWindow('main'); core.collapseWindow('aside');
  core.reopenWindow('main', 'narrow'); core.reopenWindow('aside', 'narrow'); core.fitPanes(1200);
  assert.deepEqual(core.paneIds().map(id => core.paneWidth(id)), [280, 280]);
  core.restoreWindowWidth('aside'); core.fitPanes(1200); assert.deepEqual(core.paneIds().map(id => core.paneWidth(id)), [280, 500]);
  core.restoreWindowWidth('main'); core.fitPanes(1200); assert.deepEqual(core.paneIds().map(id => core.paneWidth(id)), [700, 500]);
});

test('pending Main result completes while collapsed without revealing it or routing away', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  const pending = core.open('preservation', 'p-atlas'), session = core.snapshot().main.sessionId;
  core.collapseWindow('main'); d.resolve({ status: 'failed', message: 'Simulated read failure' });
  assert.equal((await pending).presentation, 'applied'); assert.equal(core.isCollapsed('main'), true);
  assert.equal(core.snapshot().main.sessionId, session); assert.equal(core.snapshot().main.status, 'failed');
  assert.equal(core.move('main', 'right').moved, false);
});
