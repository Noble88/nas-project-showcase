'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { WorkspaceCore, MAX_ROWS } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
const fresh = () => { const shell = new FixtureShell(); return { shell, core: new WorkspaceCore(shell) }; };
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };
const result = (rows, extra = {}) => ({ status: 'ready', rows, observedAt: '2026-11-29T00:00:00Z', freshness: 'current', complete: true, ...extra });

test('two catalog descriptors share explorer operations, with catalog-specific fields', async () => {
  const { core } = fresh();
  const definitions = core.describe();
  assert.notDeepEqual(definitions[0].columns, definitions[1].columns);
  for (const catalog of definitions) {
    await core.browse(catalog.id);
    assert.ok(core.rows().length);
    const first = core.rows()[0]; core.select(first.id);
    await core.openSelected();
    assert.equal(core.snapshot().main.record.id, first.id);
    assert.equal(core.snapshot().main.kind, 'record');
  }
});
test('selection, sorting and filtering stay local and never imply exhaustive search', async () => {
  const { core, shell } = fresh();
  shell.setScenario('partial'); await core.browse('preservation');
  const before = { ...shell.calls };
  core.select(core.rows()[0].id); core.present({ sort: 'kind', filter: 'atlas' });
  assert.equal(core.rows().length, 1);
  assert.deepEqual(shell.calls, before);
  assert.equal(core.snapshot().main.complete, false);
});
test('additional context survives main navigation and close returns to originating catalog', async () => {
  const { core } = fresh();
  await core.open('preservation', 'p-atlas', 'aside');
  const aside = core.snapshot().aside;
  await core.browse('tasks'); await core.open('tasks', 't-labels'); await core.close();
  assert.equal(core.snapshot().main.catalogId, 'tasks');
  assert.equal(core.snapshot().main.kind, 'explorer');
  assert.deepEqual(core.snapshot().aside, aside);
  await core.close('aside'); assert.equal(core.snapshot().aside.status, 'empty');
});
test('late response is ignored after a newer main navigation without claiming cancellation', async () => {
  const { core, shell } = fresh();
  const delayed = deferred(); const original = shell.list.bind(shell);
  shell.list = request => request.catalogId === 'preservation' ? delayed.promise : original(request);
  const pending = core.browse('preservation');
  await core.browse('tasks');
  delayed.resolve(result([{ id: 'old', title: 'Old Result' }]));
  assert.deepEqual(await pending, { presentation: 'ignored', reason: 'Newer navigation owns this pane' });
  assert.equal(core.snapshot().main.catalogId, 'tasks');
  assert.ok(core.rows().every(x => x.id.startsWith('t-')));
});
test('closing a pending additional context prevents its resurrection', async () => {
  const { core, shell } = fresh(); const d = deferred();
  shell.read = () => d.promise;
  const pending = core.open('preservation', 'p-atlas', 'aside');
  await core.close('aside');
  d.resolve({ status: 'ready', observedAt: '2026-11-29', record: { id: 'p-atlas', title: 'Late', body: 'Late' } });
  assert.equal((await pending).presentation, 'ignored');
  assert.equal(core.snapshot().aside.status, 'empty');
});
test('a pending pane does not block another pane', async () => {
  const { core, shell } = fresh(); const d = deferred(); const original = shell.read.bind(shell);
  shell.read = req => req.resourceId === 'p-atlas' ? d.promise : original(req);
  const pending = core.open('preservation', 'p-atlas');
  await core.open('tasks', 't-reader', 'aside');
  assert.equal(core.snapshot().aside.status, 'ready');
  assert.equal(core.snapshot().main.status, 'loading');
  d.resolve({ status: 'unavailable', message: 'Fictional disconnect' }); await pending;
  assert.equal(core.snapshot().main.status, 'unavailable');
  assert.equal(core.snapshot().aside.status, 'ready');
});
test('failed, unknown and unavailable reads retain their distinct outcomes; refresh is explicit', async () => {
  for (const scenario of ['failed', 'unknown', 'unavailable']) {
    const { core, shell } = fresh(); shell.setScenario(scenario);
    await core.browse('tasks');
    const p = core.snapshot().main;
    assert.equal(p.status, scenario); assert.ok(p.message); assert.equal(p.observedAt, undefined);
    assert.equal(shell.calls.list, 1);
    shell.setScenario('normal'); assert.equal(core.snapshot().main.status, scenario);
    await core.refresh(); assert.equal(core.snapshot().main.status, 'ready');
    assert.equal(shell.calls.list, 2);
  }
});
test('stale observations are retained as stale, not refreshed by local sorting', async () => {
  const { core, shell } = fresh(); shell.setScenario('stale'); await core.browse('tasks');
  core.present({ sort: 'area' });
  assert.equal(core.snapshot().main.freshness, 'stale');
  assert.equal(core.snapshot().main.observedAt, '2026-01-01T00:00:00.000Z');
  assert.equal(shell.calls.list, 1);
});
test('scope, selection and supported presentation are validated', async () => {
  const { core } = fresh();
  assert.throws(() => core.browse('unregistered'), /Unknown catalog/);
  await assert.rejects(core.browse('tasks', 'other'), /Unknown target/);
  await core.browse('tasks');
  assert.throws(() => core.select('p-atlas'), /outside/);
  assert.throws(() => core.present({ sort: 'path' }), /Unsupported/);
  await core.open('tasks', 'p-atlas');
  assert.equal(core.snapshot().main.status, 'unavailable');
});
test('oversized and duplicate list results fail without rendering misleading records', async () => {
  for (const invalid of [Array.from({ length: MAX_ROWS + 1 }, (_, i) => ({ id: String(i), title: 'Item' })), [{ id: 'x', title: 'One' }, { id: 'x', title: 'Two' }]]) {
    const { core, shell } = fresh(); shell.list = async () => result(invalid);
    await core.browse('tasks'); assert.equal(core.snapshot().main.status, 'failed'); assert.deepEqual(core.rows(), []);
  }
});
test('provider payload cannot change target identity or presentation state', async () => {
  const { core, shell } = fresh();
  shell.list = async () => result([{ id: 'x', title: 'Item' }], { catalogId: 'wrong', kind: 'record', selected: 'wrong', sort: 'path' });
  await core.browse('tasks'); const p = core.snapshot().main;
  assert.equal(p.catalogId, 'tasks'); assert.equal(p.kind, 'explorer'); assert.equal(p.selected, null); assert.equal(p.sort, 'title');
  const snapshot = core.snapshot(); snapshot.main.rows[0].title = 'Changed'; assert.equal(core.rows()[0].title, 'Item');
});
test('mismatched detail identity and malformed replies are not success', async () => {
  const { core, shell } = fresh();
  shell.read = async () => ({ status: 'ready', observedAt: '2026-11-29', record: { id: 'other', title: 'Wrong', body: 'Wrong' } });
  await core.open('tasks', 't-reader'); assert.equal(core.snapshot().main.status, 'failed');
  shell.list = async () => ({ status: 'magic' });
  await core.browse('tasks'); assert.equal(core.snapshot().main.status, 'failed');
});
test('missing observation/completeness cannot silently become a fresh complete catalog', async () => {
  for (const extra of [{ freshness: undefined }, { observedAt: 'invalid' }, { complete: undefined }]) {
    const { core, shell } = fresh(); shell.list = async () => result([{ id: 'x', title: 'Item' }], extra);
    await core.browse('tasks'); assert.equal(core.snapshot().main.status, 'failed');
  }
});
