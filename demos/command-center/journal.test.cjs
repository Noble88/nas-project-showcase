'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { EventJournal, EVENT_LIMIT, WorkspaceCore } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
const fresh = () => { const shell = new FixtureShell(); return { shell, core: new WorkspaceCore(shell) }; };
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };

test('central journal orders by sequence, bounds retention and returns isolated consumer snapshots', () => {
  const journal = new EventJournal(() => '2026-11-29T00:00:00Z', 3); let changes = 0;
  const unsubscribe = journal.subscribe(() => changes++);
  for (let i = 0; i < 5; i++) journal.append({ scopeId: i % 2 ? 'a' : 'b', type: 'read-result', status: 'ready', body: 'Must not retain content' });
  assert.deepEqual(journal.info(), { retained: 3, dropped: 2, limit: 3, revision: 5 });
  assert.deepEqual(journal.read().map(e => e.sequence), [3, 4, 5]); assert.equal(changes, 5);
  assert.deepEqual(journal.read('a').map(e => e.sequence), [4]);
  const copy = journal.read(); copy[0].status = 'changed'; copy.push({ sequence: 99 });
  assert.equal(journal.read()[0].status, 'ready'); assert.equal(journal.read().length, 3);
  assert.ok(journal.read().every(e => !Object.hasOwn(e, 'body')));
  unsubscribe(); journal.append({ scopeId: 'a', type: 'read-started' }); assert.equal(changes, 5);
});

test('sequence order does not depend on clock order; malformed inputs fail before appending', () => {
  let t = 10; const journal = new EventJournal(() => '2026-11-29T00:00:0' + (--t) + 'Z');
  journal.append({ scopeId: 'a', type: 'read-started' }); journal.append({ scopeId: 'a', type: 'read-result' });
  assert.ok(journal.read()[0].receivedAt > journal.read()[1].receivedAt); assert.deepEqual(journal.read().map(e => e.sequence), [1, 2]);
  assert.throws(() => journal.append({ type: 'missing scope' })); assert.equal(journal.info().revision, 2);
  assert.throws(() => new EventJournal(undefined, 0));
});

test('all workspace reads feed one shared logger and preserve scope through movement and refresh', async () => {
  const { core } = fresh(); await core.browse('tasks'); const scope = core.snapshot().main.logScopeId, journal = core.journal;
  assert.deepEqual(journal.read(scope).map(e => e.type), ['read-started', 'read-result']);
  core.move('main', 'right'); await core.refresh('aside'); await core.browse('preservation');
  assert.equal(core.journal, journal); assert.equal(core.snapshot().aside.logScopeId, scope);
  assert.equal(journal.read(scope).length, 4); assert.equal(journal.read().length, 6);
  assert.equal(journal.read(core.snapshot().main.logScopeId).length, 2);
});

test('display history retains earlier event scope without replay or duplicate log entries', async () => {
  const { core, shell } = fresh(); await core.browse('tasks'); const scope = core.snapshot().main.logScopeId;
  await core.open('preservation', 'p-atlas'); const calls = { ...shell.calls }, size = core.journal.info().revision;
  core.navigateHistory('back'); assert.equal(core.snapshot().main.logScopeId, scope);
  assert.notEqual(core.snapshot().main.sessionId, scope); assert.equal(core.journal.info().revision, size); assert.deepEqual(shell.calls, calls);
  await core.refresh(); assert.equal(core.snapshot().main.logScopeId, scope); assert.equal(core.journal.read(scope).length, 4);
});

test('sorting, selection, layout, Home and render subscriptions create no synthetic events', async () => {
  const { core, shell } = fresh(); await core.browse('preservation');
  const size = core.journal.info().revision, calls = { ...shell.calls };
  const stop = core.subscribe(() => { core.journal.read(); core.journal.info(); });
  core.select('p-atlas'); core.present({ filter: 'atlas' }); core.fitPanes(1200); core.collapseWindow('aside'); core.reopenWindow('aside');
  core.home(); core.navigateHistory('back'); core.emit(); stop();
  assert.equal(core.journal.info().revision, size); assert.deepEqual(shell.calls, calls);
});

test('closed-view late replies stay in the central log as discarded display results, never cancellation', async () => {
  const { core, shell } = fresh(), d = deferred(); shell.read = () => d.promise;
  const pending = core.open('tasks', 't-reader', 'aside'), scope = core.snapshot().aside.logScopeId;
  core.closeWindow('aside'); d.resolve({ status: 'unknown', message: 'Unconfirmed' }); await pending;
  const event = core.journal.read(scope).at(-1);
  assert.equal(event.type, 'read-discarded'); assert.equal(event.status, 'ignored');
  assert.match(event.message, /does not confirm cancellation/); assert.deepEqual(core.paneIds(), ['main']);
});

test('failure events keep original observation separate from receipt time without recording document bodies', async () => {
  const { core, shell } = fresh(); await core.open('preservation', 'p-atlas'); const observed = core.snapshot().main.observedAt;
  shell.setScenario('failed'); await core.refresh();
  const event = core.journal.read().at(-1);
  assert.equal(event.status, 'failed'); assert.equal(event.observedAt, observed); assert.equal(event.freshness, 'stale'); assert.ok(event.receivedAt);
  assert.equal(Object.hasOwn(event, 'record'), false); assert.equal(Object.hasOwn(event, 'body'), false);
});

test('burst retention remains globally bounded and reports the number of discarded oldest entries', async () => {
  const { core } = fresh(); for (let i = 0; i < 110; i++) await core.browse(i % 2 ? 'tasks' : 'preservation');
  assert.equal(core.journal.read().length, EVENT_LIMIT); assert.equal(core.journal.info().dropped, 20);
  assert.equal(core.journal.read()[0].sequence, 21);
});
