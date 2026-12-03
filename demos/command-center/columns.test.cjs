'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { WorkspaceCore } = require('./core.js');
const { FixtureShell } = require('./fixture-shell.js');
const fresh = () => { const shell = new FixtureShell(); return { shell, core: new WorkspaceCore(shell) }; };
const keys = (core, catalog = 'preservation') => core.visibleColumns(catalog).map(c => c.key);

test('column choices are shared per catalog and never change content, selection, reads or events', async () => {
  const { core, shell } = fresh(); await core.browse('preservation'); core.select('p-atlas'); await core.browse('preservation', 'aside');
  const state = core.snapshot(), calls = { ...shell.calls }, events = core.journal.read(), rows = core.rows();
  assert.equal(core.setColumnVisible('preservation', 'kind', false), true);
  assert.deepEqual(keys(core), ['title', 'collection', 'state']); assert.equal(keys(core, 'tasks').length, 4);
  assert.deepEqual(core.snapshot(), state); assert.deepEqual(core.rows(), rows); assert.deepEqual(shell.calls, calls); assert.deepEqual(core.journal.read(), events);
  const choices = core.columnChoices('preservation'); choices[0].label = 'Changed caller copy'; choices[1].visible = true;
  assert.equal(core.columnChoices('preservation')[0].label, 'Title'); assert.equal(core.columnChoices('preservation')[1].visible, false);
});

test('new, moved, copied and inactive contexts use current shared choices instead of forking preferences', async () => {
  const { core } = fresh(); await core.browse('preservation'); core.clone('main', 'right'); const originalTab = core.tabs('aside')[0].id;
  await core.browse('tasks'); core.move('main', 'right'); core.setColumnVisible('preservation', 'collection', false);
  core.activateTab('aside', originalTab); assert.equal(keys(core, core.snapshot().aside.catalogId).includes('collection'), false);
  core.move('aside', 'left'); assert.equal(keys(core, core.snapshot().main.catalogId).includes('collection'), false);
  const far = core.clone('main', 'right', 'new').to; core.setColumnVisible('preservation', 'kind', false);
  assert.deepEqual(keys(core, core.snapshot()[far].catalogId), ['title', 'state']);
  await core.browse('preservation', 'aside'); assert.deepEqual(keys(core, core.snapshot().aside.catalogId), ['title', 'state']);
  assert.equal(keys(core, 'tasks').length, 4);
});

test('Main history restores observations under current shared column choices; it does not undo preferences', async () => {
  const { core, shell } = fresh(); await core.browse('preservation'); await core.open('preservation', 'p-atlas');
  core.setColumnVisible('preservation', 'kind', false); const calls = { ...shell.calls };
  core.navigateHistory('back'); assert.equal(core.snapshot().main.kind, 'explorer'); assert.equal(keys(core).includes('kind'), false);
  core.resetColumns('preservation'); core.navigateHistory('forward'); core.navigateHistory('back');
  assert.equal(keys(core).length, 4); assert.deepEqual(shell.calls, calls);
});

test('hiding a searched/sorted attribute does not change search, sort, row order or freshness', async () => {
  const { core, shell } = fresh(); await core.browse('preservation'); core.present({ searchField: 'collection', filter: 'field', sort: 'kind', descending: true });
  const before = core.snapshot().main, rows = core.rows(), calls = { ...shell.calls };
  core.setColumnVisible('preservation', 'collection', false); core.setColumnVisible('preservation', 'kind', false);
  assert.deepEqual(core.snapshot().main, before); assert.deepEqual(core.rows(), rows); assert.deepEqual(shell.calls, calls);
});

test('required/unknown columns and invalid values fail before mutating shared preferences', () => {
  const { core } = fresh(); const before = core.columnChoices('tasks');
  assert.throws(() => core.setColumnVisible('tasks', 'title', false), /Required/);
  assert.throws(() => core.setColumnVisible('tasks', 'absent', false), /Unsupported/);
  assert.throws(() => core.setColumnVisible('tasks', 'area', 'false'), /Unsupported/);
  assert.throws(() => core.setColumnVisible('outside', 'title', false), /Unknown catalog/);
  assert.deepEqual(core.columnChoices('tasks'), before);
  assert.equal(core.setColumnVisible('tasks', 'area', true), false);
});

test('at least one column stays visible even when a provider supplies no required field', () => {
  const descriptor = [{ id: 'custom', columns: [{ key: 'first', label: 'First' }, { key: 'second', label: 'Second' }] }];
  const core = new WorkspaceCore({ describe: () => descriptor }); core.setColumnVisible('custom', 'first', false);
  assert.throws(() => core.setColumnVisible('custom', 'second', false), /At least one/); assert.deepEqual(keys(core, 'custom'), ['second']);
  for (const columns of [[{ key: 'a', label: 'A', required: 'yes' }], [{ key: 'a', label: 'A' }, { key: 'a', label: 'Again' }]]) {
    assert.throws(() => new WorkspaceCore({ describe: () => [{ id: 'invalid', columns }] }), /Invalid column/);
  }
});

test('reset affects only that catalog visibility, retains widths, and starts fresh in a new running Core', () => {
  const { core } = fresh(); core.resizeColumn('preservation', 'kind', 234);
  core.setColumnVisible('preservation', 'kind', false); core.setColumnVisible('tasks', 'next', false);
  assert.equal(core.resetColumns('preservation'), true); assert.equal(keys(core).length, 4);
  assert.equal(core.columnWidth('preservation', 'kind'), 234); assert.equal(keys(core, 'tasks').includes('next'), false);
  assert.equal(core.resetColumns('preservation'), false); assert.equal(keys(fresh().core, 'tasks').length, 4);
});
