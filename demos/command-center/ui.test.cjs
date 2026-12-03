'use strict';
// Small deterministic DOM adapter: verifies the actual UI wiring, not browser layout or native event delivery.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const TccCore = require('./core.js');
const TccFixtures = require('./fixture-shell.js');
const TccPresentation = require('./presentation.js');

function adapter() {
  let document;
  class Element {
    constructor(tag) {
      this.tagName = tag.toUpperCase(); this.children = []; this.parentNode = null; this.dataset = {}; this.style = {}; this.attributes = {};
      this.events = new Map(); this.className = ''; this.id = ''; this.hidden = false; this.disabled = false;
      this.scrollTop = 0; this.scrollLeft = 0; this.scrollHeight = 600; this.clientHeight = 150; this.clientWidth = 1000; this.offsetWidth = 200; this.offsetHeight = 25;
      this.classList = { add: name => this.classList.toggle(name, true), toggle: (name, on) => {
        const values = new Set(this.className.split(' ').filter(Boolean));
        if (on) values.add(name); else values.delete(name); this.className = [...values].join(' ');
      } };
    }
    set textContent(value) { this._text = String(value); this.replaceChildren(); }
    get textContent() { return (this._text || '') + this.children.map(c => c.textContent).join(''); }
    append(...children) { for (const child of children) { child.remove(); child.parentNode = this; this.children.push(child); } }
    remove() { if (this.parentNode) { const p = this.parentNode; p.children.splice(p.children.indexOf(this), 1); this.parentNode = null; } }
    replaceChildren(...children) { for (const child of [...this.children]) child.remove(); this.append(...children); }
    setAttribute(key, value) { this.attributes[key] = String(value); }
    removeAttribute(key) { delete this.attributes[key]; }
    getAttribute(key) { return key === 'id' ? this.id : this.attributes[key]; }
    addEventListener(type, fn) { if (!this.events.has(type)) this.events.set(type, new Set()); this.events.get(type).add(fn); }
    removeEventListener(type, fn) { this.events.get(type)?.delete(fn); }
    dispatch(type, extra = {}) {
      const event = { target: this, button: 0, preventDefault() { this.defaultPrevented = true; }, stopPropagation() {}, ...extra };
      for (const fn of this.events.get(type) || []) fn(event); return event;
    }
    matches(selector) {
      const tag = selector.match(/^[a-z0-9]+/i)?.[0]; if (tag && tag.toUpperCase() !== this.tagName) return false;
      for (const [, c] of selector.matchAll(/\.([\w-]+)/g)) if (!this.className.split(' ').includes(c)) return false;
      for (const [, key, quoted] of selector.matchAll(/\[([\w-]+)(?:="([^"]*)")?\]/g)) {
        const value = key.startsWith('data-') ? this.dataset[key.slice(5).replace(/-([a-z])/g, (_, x) => x.toUpperCase())] : this.getAttribute(key);
        if (value === undefined || value === null || (quoted !== undefined && value !== quoted)) return false;
      }
      return true;
    }
    querySelectorAll(selector) { return this.children.flatMap(c => [...(c.matches(selector) ? [c] : []), ...c.querySelectorAll(selector)]); }
    querySelector(selector) { return this.querySelectorAll(selector)[0] || null; }
    closest(selector) { return this.matches(selector) ? this : this.parentNode?.closest(selector); }
    contains(other) { return this === other || this.children.some(c => c.contains(other)); }
    get isConnected() { return document.contains(this); }
    focus() { document.activeElement = this; }
    scrollIntoView() {}
    setPointerCapture() {}
    getBoundingClientRect() { return { left: 10, top: 10, bottom: 30, width: 300, height: 25 }; }
  }
  document = new Element('document'); document.activeElement = null;
  document.createElement = tag => new Element(tag);
  document.getElementById = id => document.querySelectorAll('*').find(n => n.id === id) || null;
  for (const id of ['pane-rail', 'tooltip', 'global-home', 'scenario', 'demo-toggle', 'demo-panel', 'demo-condition', 'read-count', 'column-panel']) {
    const node = new Element('div'); node.id = id; document.append(node);
  }
  document.getElementById('tooltip').hidden = true;
  document.getElementById('demo-panel').hidden = true;
  document.getElementById('column-panel').hidden = true;
  document.getElementById('demo-panel').append(document.getElementById('scenario'));
  return document;
}
async function boot(startCatalog = 'preservation') {
  const document = adapter(); let core;
  let now = 0, timerSerial = 0, resizeCallback; const timers = new Map();
  const clock = { tick(ms) {
    const end = now + ms;
    for (;;) {
      const next = [...timers].filter(([, timer]) => timer.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
      if (!next) break;
      now = next[1].at; timers.delete(next[0]); next[1].fn();
    }
    now = end;
  } };
  const context = vm.createContext({ document, structuredClone, innerWidth: 1200, innerHeight: 800, TccFixtures, TccPresentation,
    setTimeout: (fn, delay) => { const id = ++timerSerial; timers.set(id, { fn, at: now + delay }); return id; },
    clearTimeout: id => timers.delete(id),
    getComputedStyle: () => ({ paddingLeft: '10px', paddingRight: '10px' }),
    ResizeObserver: class { constructor(fn) { resizeCallback = fn; } observe() {} },
    TccCore: { ...TccCore, WorkspaceCore: class extends TccCore.WorkspaceCore { constructor(...args) { super(...args); core = this; } } }
  });
  new vm.Script(fs.readFileSync(path.join(__dirname, 'ui.js'), 'utf8')).runInContext(context);
  if (startCatalog) document.getElementById('home-catalog-' + startCatalog).dispatch('click');
  await new Promise(resolve => setImmediate(resolve));
  return { document, core, clock, resize: width => { document.getElementById('pane-rail').clientWidth = width; resizeCallback(); },
    find: id => { const node = document.getElementById(id); assert.ok(node, id); return node; } };
}

function dragData() {
  const values = new Map();
  return { effectAllowed: '', dropEffect: '', setData: (key, value) => values.set(key, value), getData: key => values.get(key) || '', values };
}

async function reorderSetup() {
  const ui = await boot(); ui.core.move('main', 'right');
  await ui.core.browse('tasks'); ui.core.move('main', 'right');
  await ui.core.open('preservation', 'p-atlas'); ui.core.move('main', 'right');
  return { ...ui, ids: ui.core.tabs('aside').map(t => t.id) };
}
test('UI same-strip drag shows insertion marker without changing order until drop, preserving active context', async () => {
  const { core, find, document, ids: [a, b, c] } = await reorderSetup(), dataTransfer = dragData();
  const before = core.snapshot().aside, calls = { ...core.shell.calls }, entry = find('tab-' + a).closest('.tab-entry');
  find('aside').querySelector('.tab-strip').scrollLeft = 90;
  find('tab-' + c).dispatch('dragstart', { dataTransfer });
  find('aside').dispatch('dragover', { dataTransfer, target: find('tab-' + a), clientX: 20 });
  assert.match(entry.className, /tab-drop-before/); assert.deepEqual(core.tabs('aside').map(t => t.id), [a, b, c]);
  find('aside').dispatch('drop', { dataTransfer, target: find('tab-' + a), clientX: 20 });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [c, a, b]); assert.deepEqual(core.snapshot().aside, before);
  assert.equal(document.activeElement.id, 'tab-' + c); assert.equal(find('aside').querySelector('.tab-strip').scrollLeft, 90);
  assert.deepEqual(core.shell.calls, calls); assert.equal(find('aside').querySelectorAll('.tab-drop-before').length, 0);
});
test('UI right half and blank strip drops place the original tab after its target or at the end', async () => {
  const { core, find, ids: [a, b, c] } = await reorderSetup(); let dataTransfer = dragData();
  find('tab-' + a).dispatch('dragstart', { dataTransfer });
  find('aside').dispatch('dragover', { dataTransfer, target: find('tab-' + b), clientX: 290 });
  assert.match(find('tab-' + b).closest('.tab-entry').className, /tab-drop-after/);
  find('aside').dispatch('drop', { dataTransfer, target: find('tab-' + b), clientX: 290 });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [b, a, c]);
  dataTransfer = dragData(); find('tab-' + a).dispatch('dragstart', { dataTransfer });
  find('aside').dispatch('drop', { dataTransfer, target: find('aside').querySelector('.tab-strip') });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [b, c, a]);
});
test('UI reorder keyboard keeps activation separate, has bounded edges and retains ordinary tab navigation', async () => {
  const { core, find, document, ids: [a, b, c] } = await reorderSetup();
  find('tab-' + c).focus(); const before = core.snapshot().aside;
  find('tab-' + c).dispatch('keydown', { key: 'ArrowLeft', altKey: true, shiftKey: true });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [a, c, b]); assert.deepEqual(core.snapshot().aside, before);
  assert.equal(document.activeElement.id, 'tab-' + c);
  find('tab-' + c).dispatch('keydown', { key: 'ArrowLeft', altKey: true, shiftKey: true });
  find('tab-' + c).dispatch('keydown', { key: 'ArrowLeft', altKey: true, shiftKey: true });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [c, a, b]);
  find('tab-' + c).dispatch('keydown', { key: 'ArrowRight', altKey: true, shiftKey: true });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [a, c, b]);
  find('tab-' + c).dispatch('keydown', { key: 'ArrowRight' });
  assert.equal(core.tabs('aside').find(t => t.active).id, b);
});
test('UI canceled, modified, foreign and same-window body drops never reorder or duplicate', async () => {
  const { core, find, document, ids: [a, b, c] } = await reorderSetup();
  for (const variant of ['escape', 'outside', 'ctrl', 'shift', 'alt', 'foreign', 'body']) {
    const dataTransfer = dragData(); find('tab-' + c).dispatch('dragstart', { dataTransfer });
    find('aside').dispatch('dragover', { dataTransfer, target: find('tab-' + a), clientX: 20 });
    if (variant === 'escape') document.dispatch('keydown', { key: 'Escape' });
    if (variant === 'outside') document.dispatch('drop', { dataTransfer });
    if (variant === 'foreign') dataTransfer.setData('application/x-tcc-workspace', 'foreign');
    find('aside').dispatch('drop', { dataTransfer, target: variant === 'body' ? find('aside') : find('tab-' + a), clientX: 20,
      ctrlKey: variant === 'ctrl', shiftKey: variant === 'shift', altKey: variant === 'alt' });
    assert.deepEqual(core.tabs('aside').map(t => t.id), [a, b, c], variant);
    assert.equal(find('aside').querySelectorAll('.tab-drop-before').length, 0);
  }
});
test('UI reorder keeps a native drag handle mounted through its reply and rejects a replaced source', async () => {
  const { core, find, ids: [a, b, c] } = await reorderSetup();
  const result = await core.shell.read({ catalogId: 'preservation', resourceId: 'p-atlas' });
  let finish; core.shell.read = () => new Promise(resolve => { finish = resolve; });
  const pending = core.refresh('aside'), handle = find('tab-' + a), dataTransfer = dragData();
  handle.dispatch('dragstart', { dataTransfer }); finish(result); await pending;
  assert.equal(find('tab-' + a), handle);
  find('aside').dispatch('drop', { dataTransfer, target: find('tab-' + c), clientX: 290 });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [b, c, a]); assert.equal(core.snapshot().aside.status, 'ready');
  const staleTransfer = dragData(); find('tab-' + a).dispatch('dragstart', { dataTransfer: staleTransfer });
  await core.browse('tasks', 'aside');
  find('aside').dispatch('drop', { dataTransfer: staleTransfer, target: find('tab-' + b), clientX: 20 });
  assert.deepEqual(core.tabs('aside').map(t => t.id), [b, c, a]);
});

test('actual UI starts, moves into leftmost tabs, switches tabs and restores Main through its controls', async () => {
  const { document, core, find } = await boot();
  find('move-main-right').dispatch('click');
  assert.equal(core.tabs('aside').length, 1); const first = core.tabs('aside')[0].id;
  find('global-home').dispatch('click'); find('home-catalog-tasks').dispatch('click'); await new Promise(resolve => setImmediate(resolve));
  find('move-main-right').dispatch('click'); assert.equal(core.tabs('aside').length, 2);
  assert.equal(find('aside').querySelectorAll('[role="tab"]').length, 2);
  find('tab-' + first).dispatch('click'); assert.equal(core.snapshot().aside.catalogId, 'preservation');
  find('global-home').dispatch('click'); find('home-catalog-tasks').dispatch('click'); await new Promise(resolve => setImmediate(resolve));
  find('move-aside-left').dispatch('click'); assert.equal(core.snapshot().main.catalogId, 'preservation');
  find('main-back').dispatch('click'); assert.equal(core.snapshot().main.catalogId, 'tasks');
  assert.match(find('main').querySelector('.pane-status').textContent, /History View/);
  assert.equal(find('main').querySelectorAll('.control-row').length, 3);
  assert.equal(find('aside').querySelectorAll('.control-row').length, 3);
  assert.ok(document.activeElement);
});

test('actual arrow listeners use farthest/new correctly and suppress reserved modifier movements', async () => {
  const { core, find } = await boot();
  const before = core.snapshot(); find('move-main-right').dispatch('click', { metaKey: true });
  assert.deepEqual(core.snapshot(), before);
  find('move-main-right').dispatch('auxclick', { button: 1 }); assert.deepEqual(core.snapshot(), before);
  find('move-main-right').dispatch('keydown', { key: 'Enter', shiftKey: true }); assert.equal(core.paneIds().length, 3);
  await core.browse('tasks'); const far = core.paneIds().at(-1);
  find('move-main-right').dispatch('contextmenu', { button: 2 }); assert.equal(core.tabs(far).length, 2);
  assert.equal(core.tabs('aside').length, 0);
  find('move-' + far + '-left').dispatch('keydown', { key: 'Enter', altKey: true }); assert.equal(core.snapshot().main.catalogId, 'tasks');
});

test('Ctrl-click copies through the actual arrow without moving or rereading the source', async () => {
  const { core, document, find } = await boot(); const source = core.snapshot().main, calls = { ...core.shell.calls };
  find('move-main-right').dispatch('click', { ctrlKey: true });
  assert.deepEqual(core.snapshot().main, source); assert.equal(core.tabs('aside').length, 1);
  assert.notEqual(core.snapshot().aside.sessionId, source.sessionId); assert.deepEqual(core.shell.calls, calls);
  assert.match(find('status-aside').textContent, /Copied Display.*Not Refreshed/);
  assert.equal(document.activeElement.id, 'tab-' + core.tabs('aside')[0].id);
  assert.match(find('move-main-right').dataset.help, /Add Ctrl: Copy Display Instead Of Moving/);
  assert.equal(find('aside').querySelectorAll('.control-row').length, 3);
  assert.equal(document.getElementById('aside-back'), null);
});

test('Ctrl mouse and keyboard copy variants retain source and use the existing destination map', async () => {
  const { core, find } = await boot(); const source = core.snapshot().main;
  find('move-main-right').dispatch('keydown', { key: 'Enter', ctrlKey: true, shiftKey: true });
  const far = core.paneIds().at(-1); assert.equal(core.tabs(far).length, 1); assert.deepEqual(core.snapshot().main, source);
  find('move-main-right').dispatch('contextmenu', { button: 2, ctrlKey: true }); assert.equal(core.tabs(far).length, 2);
  find('move-main-right').dispatch('keydown', { key: ' ', ctrlKey: true }); assert.equal(core.tabs('aside').length, 1);
  const tabs = core.tabs(far), history = core.historyState().back;
  find('move-' + far + '-left').dispatch('keydown', { key: 'Enter', ctrlKey: true, altKey: true });
  assert.deepEqual(core.tabs(far), tabs); assert.equal(core.historyState().back, history + 1);
  assert.notEqual(core.snapshot().main.sessionId, tabs[0].workspace.sessionId);
});

test('UI copy skips condensed windows and shows an unfinished-read copy without inheriting its reply', async () => {
  const { core, find } = await boot(); let resolve;
  core.shell.list = () => new Promise(r => { resolve = r; }); const pending = core.refresh();
  find('condense-aside').dispatch('click'); find('move-main-right').dispatch('click', { ctrlKey: true });
  const far = core.paneIds().at(-1); assert.notEqual(far, 'aside'); assert.equal(core.isCollapsed('aside'), true);
  assert.match(find('status-' + far).textContent, /Copied Display.*unfinished read/);
  resolve({ status: 'failed', message: 'Only the source receives this' }); await pending;
  assert.equal(core.snapshot().main.status, 'failed'); assert.equal(core.snapshot()[far].status, 'unknown');
  assert.doesNotMatch(find('status-' + far).textContent, /Only the source/);
});

test('UI removes a closed window and its obsolete divider while retaining adjacent controls', async () => {
  const { document, core, find } = await boot();
  find('move-main-right').dispatch('click', { shiftKey: true }); const far = core.paneIds().at(-1);
  find('close-window-aside').dispatch('click');
  assert.equal(document.getElementById('aside'), null);
  assert.equal(find('pane-rail').querySelectorAll('.pane-divider').length, 1);
  find('move-' + far + '-left').dispatch('click'); assert.equal(core.snapshot().main.catalogId, 'preservation');
  assert.equal(find(far).querySelectorAll('[role="tab"]').length, 0);
});

test('hover tooltip waits 2500ms, separates functions, and cancels on exit or target change', async () => {
  const { document, clock, find } = await boot(); const arrow = find('move-main-right'), tooltip = find('tooltip');
  document.dispatch('pointerover', { target: arrow }); clock.tick(2499); assert.equal(tooltip.hidden, true);
  clock.tick(1); assert.equal(tooltip.hidden, false); assert.match(tooltip.textContent, /Move Right\nClick: Next Expanded Window\nRight-Click/);
  assert.equal(arrow.getAttribute('aria-describedby'), 'tooltip');
  document.dispatch('pointerout', { target: arrow, relatedTarget: null }); assert.equal(tooltip.hidden, true);
  assert.equal(arrow.getAttribute('aria-describedby'), undefined);
  document.dispatch('pointerover', { target: arrow }); clock.tick(2000);
  const home = find('main-home'); document.dispatch('pointerout', { target: arrow, relatedTarget: home });
  clock.tick(500); assert.equal(tooltip.hidden, true); clock.tick(2000); assert.match(tooltip.textContent, /Main Menu/);
});

test('tooltip cannot reappear after interaction, Escape, removal or resize; keyboard help is immediate', async () => {
  const { document, clock, core, resize, find } = await boot(); const tooltip = find('tooltip');
  document.dispatch('pointerover', { target: find('move-main-right') }); clock.tick(2000);
  document.dispatch('pointerdown'); clock.tick(3000); assert.equal(tooltip.hidden, true);
  document.dispatch('pointerover', { target: find('move-main-right') }); document.dispatch('keydown', { key: 'Escape' });
  clock.tick(3000); assert.equal(tooltip.hidden, true);
  document.dispatch('pointerover', { target: find('move-main-right') }); await core.browse('tasks');
  clock.tick(3000); assert.equal(tooltip.hidden, true);
  document.dispatch('focusin', { target: find('main-home') }); assert.equal(tooltip.hidden, false);
  resize(750); assert.equal(tooltip.hidden, true);
});

test('tab wheel maps ordinary, Shift and native horizontal motion once; it never scrolls vertically or captures zoom', async () => {
  const { core, find } = await boot(); core.move('main', 'right'); const strip = find('aside').querySelector('.tab-strip');
  let event = strip.dispatch('wheel', { deltaX: 0, deltaY: 40, deltaMode: 0 }); assert.equal(strip.scrollLeft, 40); assert.equal(event.defaultPrevented, true);
  event = strip.dispatch('wheel', { shiftKey: true, deltaX: 0, deltaY: 40, deltaMode: 0 }); assert.equal(strip.scrollLeft, 80);
  strip.dispatch('wheel', { shiftKey: true, deltaX: 30, deltaY: 30, deltaMode: 0 }); assert.equal(strip.scrollLeft, 110);
  strip.dispatch('wheel', { deltaX: -20, deltaY: 0, deltaMode: 0 }); assert.equal(strip.scrollLeft, 90);
  strip.dispatch('wheel', { deltaX: 0, deltaY: 2, deltaMode: 1 }); assert.equal(strip.scrollLeft, 122);
  assert.equal(strip.scrollTop, 0);
  event = strip.dispatch('wheel', { ctrlKey: true, deltaX: 0, deltaY: 100, deltaMode: 0 }); assert.equal(strip.scrollLeft, 122); assert.notEqual(event.defaultPrevented, true);
});

test('UI refits the whole rail on resize and pane add/remove, without resetting workspace state', async () => {
  const { core, resize, find } = await boot();
  const total = () => core.paneIds().reduce((sum, id) => sum + core.paneWidth(id), 20 + 9 * (core.paneIds().length - 1));
  assert.equal(total(), 1000); const before = core.snapshot(); resize(700);
  assert.equal(total(), 700); assert.deepEqual(core.snapshot(), before);
  find('move-main-right').dispatch('click', { shiftKey: true }); assert.equal(total(), 700);
  const far = core.paneIds().at(-1); assert.equal(core.snapshot()[far].catalogId, 'preservation');
  const beforeDrag = core.paneWidth(far); const previous = core.paneIds().at(-2);
  core.resizePair(previous, far, core.paneWidth(previous) + 20, beforeDrag - 20);
  assert.equal(total(), 700); assert.ok(core.paneWidth(far) < beforeDrag);
  find('close-window-aside').dispatch('click'); assert.equal(total(), 700);
  resize(1400); assert.equal(total(), 1400); assert.ok(core.paneIds().every(id => core.paneWidth(id) >= TccCore.MIN_PANE));
});

test('W control condenses/reopens retained tabs and scroll state; alternate keyboard/mouse reopening stays narrow', async () => {
  const { core, document, find, resize } = await boot(); resize(1400);
  find('move-main-right').dispatch('click'); const tab = core.tabs('aside')[0].id;
  core.resizePair('main', 'aside', 871, 500);
  const scroll = find('aside').querySelector('.content-scroll'); scroll.scrollTop = 87; scroll.scrollLeft = 23; scroll.dispatch('scroll');
  find('condense-aside').dispatch('click'); assert.equal(core.isCollapsed('aside'), true);
  assert.equal(find('aside').querySelector('.content-scroll'), null); assert.match(find('aside').textContent, /1 Tab/);
  assert.equal(find('condense-aside').getAttribute('aria-expanded'), 'false');
  assert.equal(document.activeElement, find('condense-aside')); assert.ok(document.getElementById('condense-main'));
  find('condense-aside').dispatch('contextmenu', { button: 2 }); assert.equal(core.paneWidth('aside'), 280);
  assert.equal(core.tabs('aside')[0].id, tab); assert.equal(find('aside').querySelector('.content-scroll').scrollTop, 87);
  assert.equal(find('aside').querySelector('.content-scroll').scrollLeft, 23);
  find('condense-aside').dispatch('keydown', { key: 'Enter' }); find('condense-aside').dispatch('keydown', { key: 'Enter' });
  assert.equal(core.paneWidth('aside'), 500);
  find('condense-aside').dispatch('click'); find('condense-aside').dispatch('keydown', { key: 'Enter', altKey: true }); assert.equal(core.paneWidth('aside'), 280);
});

test('UI keeps skipped windows condensed and does not move left into a collapsed Main', async () => {
  const { core, find } = await boot(); find('condense-aside').dispatch('click');
  const handle = find('pane-rail').querySelector('.pane-divider'), before = core.paneWidth('aside');
  assert.equal(handle.getAttribute('aria-disabled'), 'true'); assert.equal(handle.tabIndex, -1);
  handle.dispatch('keydown', { key: 'ArrowLeft' }); assert.equal(core.paneWidth('aside'), before);
  handle.dispatch('pointerdown', { clientX: 100, pointerId: 1 }); handle.dispatch('pointermove', { clientX: 300 }); assert.equal(core.paneWidth('aside'), before);
  find('move-main-right').dispatch('click'); const far = core.paneIds().at(-1);
  assert.equal(core.isCollapsed('aside'), true); assert.equal(find(far).querySelectorAll('[role="tab"]').length, 1);
  find('condense-main').dispatch('click'); assert.equal(find('move-' + far + '-left').disabled, true);
  assert.match(find('move-' + far + '-left').dataset.help, /No Expanded Window/);
});

test('Main collapse and deliberate Home/catalog reopening retain the chosen narrow width', async () => {
  const { core, find } = await boot(); find('condense-main').dispatch('click'); find('condense-aside').dispatch('click');
  assert.equal(find('main').querySelector('.content-scroll'), null);
  assert.match(find('main').textContent, /Main/); assert.equal(core.isCollapsed('main'), true);
  find('global-home').dispatch('click'); assert.equal(core.isCollapsed('main'), false); assert.equal(core.paneWidth('main'), 280);
  assert.equal(core.snapshot().main.kind, 'home'); assert.equal(core.isCollapsed('aside'), true);
  find('condense-main').dispatch('click'); find('global-home').dispatch('click'); find('home-catalog-tasks').dispatch('click'); await new Promise(r => setImmediate(r));
  assert.equal(core.isCollapsed('main'), false); assert.equal(core.snapshot().main.catalogId, 'tasks');
  assert.equal(core.paneWidth('main'), 280); assert.equal(core.isCollapsed('aside'), true);
});

test('W right-click restores full width after narrow reveal; manual divider input removes that action', async () => {
  const { core, find, resize } = await boot(); resize(1400); core.resizePair('main', 'aside', 871, 500);
  find('condense-aside').dispatch('click'); find('condense-aside').dispatch('contextmenu', { button: 2 });
  assert.equal(core.paneWidth('aside'), 280); assert.match(find('condense-aside').dataset.help, /Right-Click.*Restore Remembered Width/);
  find('condense-aside').dispatch('contextmenu', { button: 2 }); assert.equal(core.paneWidth('aside'), 500);
  find('condense-aside').dispatch('click'); find('condense-aside').dispatch('contextmenu', { button: 2 });
  find('pane-rail').querySelector('.pane-divider').dispatch('keydown', { key: 'ArrowLeft' });
  const adjusted = core.paneWidth('aside'); assert.equal(core.canRestoreWidth('aside'), false);
  assert.doesNotMatch(find('condense-aside').dataset.help, /Restore Remembered Width/);
  find('condense-aside').dispatch('contextmenu', { button: 2 }); assert.equal(core.paneWidth('aside'), adjusted);
});

test('UI starts on Home with no provider reads; Home catalog choice replaces only Main', async () => {
  const { core, document, find } = await boot(null);
  assert.equal(core.snapshot().main.kind, 'home'); assert.deepEqual(core.shell.calls, { list: 0, read: 0 });
  assert.ok(find('home-catalog-preservation')); assert.ok(find('home-catalog-tasks'));
  assert.equal(document.getElementById('nav-preservation'), null); assert.equal(document.getElementById('nav-tasks'), null);
  find('home-catalog-preservation').dispatch('click'); await new Promise(r => setImmediate(r));
  assert.equal(core.snapshot().main.catalogId, 'preservation'); assert.equal(core.shell.calls.list, 1);
  find('move-main-right').dispatch('click'); const side = core.tabs('aside');
  find('home-catalog-tasks').dispatch('click'); await new Promise(r => setImmediate(r));
  assert.equal(core.snapshot().main.catalogId, 'tasks'); assert.deepEqual(core.tabs('aside'), side);
  assert.equal(document.getElementById('home-catalog-preservation'), null);
  const calls = { ...core.shell.calls }; find('global-home').dispatch('click');
  assert.deepEqual(core.shell.calls, calls); assert.deepEqual(core.tabs('aside'), side);
});

test('Demo panel toggle, outside close and Escape preserve focus and do not touch workspace state', async () => {
  const { core, document, find } = await boot(null); const before = core.snapshot(), panel = find('demo-panel'), toggle = find('demo-toggle');
  assert.equal(panel.hidden, true); toggle.dispatch('click'); assert.equal(panel.hidden, false);
  assert.equal(toggle.getAttribute('aria-expanded'), 'true'); assert.equal(document.activeElement, find('scenario'));
  document.dispatch('pointerdown', { target: find('scenario') }); assert.equal(panel.hidden, false);
  document.dispatch('keydown', { key: 'Escape' }); assert.equal(panel.hidden, true);
  assert.equal(toggle.getAttribute('aria-expanded'), 'false'); assert.equal(document.activeElement, toggle);
  toggle.dispatch('click'); document.dispatch('pointerdown', { target: find('main') }); assert.equal(panel.hidden, true);
  toggle.dispatch('click'); toggle.dispatch('click'); assert.equal(panel.hidden, true);
  assert.deepEqual(core.snapshot(), before); assert.deepEqual(core.shell.calls, { list: 0, read: 0 });
});

test('changing a Demo condition updates its label but waits for an explicit read', async () => {
  const { core, find } = await boot(); const before = core.snapshot(), calls = { ...core.shell.calls };
  find('demo-toggle').dispatch('click'); const select = find('scenario'); select.value = 'failed'; select.dispatch('change');
  assert.deepEqual(core.snapshot(), before); assert.deepEqual(core.shell.calls, calls);
  assert.equal(find('demo-condition').textContent, 'Failed'); assert.match(find('demo-toggle').getAttribute('aria-label'), /Failed/);
  find('refresh-main').dispatch('click'); await new Promise(r => setImmediate(r)); assert.equal(core.snapshot().main.status, 'failed');
  select.value = 'normal'; select.dispatch('change'); assert.equal(core.snapshot().main.status, 'failed');
  assert.equal(find('demo-condition').textContent, 'Normal');
});

test('status mini-view browses historical events without jumping on new results and Latest restores current condition', async () => {
  const { core, find } = await boot(); const scope = core.snapshot().main.logScopeId;
  find('status-main').dispatch('wheel', { deltaY: -10, deltaX: 0 });
  const old = find('status-main').querySelector('.status-text').textContent;
  assert.match(old, /Earlier event/); core.shell.setScenario('failed'); await core.refresh();
  assert.equal(find('status-main').querySelector('.status-text').textContent, old);
  assert.match(find('status-main').querySelector('.event-now').textContent, /failed/);
  assert.equal(core.snapshot().main.logScopeId, scope);
  find('log-latest-main').dispatch('click');
  assert.doesNotMatch(find('status-main').querySelector('.status-text').textContent, /Earlier event/);
  assert.match(find('status-main').textContent, /did not complete|Old Observation/);
});

test('expanded overlay filters the same central logger and never displaces content or reads', async () => {
  const { core, find } = await boot(); await core.browse('tasks', 'aside'); const state = core.snapshot(), calls = { ...core.shell.calls };
  find('log-toggle-main').dispatch('click'); assert.equal(find('event-list-main').querySelectorAll('.event-entry').length, 2);
  find('log-scope-main').dispatch('click'); assert.equal(find('event-list-main').querySelectorAll('.event-entry').length, 4);
  find('log-toggle-aside').dispatch('click'); find('log-scope-aside').dispatch('click');
  assert.equal(find('event-list-aside').querySelectorAll('.event-entry').length, core.journal.info().retained);
  const height = parseInt(find('event-dock-main').style.height);
  find('log-resize-main').dispatch('keydown', { key: 'ArrowUp' }); assert.equal(parseInt(find('event-dock-main').style.height), height + 10);
  find('log-close-main').dispatch('click'); assert.deepEqual(core.snapshot(), state); assert.deepEqual(core.shell.calls, calls);
});

test('pinned event eviction is explicit rather than silently selecting a newer entry', async () => {
  const { core, find } = await boot(); find('status-main').dispatch('keydown', { key: 'ArrowUp' });
  for (let i = 0; i < 201; i++) core.journal.append({ scopeId: 'other', type: 'read-result', status: 'ready', source: 'Synthetic burst' });
  assert.match(find('status-main').textContent, /no longer retained/);
  find('log-toggle-main').dispatch('click'); assert.match(find('event-dock-main').querySelector('.event-retention').textContent, /Earlier App Events Removed/);
  find('log-latest-main').dispatch('click'); assert.doesNotMatch(find('status-main').textContent, /no longer retained/);
});

test('log view state follows a moved workspace and respects Ctrl-wheel zoom', async () => {
  const { core, find } = await boot(); find('log-toggle-main').dispatch('click');
  find('status-main').dispatch('keydown', { key: 'ArrowUp' });
  const earlier = find('status-main').querySelector('.status-text').textContent;
  const event = find('status-main').dispatch('wheel', { ctrlKey: true, deltaY: 100 }); assert.notEqual(event.defaultPrevented, true);
  find('move-main-right').dispatch('click'); assert.equal(find('status-aside').querySelector('.status-text').textContent, earlier);
  assert.ok(find('event-dock-aside')); assert.equal(core.snapshot().aside.catalogId, 'preservation');
});

test('manual overlay scroll and a selected row stay put when the shared log receives a burst', async () => {
  const { core, find } = await boot(); find('log-toggle-main').dispatch('click');
  const list = find('event-list-main'); list.scrollTop = 33; list.dispatch('scroll');
  const scopeId = core.snapshot().main.logScopeId;
  for (let i = 0; i < 5; i++) core.journal.append({ scopeId, type: 'read-result', status: 'ready', source: 'Synthetic burst' });
  assert.equal(find('event-list-main').scrollTop, 33);
  const row = find('event-list-main').querySelector('.event-entry'); row.dispatch('click');
  assert.equal(find('event-list-main').scrollTop, 33);
  const pinned = find('status-main').querySelector('.status-text').textContent;
  core.journal.append({ scopeId, type: 'read-started', status: 'loading', source: 'Synthetic burst' });
  assert.equal(find('status-main').querySelector('.status-text').textContent, pinned); assert.equal(find('event-list-main').scrollTop, 33);
  find('log-follow-main').dispatch('click'); assert.equal(find('event-list-main').scrollTop, find('event-list-main').scrollHeight);
});

test('Main title drag moves only on completed drop and serializes no content into the payload', async () => {
  const { core, find, document } = await boot(); const title = find('main').querySelector('h1'), source = core.snapshot().main;
  const dataTransfer = dragData(), calls = { ...core.shell.calls }; assert.equal(title.draggable, true);
  title.dispatch('dragstart', { dataTransfer }); assert.equal(dataTransfer.effectAllowed, 'copyMove');
  assert.deepEqual([...dataTransfer.values.keys()], ['application/x-tcc-workspace']); assert.match([...dataTransfer.values.values()][0], /^tcc-drag-\d+$/);
  find('aside').dispatch('dragover', { dataTransfer }); assert.match(find('aside').dataset.dropLabel, /Move Here/);
  assert.deepEqual(core.snapshot().main, source); assert.equal(core.tabs('aside').length, 0);
  find('aside').dispatch('drop', { dataTransfer });
  assert.equal(core.snapshot().main.kind, 'home'); assert.equal(core.snapshot().aside.sessionId, source.sessionId);
  assert.deepEqual(core.shell.calls, calls); assert.equal(document.activeElement.id, 'tab-' + core.tabs('aside')[0].id);
  assert.equal(find('aside').dataset.dropLabel, undefined);
});

test('hovering a collapsed target does not reveal it; a completed Ctrl-drop reveals narrowly and copies', async () => {
  const { core, find } = await boot(); find('condense-aside').dispatch('click');
  const source = core.snapshot().main, remembered = core.layout.folds.aside.rememberedWidth, dataTransfer = dragData();
  find('main').querySelector('h1').dispatch('dragstart', { dataTransfer });
  find('aside').dispatch('dragover', { dataTransfer, ctrlKey: true });
  assert.equal(dataTransfer.dropEffect, 'copy'); assert.equal(core.isCollapsed('aside'), true); assert.match(find('aside').dataset.dropLabel, /Copy Here.*Narrowly/);
  find('aside').dispatch('drop', { dataTransfer, ctrlKey: true });
  assert.equal(core.isCollapsed('aside'), false); assert.equal(core.paneWidth('aside'), TccCore.NARROW_PANE);
  assert.equal(core.layout.folds.aside.rememberedWidth, remembered); assert.deepEqual(core.snapshot().main, source);
  assert.notEqual(core.snapshot().aside.sessionId, source.sessionId); assert.match(find('status-aside').textContent, /Copied Display/);
});

test('inactive tab drag names that tab without replacing the source active context', async () => {
  const { core, find } = await boot(); core.move('main', 'right'); const old = core.tabs('aside')[0];
  await core.browse('tasks'); core.move('main', 'right'); const active = core.snapshot().aside, dataTransfer = dragData();
  find('tab-' + old.id).dispatch('dragstart', { dataTransfer }); find('main').dispatch('drop', { dataTransfer });
  assert.deepEqual(core.snapshot().aside, active); assert.equal(core.snapshot().main.sessionId, old.workspace.sessionId);
  assert.equal(core.tabs('aside').length, 1);
});

test('Escape, dragend, outside drop and same-window drop leave state and collapsed targets unchanged', async () => {
  for (const ending of ['escape', 'dragend', 'outside', 'same-window']) {
    const { core, find, document } = await boot(); core.collapseWindow('aside'); const before = core.snapshot(), dataTransfer = dragData();
    find('main').querySelector('h1').dispatch('dragstart', { dataTransfer }); find('aside').dispatch('dragover', { dataTransfer });
    if (ending === 'escape') document.dispatch('keydown', { key: 'Escape' });
    else if (ending === 'dragend') document.dispatch('dragend');
    else if (ending === 'outside') document.dispatch('drop', { dataTransfer });
    else find('main').dispatch('drop', { dataTransfer });
    find('aside').dispatch('drop', { dataTransfer });
    assert.deepEqual(core.snapshot(), before); assert.equal(core.isCollapsed('aside'), true); assert.equal(find('aside').dataset.dropLabel, undefined);
  }
});

test('external payloads, mismatched tokens and unsupported drag modifiers never import or transfer', async () => {
  const { core, find } = await boot(); const before = core.snapshot();
  const external = { getData() { throw Error('External data must not be read'); }, dropEffect: '' };
  find('aside').dispatch('dragover', { dataTransfer: external }); assert.equal(external.dropEffect, 'none');
  assert.equal(find('aside').dispatch('drop', { dataTransfer: external }).defaultPrevented, true);
  for (const extra of [{}, { shiftKey: true }, { altKey: true }, { metaKey: true }]) {
    const dataTransfer = dragData(); find('main').querySelector('h1').dispatch('dragstart', { dataTransfer });
    if (!Object.keys(extra).length) dataTransfer.setData('application/x-tcc-workspace', 'wrong-token');
    find('aside').dispatch('drop', { dataTransfer, ...extra }); assert.deepEqual(core.snapshot(), before);
  }
  const unsupported = find('main').querySelector('h1').dispatch('dragstart', { dataTransfer: dragData(), shiftKey: true });
  assert.equal(unsupported.defaultPrevented, true);
});

test('replaced or closed source invalidates its drag token and cannot populate a destination', async () => {
  const { core, find } = await boot(); const dataTransfer = dragData();
  find('main').querySelector('h1').dispatch('dragstart', { dataTransfer }); await core.browse('tasks');
  const before = core.snapshot(); find('aside').dispatch('drop', { dataTransfer }); assert.deepEqual(core.snapshot(), before);
  core.move('main', 'right'); const tab = core.tabs('aside')[0], next = dragData();
  find('tab-' + tab.id).dispatch('dragstart', { dataTransfer: next }); core.closeWindow('aside');
  find('main').dispatch('drop', { dataTransfer: next }); assert.equal(core.snapshot().main.kind, 'home');
});

test('a read completion keeps its drag handle mounted and drops current state; cancel redraws latest state', async () => {
  for (const finish of ['drop', 'cancel']) {
    const { core, find, document } = await boot(); let resolve;
    core.shell.list = () => new Promise(r => { resolve = r; }); const pending = core.refresh();
    const handle = find('main').querySelector('h1'), dataTransfer = dragData(); handle.dispatch('dragstart', { dataTransfer });
    resolve({ status: 'failed', message: 'Result during drag' }); await pending;
    assert.equal(handle.isConnected, true); assert.equal(find('main').querySelector('h1'), handle);
    if (finish === 'drop') { find('aside').dispatch('drop', { dataTransfer }); assert.match(find('status-aside').textContent, /Result during drag/); }
    else { document.dispatch('keydown', { key: 'Escape' }); assert.match(find('status-main').textContent, /Result during drag/); }
  }
});

test('column chooser updates all same-catalog tables while preserving another catalog and selection', async () => {
  const { core, find } = await boot(); core.select('p-atlas'); core.clone('main', 'right');
  await core.browse('tasks'); const tasks = core.move('main', 'right', 'new').to; await core.browse('preservation'); core.select('p-atlas');
  const calls = { ...core.shell.calls }, state = core.snapshot();
  find('columns-main').dispatch('click'); assert.match(find('column-panel').textContent, /All Preservation Explorers/);
  const input = find('column-choice-kind'); input.checked = false; input.dispatch('change');
  for (const id of ['main', 'aside']) assert.equal(find(id).querySelector('table').querySelectorAll('col').length, 3);
  assert.equal(find(tasks).querySelector('table').querySelectorAll('col').length, 4);
  assert.deepEqual(core.shell.calls, calls); assert.deepEqual(core.snapshot(), state);
  assert.equal(find('column-choice-title').disabled, true); assert.equal(find('column-choice-kind').checked, false);
});

test('hidden sorting/search remain explicit; resetting visibility restores columns at their retained widths', async () => {
  const { core, find } = await boot(); core.present({ sort: 'kind', searchField: 'collection', filter: 'field' });
  core.resizeColumn('preservation', 'kind', 211); const before = core.rows();
  find('columns-main').dispatch('click');
  for (const key of ['kind', 'collection']) { const checkbox = find('column-choice-' + key); checkbox.checked = false; checkbox.dispatch('change'); }
  assert.match(find('status-main').textContent, /Sorted By Hidden Kind/);
  assert.match(find('field-main').textContent, /Collection \(Hidden\)/); assert.equal(find('field-main').value, 'collection');
  assert.match(find('column-panel').textContent, /This Workspace: Sorted By Hidden Kind/);
  assert.deepEqual(core.rows(), before); find('columns-reset').dispatch('click');
  assert.equal(find('main').querySelector('table').querySelectorAll('col').length, 4);
  assert.equal(core.columnWidth('preservation', 'kind'), 211); assert.doesNotMatch(find('status-main').textContent, /Sorted By Hidden/);
});

test('column chooser keyboard focus, Escape, close and outside behavior do not perform reads', async () => {
  const { core, find, document } = await boot(); const calls = { ...core.shell.calls };
  find('columns-main').dispatch('click'); assert.equal(document.activeElement.id, 'column-choice-kind');
  assert.equal(find('columns-main').getAttribute('aria-expanded'), 'true');
  document.dispatch('keydown', { key: 'Escape' }); assert.equal(find('column-panel').hidden, true); assert.equal(document.activeElement.id, 'columns-main');
  find('columns-main').dispatch('click'); find('columns-close').dispatch('click'); assert.equal(find('column-panel').hidden, true);
  find('columns-main').dispatch('click'); document.dispatch('pointerdown', { target: find('column-choice-kind') }); assert.equal(find('column-panel').hidden, false);
  document.dispatch('pointerdown', { target: find('main') }); assert.equal(find('column-panel').hidden, true); assert.deepEqual(core.shell.calls, calls);
});

test('column choices survive navigation and apply when an inactive tab is shown or a display restored', async () => {
  const { core, find } = await boot(); core.move('main', 'right'); const first = core.tabs('aside')[0].id;
  await core.browse('tasks'); core.move('main', 'right'); await core.browse('preservation');
  find('columns-main').dispatch('click'); const checkbox = find('column-choice-kind'); checkbox.checked = false; checkbox.dispatch('change');
  find('tab-' + first).dispatch('click'); assert.equal(find('aside').querySelector('table').querySelectorAll('col').length, 3);
  await core.open('preservation', 'p-atlas'); assert.equal(find('column-panel').hidden, true);
  core.navigateHistory('back'); assert.equal(find('main').querySelector('table').querySelectorAll('col').length, 3);
});

test('column panel closes safely if its owning presentation moves, condenses or closes', async () => {
  for (const action of ['move', 'condense', 'close']) {
    const { core, find, document } = await boot(); core.move('main', 'right'); find('columns-aside').dispatch('click');
    if (action === 'move') core.move('aside', 'left');
    if (action === 'condense') core.collapseWindow('aside');
    if (action === 'close') core.closeWindow('aside');
    assert.equal(find('column-panel').hidden, true); assert.equal(find('column-panel').contains(document.activeElement), false);
    assert.ok(document.activeElement?.isConnected);
  }
});
