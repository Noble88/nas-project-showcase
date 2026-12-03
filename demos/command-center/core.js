(function (root, factory) {
  const api = factory();
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.TccCore = api;
})(globalThis, function () {
  'use strict';
  const copy = value => structuredClone(value);
  const MAX_ROWS = 100, MIN_COLUMN = 64, MIN_PANE = 280, COMPACT_PANE = 120, HISTORY_LIMIT = 30, COLLAPSED_PANE = 36, NARROW_PANE = 280;
  const paneMinimum = (available, count) => available >= count * MIN_PANE ? MIN_PANE : Math.min(COMPACT_PANE, Math.floor(available / count));
  function fitPaneWidths(widths, available) {
    if (!widths.length || !Number.isFinite(available) || available < 0 || widths.some(w => !Number.isFinite(w) || w < 0)) throw Error('Invalid pane fit');
    const total = Math.floor(available), minimum = paneMinimum(total, widths.length);
    const weights = widths.some(w => w > 0) ? widths : widths.map(() => 1), fitted = Array(widths.length).fill(0);
    let pending = widths.map((_, i) => i), remaining = total;
    while (pending.length) {
      const sum = pending.reduce((n, i) => n + weights[i], 0);
      const constrained = pending.filter(i => weights[i] * remaining / sum < minimum);
      if (!constrained.length) {
        for (const i of pending) fitted[i] = weights[i] * remaining / sum;
        break;
      }
      for (const i of constrained) { fitted[i] = minimum; remaining -= minimum; }
      pending = pending.filter(i => !constrained.includes(i));
    }
    const rounded = fitted.map(Math.floor);
    const fractions = fitted.map((value, i) => ({ i, value: value - rounded[i] })).sort((a, b) => b.value - a.value || a.i - b.i);
    const spare = total - rounded.reduce((sum, width) => sum + width, 0);
    for (let n = 0; n < spare; n++) rounded[fractions[n].i]++;
    return rounded;
  }
  function transferIntent(input, direction) {
    // Resolve destination mode; the access point selects clone when Ctrl is held.
    if (!['left', 'right'].includes(direction) || input.metaKey) return null;
    const keyboard = input.key !== undefined;
    if (keyboard ? !['Enter', ' '].includes(input.key) : ![0, 2].includes(input.button)) return null;
    if (!keyboard && input.altKey) return null;
    if (input.shiftKey) return direction === 'right' ? 'new' : null;
    return (keyboard ? input.altKey : input.button === 2) ? 'farthest' : 'adjacent';
  }

  const EVENT_LIMIT = 200;
  class EventJournal {
    #events = [];
    #sequence = 0;
    #listeners = new Set();
    constructor(clock = () => new Date().toISOString(), limit = EVENT_LIMIT) {
      if (!Number.isInteger(limit) || limit < 1) throw Error('Invalid event retention');
      this.clock = clock; this.limit = limit;
    }
    subscribe(listener) { this.#listeners.add(listener); return () => this.#listeners.delete(listener); }
    append(input) {
      if (typeof input.scopeId !== 'string' || !input.scopeId || typeof input.type !== 'string') throw Error('Event scope and type required');
      const sequence = ++this.#sequence;
      const text = value => typeof value === 'string' ? value.slice(0, 1200) : '';
      const event = Object.freeze({
        id: 'event-' + sequence, sequence, receivedAt: this.clock(),
        scopeId: input.scopeId, sessionId: text(input.sessionId), requestId: Number.isSafeInteger(input.requestId) ? input.requestId : null,
        type: text(input.type), source: text(input.source), status: text(input.status), message: text(input.message),
        observedAt: text(input.observedAt), freshness: text(input.freshness), partial: input.partial === true, retained: input.retained === true
      });
      this.#events.push(event);
      if (this.#events.length > this.limit) this.#events.splice(0, this.#events.length - this.limit);
      for (const listener of this.#listeners) listener();
      return copy(event);
    }
    read(scopeId = null) { return copy(this.#events.filter(event => scopeId === null || event.scopeId === scopeId)); }
    info() { return { retained: this.#events.length, dropped: this.#sequence - this.#events.length, limit: this.limit, revision: this.#sequence }; }
  }

  class WorkspaceCore {
    constructor(shell, clock = () => new Date().toISOString()) {
      this.shell = shell; this.clock = clock; this.listeners = new Set();
      this.serial = 0; this.requestSerial = 0; this.paneSerial = 1;
      this.order = ['main', 'aside'];
      this.state = { main: { status: 'empty' }, aside: { status: 'empty' } };
      this.windows = { aside: { tabs: [], active: null } }; this.tabSerial = 0;
      this.history = { back: [], forward: [] };
      this.journal = new EventJournal(this.clock); this.journal.subscribe(() => this.emit());
      this.layout = { panes: { main: 560, aside: 360 }, columns: {}, folds: {} };
      this.explorerViews = new Map(); // Shared presentation per catalog, independent of any pane/session.
      this.catalogs = copy(shell.describe());
      if (!Array.isArray(this.catalogs) || !this.catalogs.length) throw Error('Catalogs required');
      const ids = new Set();
      for (const c of this.catalogs) {
        if (!c.id || ids.has(c.id) || !Array.isArray(c.columns) || !c.columns.length) throw Error('Invalid catalog descriptor');
        ids.add(c.id);
        if (c.columns.some(x => typeof x.key !== 'string' || !x.key || typeof x.label !== 'string' || (x.required !== undefined && typeof x.required !== 'boolean')) ||
          new Set(c.columns.map(x => x.key)).size !== c.columns.length) throw Error('Invalid column');
      }
    }
    describe() { return copy(this.catalogs); }
    snapshot() { return copy(this.state); }
    paneIds() { return [...this.order]; }
    subscribe(listener) { this.listeners.add(listener); listener(this.snapshot()); return () => this.listeners.delete(listener); }
    emit() { for (const listener of this.listeners) listener(this.snapshot()); }
    pane(target) { if (!this.order.includes(target)) throw Error('Unknown target pane'); return this.state[target]; }
    tabs(target) {
      this.pane(target);
      return target === 'main' ? [] : copy(this.windows[target].tabs.map(t => ({
        id: t.id, active: t.id === this.windows[target].active, workspace: t.workspace
      })));
    }
    syncWindow(target) {
      const w = this.windows[target];
      this.state[target] = w.tabs.find(t => t.id === w.active)?.workspace || { status: 'empty' };
    }
    install(target, workspace) {
      if (target === 'main') { this.state.main = workspace; return; }
      const w = this.windows[target], tab = w.tabs.find(t => t.id === w.active);
      if (tab) tab.workspace = workspace;
      else { const id = 'tab-' + (++this.tabSerial); w.tabs.unshift({ id, workspace }); w.active = id; }
      this.syncWindow(target);
    }
    locate(sessionId, requestId) {
      const matches = p => p.sessionId === sessionId && p.requestId === requestId;
      if (matches(this.state.main)) return { target: 'main', workspace: this.state.main };
      for (const target of this.order.slice(1)) {
        const tab = this.windows[target].tabs.find(t => matches(t.workspace));
        if (tab) return { target, tab, workspace: tab.workspace };
      }
      return null;
    }
    rememberViewport(sessionId, position) {
      if (!Number.isFinite(position.top) || !Number.isFinite(position.left)) return;
      const p = [this.state.main, ...Object.values(this.windows).flatMap(w => w.tabs.map(t => t.workspace))].find(w => w.sessionId === sessionId);
      if (p) p.viewport = { top: Math.max(0, position.top), left: Math.max(0, position.left) };
    }
    activateTab(target, tabId) {
      this.pane(target); const w = this.windows[target];
      if (!w?.tabs.some(t => t.id === tabId)) throw Error('Unknown tab');
      w.active = tabId; this.syncWindow(target); this.emit();
    }
    reorderTab(target, tabId, beforeTabId = null, { sessionId = null } = {}) {
      if (target === 'main' || !this.order.includes(target)) return false;
      const w = this.windows[target], tab = w?.tabs.find(t => t.id === tabId);
      if (!tab || this.isCollapsed(target) || (sessionId !== null && tab.workspace.sessionId !== sessionId) ||
        (beforeTabId !== null && !w.tabs.some(t => t.id === beforeTabId))) return false;
      if (beforeTabId === tabId) return false;
      const ordered = w.tabs.filter(t => t.id !== tabId);
      const index = beforeTabId === null ? ordered.length : ordered.findIndex(t => t.id === beforeTabId);
      ordered.splice(index, 0, tab);
      if (ordered.every((t, i) => t === w.tabs[i])) return false;
      // Reorder the existing objects only: active selection and pending reads retain their identities.
      w.tabs = ordered; this.emit(); return true;
    }
    removeTab(target, tabId) {
      const w = this.windows[target], index = w?.tabs.findIndex(t => t.id === tabId);
      if (index === undefined || index < 0) throw Error('Unknown tab');
      const [tab] = w.tabs.splice(index, 1);
      if (w.active === tabId) w.active = w.tabs[Math.min(index, w.tabs.length - 1)]?.id || null;
      this.syncWindow(target); return tab;
    }
    closeTab(target, tabId) { this.pane(target); this.removeTab(target, tabId); this.emit(); }
    closeWindow(target) {
      this.pane(target); if (target === 'main') throw Error('Main cannot close');
      this.order.splice(this.order.indexOf(target), 1);
      delete this.windows[target]; delete this.state[target]; delete this.layout.panes[target]; delete this.layout.folds[target]; this.emit();
    }
    displaySnapshot(workspace) {
      const p = copy(workspace); delete p.sessionId; delete p.requestId;
      if (p.kind !== 'home' && p.status !== 'empty') {
        p.historical = true;
        if (this.hasData(p)) p.freshness = 'stale';
        if (p.status === 'loading') {
          p.status = 'unknown'; p.message = 'The earlier read was not completed in this saved view. Refresh explicitly.';
        }
      }
      return p;
    }
    rememberMain() {
      if (this.state.main.status !== 'empty') this.history.back.push(this.displaySnapshot(this.state.main));
      this.history.back = this.history.back.slice(-HISTORY_LIMIT); this.history.forward = [];
    }
    historyState() { return { back: this.history.back.length, forward: this.history.forward.length, limit: HISTORY_LIMIT }; }
    navigateHistory(direction) {
      if (!['back', 'forward'].includes(direction)) throw Error('Invalid history direction');
      const from = this.history[direction]; if (!from.length) return false;
      const to = this.history[direction === 'back' ? 'forward' : 'back'];
      to.push(this.displaySnapshot(this.state.main)); if (to.length > HISTORY_LIMIT) to.shift();
      this.state.main = { ...copy(from.pop()), sessionId: 'workspace-' + (++this.serial) };
      this.emit(); return true;
    }
    catalog(id) { const c = this.catalogs.find(x => x.id === id); if (!c) throw Error('Unknown catalog'); return c; }
    hasData(p) { return (p.kind === 'explorer' && Array.isArray(p.rows)) || (p.kind === 'record' && !!p.record); }
    recordReadEvent(workspace, type) {
      const source = this.catalog(workspace.catalogId).title + (workspace.resourceId ? ' / ' + workspace.resourceId : ' / Catalog');
      this.journal.append({
        scopeId: workspace.logScopeId, sessionId: workspace.sessionId, requestId: workspace.requestId,
        type, source, status: workspace.status, message: workspace.message,
        observedAt: workspace.observedAt, freshness: workspace.freshness,
        partial: workspace.complete === false && Array.isArray(workspace.rows), retained: workspace.retained
      });
    }
    async request(target, context, run, retain = false) {
      const previous = this.pane(target);
      const same = retain && previous.kind === context.kind && previous.catalogId === context.catalogId && previous.resourceId === context.resourceId;
      const sessionId = same ? previous.sessionId : 'workspace-' + (++this.serial);
      const requestId = ++this.requestSerial;
      const logScopeId = same ? previous.logScopeId || sessionId : sessionId;
      const prior = same && this.hasData(previous) ? copy(previous) : {};
      if (!same && target === 'main') this.rememberMain();
      this.install(target, { ...prior, ...context, sessionId, requestId, logScopeId, historical: false, status: 'loading', message: 'Waiting for the fictional provider…', retained: this.hasData(prior) });
      this.recordReadEvent(this.pane(target), 'read-started');
      let result;
      try {
        result = await run();
        if (!result || !['ready', 'unavailable', 'unknown', 'failed'].includes(result.status)) throw Error('Invalid provider result');
        if (result.status === 'ready') {
          if (context.kind === 'explorer') this.validateRows(result.rows);
          else if (!result.record || result.record.id !== context.resourceId || typeof result.record.title !== 'string' || typeof result.record.body !== 'string') throw Error('Invalid record response');
          if (typeof result.observedAt !== 'string' || !Number.isFinite(Date.parse(result.observedAt))) throw Error('Observation context missing');
          if (!['current', 'stale'].includes(result.freshness)) throw Error('Invalid freshness context');
          if (context.kind === 'explorer' && typeof result.complete !== 'boolean') throw Error('Completeness missing');
        }
      } catch (_) { result = { status: 'failed', message: 'This read did not complete. Refresh explicitly to try again.' }; }
      // Session identity follows a transfer; a newer request or abandoned session wins.
      const destination = this.locate(sessionId, requestId);
      if (!destination) {
        this.recordReadEvent({ ...context, sessionId, requestId, logScopeId, status: 'ignored',
          message: 'Late reply discarded for an abandoned or superseded view. This does not confirm cancellation.' }, 'read-discarded');
        return { presentation: 'ignored', reason: 'Newer navigation owns this pane' };
      }
      const current = destination.workspace;
      let payload;
      if (result.status === 'ready') {
        payload = { observedAt: result.observedAt, freshness: result.freshness, complete: result.complete === true,
          ...(context.kind === 'explorer' ? { rows: copy(result.rows) } : { record: copy(result.record) }) };
      } else {
        payload = result.status !== 'unavailable' && this.hasData(current)
          ? { ...(current.rows ? { rows: current.rows } : { record: current.record }), observedAt: current.observedAt, freshness: 'stale', complete: current.complete, retained: true } : {};
        payload.message = typeof result.message === 'string' ? result.message : 'No result could be confirmed.';
      }
      const explorer = context.kind === 'explorer';
      const updated = { ...context, ...payload, sessionId, requestId, logScopeId, viewport: current.viewport, status: result.status, receivedAt: this.clock(),
        selected: explorer && payload.rows?.some(r => r.id === current.selected) ? current.selected : null,
        sort: explorer ? (current.sort || this.catalog(context.catalogId).columns[0].key) : null,
        descending: current.descending || false, filter: current.filter || '', searchField: current.searchField || 'title' };
      if (destination.tab) { destination.tab.workspace = updated; this.syncWindow(destination.target); }
      else this.state.main = updated;
      this.recordReadEvent(updated, 'read-result'); return { presentation: 'applied', status: result.status };
    }
    validateRows(rows) {
      if (!Array.isArray(rows) || rows.length > MAX_ROWS) throw Error('Unbounded catalog result');
      const ids = new Set();
      for (const r of rows) {
        if (typeof r.id !== 'string' || !r.id || ids.has(r.id) || typeof r.title !== 'string') throw Error('Invalid record identity');
        if (Object.values(r).some(v => typeof v !== 'string')) throw Error('Only text projections supported');
        ids.add(r.id);
      }
    }
    browse(catalogId, target = 'main') {
      this.catalog(catalogId);
      return this.request(target, { kind: 'explorer', catalogId }, () => this.shell.list({ catalogId, limit: MAX_ROWS }));
    }
    open(catalogId, resourceId, target = 'main') {
      this.catalog(catalogId);
      if (typeof resourceId !== 'string' || !resourceId) throw Error('Resource identity required');
      return this.request(target, { kind: 'record', catalogId, resourceId }, () => this.shell.read({ catalogId, resourceId }));
    }
    select(resourceId, target = 'main') {
      const p = this.pane(target);
      if (p.kind !== 'explorer' || !p.rows?.some(r => r.id === resourceId)) throw Error('Selection outside loaded result');
      if (p.selected === resourceId) return;
      p.selected = resourceId; this.emit();
    }
    present({ sort, filter, searchField, descending } = {}, target = 'main') {
      const p = this.pane(target);
      if (p.kind !== 'explorer' || !p.rows) return;
      const keys = this.catalog(p.catalogId).columns.map(c => c.key);
      if (sort !== undefined) { if (!keys.includes(sort)) throw Error('Unsupported sort'); p.sort = sort; }
      if (searchField !== undefined) { if (!keys.includes(searchField)) throw Error('Unsupported search attribute'); p.searchField = searchField; }
      if (descending !== undefined) p.descending = !!descending;
      if (filter !== undefined) p.filter = String(filter).slice(0, 160);
      if (p.selected && !this.rows(target).some(r => r.id === p.selected)) p.selected = null;
      this.emit();
    }
    rows(target = 'main') {
      const p = this.pane(target);
      if (p.kind !== 'explorer' || !p.rows) return [];
      const query = p.filter.toLocaleLowerCase();
      return copy(p.rows.filter(r => String(r[p.searchField] || '').toLocaleLowerCase().includes(query))
        .sort((a, b) => ((String(a[p.sort] || '').localeCompare(String(b[p.sort] || '')) || a.id.localeCompare(b.id)) * (p.descending ? -1 : 1))));
    }
    openSelected(target = 'main', from = target) {
      const p = this.pane(from);
      if (!p.selected) return Promise.resolve({ presentation: 'ignored', reason: 'Select a record first' });
      return this.open(p.catalogId, p.selected, target);
    }
    refresh(target = 'main') {
      const p = this.pane(target);
      if (p.kind === 'explorer') return this.request(target, { kind: p.kind, catalogId: p.catalogId }, () => this.shell.list({ catalogId: p.catalogId, limit: MAX_ROWS }), true);
      if (p.kind === 'record') return this.request(target, { kind: p.kind, catalogId: p.catalogId, resourceId: p.resourceId }, () => this.shell.read({ catalogId: p.catalogId, resourceId: p.resourceId }), true);
      return Promise.resolve();
    }
    home() {
      if (this.state.main.kind === 'home') return;
      this.rememberMain(); this.state.main = this.homeState(); this.emit();
    }
    homeState() { return { kind: 'home', status: 'ready', sessionId: 'workspace-' + (++this.serial) }; }
    close(target = 'main') {
      const p = this.pane(target);
      if (target === 'main' && p.catalogId) return this.browse(p.catalogId, target);
      if (target === 'main') this.home();
      else if (this.windows[target].active) this.closeTab(target, this.windows[target].active);
      return Promise.resolve();
    }
    addPane() {
      const id = 'aside-' + (++this.paneSerial);
      this.order.push(id); this.state[id] = { status: 'empty' }; this.windows[id] = { tabs: [], active: null };
      this.layout.panes[id] = 360; return id;
    }
    moveDestination(source, direction, mode = 'adjacent') {
      this.pane(source);
      if (!['left', 'right'].includes(direction) || !['adjacent', 'farthest', 'new'].includes(mode) || (mode === 'new' && direction !== 'right')) throw Error('Invalid transfer direction');
      if (this.isCollapsed(source)) return null;
      if (mode === 'new') return 'new';
      const index = this.order.indexOf(source);
      const candidates = (direction === 'right' ? this.order.slice(index + 1) : this.order.slice(0, index).reverse())
        .filter(id => !this.isCollapsed(id));
      return (mode === 'farthest' ? candidates.at(-1) : candidates[0]) || (direction === 'right' ? 'new' : null);
    }
    move(source, direction, mode = 'adjacent') {
      const workspace = this.pane(source);
      if (workspace.status === 'empty' || workspace.kind === 'home') return { moved: false };
      let destination = this.moveDestination(source, direction, mode);
      if (!destination) return { moved: false, reason: 'No expanded destination in this direction' };
      if (destination === 'new') destination = this.addPane();
      return this.transferTo(source, destination);
    }
    clone(source, direction, mode = 'adjacent') {
      const original = this.pane(source);
      if (original.status === 'empty' || original.kind === 'home') return { copied: false };
      let destination = this.moveDestination(source, direction, mode);
      if (!destination) return { copied: false, reason: 'No expanded destination in this direction' };
      if (destination === 'new') destination = this.addPane();
      return this.transferTo(source, destination, { clone: true });
    }
    transferSubject(source, tabId = null) {
      if (!this.order.includes(source)) return null;
      if (source === 'main') return tabId === null ? { workspace: this.state.main, tab: null } : null;
      const w = this.windows[source], tab = w.tabs.find(t => t.id === (tabId ?? w.active));
      return tab ? { workspace: tab.workspace, tab } : null;
    }
    canTransferTo(source, destination, { tabId = null, sessionId = null, reveal = false } = {}) {
      const subject = this.transferSubject(source, tabId), p = subject?.workspace;
      return !!p && p.kind !== 'home' && p.status !== 'empty' && source !== destination &&
        this.order.includes(destination) && !this.isCollapsed(source) &&
        (sessionId === null || sessionId === p.sessionId) &&
        (!this.isCollapsed(destination) || reveal === true);
    }
    copiedDisplay(original) {
      // Clone only a display snapshot, never a live invocation or editing ownership.
      const workspace = this.displaySnapshot(original);
      workspace.sessionId = 'workspace-' + (++this.serial);
      workspace.logScopeId = workspace.sessionId;
      workspace.historical = false; workspace.copied = true;
      if (original.status === 'loading') workspace.message = 'The copied display contains an unfinished read. Refresh explicitly; the original read still belongs to its source.';
      return workspace;
    }
    transferTo(source, destination, { tabId = null, sessionId = null, clone = false, reveal = false } = {}) {
      if (typeof clone !== 'boolean' || typeof reveal !== 'boolean') throw Error('Invalid transfer options');
      if (!this.canTransferTo(source, destination, { tabId, sessionId, reveal })) {
        return { moved: false, copied: false, reason: 'No valid destination or the source workspace changed' };
      }
      const subject = this.transferSubject(source, tabId), original = subject.workspace;
      const workspace = clone ? this.copiedDisplay(original) : original;
      let tab;
      if (!clone) {
        if (source === 'main') { this.state.main = this.homeState(); this.history.forward = []; }
        else tab = this.removeTab(source, subject.tab.id);
      }
      if (destination === 'main') { this.rememberMain(); this.state.main = workspace; }
      else {
        tab = tab || { id: 'tab-' + (++this.tabSerial), workspace };
        const w = this.windows[destination]; w.tabs.unshift(tab); w.active = tab.id; this.syncWindow(destination);
      }
      if (reveal) this.reopenWindow(destination, 'narrow', false);
      this.emit();
      return { moved: !clone, copied: clone, sessionId: workspace.sessionId, sourceSessionId: original.sessionId, from: source, to: destination, swapped: false };
    }
    columnKey(catalogId, key) {
      const column = this.catalog(catalogId).columns.find(c => c.key === key);
      if (!column) throw Error('Unknown column');
      return column.layoutKey || catalogId + '.' + key;
    }
    columnWidth(catalogId, key) {
      const id = this.columnKey(catalogId, key);
      return this.layout.columns[id] || (key === 'title' ? 240 : key === 'kind' ? 150 : 140);
    }
    columnChoices(catalogId) {
      const hidden = this.explorerViews.get(catalogId) || [];
      return copy(this.catalog(catalogId).columns.map(column => ({ ...column, visible: !hidden.includes(column.key) })));
    }
    visibleColumns(catalogId) { return this.columnChoices(catalogId).filter(column => column.visible); }
    setColumnVisible(catalogId, key, visible) {
      const choices = this.columnChoices(catalogId), column = choices.find(c => c.key === key);
      if (!column || typeof visible !== 'boolean') throw Error('Unsupported column choice');
      if (!visible && column.required) throw Error('Required column must stay visible');
      if (column.visible === visible) return false;
      if (!visible && choices.filter(c => c.visible).length === 1) throw Error('At least one column must stay visible');
      this.explorerViews.set(catalogId, choices.filter(c => c.key === key ? !visible : !c.visible).map(c => c.key));
      this.emit(); return true;
    }
    resetColumns(catalogId) {
      this.catalog(catalogId);
      if (!this.explorerViews.delete(catalogId)) return false;
      this.emit(); return true;
    }
    resizeColumn(catalogId, key, width) {
      if (!Number.isFinite(width)) throw Error('Invalid width');
      this.layout.columns[this.columnKey(catalogId, key)] = Math.max(MIN_COLUMN, Math.min(720, Math.round(width)));
      this.emit();
    }
    paneWidth(id) { this.pane(id); return this.layout.panes[id]; }
    isCollapsed(id) { this.pane(id); return this.layout.folds[id]?.collapsed === true; }
    collapseWindow(id) {
      this.pane(id);
      if (this.isCollapsed(id)) return false;
      const previous = this.layout.folds[id];
      this.layout.folds[id] = { collapsed: true,
        rememberedWidth: previous?.rememberedWidth ?? this.paneWidth(id) };
      this.fitPanes(this.layout.available ?? this.order.reduce((n, key) => n + this.paneWidth(key), 0), false);
      this.emit(); return true;
    }
    canRestoreWidth(id) {
      this.pane(id); const fold = this.layout.folds[id];
      return !this.isCollapsed(id) && Number.isFinite(fold?.rememberedWidth) &&
        (fold.narrow === true || this.paneWidth(id) !== fold.rememberedWidth);
    }
    restoreWindowWidth(id) {
      if (!this.canRestoreWidth(id)) return false;
      const fold = this.layout.folds[id]; fold.narrow = false; fold.widthLimit = fold.rememberedWidth;
      this.fitPanes(this.layout.available, false, { id, width: fold.rememberedWidth });
      this.emit(); return true;
    }
    reopenWindow(id, mode = 'remembered', notify = true) {
      this.pane(id);
      if (!['remembered', 'narrow'].includes(mode)) throw Error('Invalid reopen mode');
      if (!this.isCollapsed(id)) return false;
      const fold = this.layout.folds[id]; fold.collapsed = false; fold.narrow = mode === 'narrow';
      const desired = mode === 'narrow' ? NARROW_PANE : fold.rememberedWidth;
      fold.widthLimit = desired;
      this.fitPanes(this.layout.available ?? this.order.reduce((n, key) => n + this.paneWidth(key), 0), false, { id, width: desired });
      if (notify) this.emit();
      return true;
    }
    fitPanes(available, notify = true, preferred = null) {
      if (!Number.isFinite(available) || available < 0) throw Error('Invalid pane fit');
      const total = Math.floor(available), collapsed = this.order.filter(id => this.isCollapsed(id));
      const expanded = this.order.filter(id => !this.isCollapsed(id));
      const strip = Math.min(COLLAPSED_PANE, Math.floor(total / this.order.length));
      const budget = total - strip * collapsed.length, widths = {};
      for (const id of collapsed) widths[id] = strip;
      const allocate = (ids, room) => {
        let pending = [...ids], remaining = room;
        while (pending.length) {
          const fitted = fitPaneWidths(pending.map(id => this.paneWidth(id)), remaining);
          const limit = id => this.layout.folds[id]?.widthLimit;
          const capped = pending.filter((id, i) => Number.isFinite(limit(id)) && fitted[i] > limit(id));
          if (!capped.length) { pending.forEach((id, i) => { widths[id] = fitted[i]; }); break; }
          for (const id of capped) { widths[id] = limit(id); remaining -= limit(id); }
          pending = pending.filter(id => !capped.includes(id));
        }
      };
      if (expanded.length === 1 && Number.isFinite(this.layout.folds[expanded[0]]?.widthLimit)) {
        const id = expanded[0], fold = this.layout.folds[id];
        // A deliberately reopened lone window need not consume the empty rail.
        widths[id] = Math.min(budget, fold.widthLimit);
      } else if (preferred && expanded.includes(preferred.id) && expanded.length > 1) {
        const minimum = paneMinimum(budget, expanded.length);
        const chosen = Math.max(minimum, Math.min(budget - minimum * (expanded.length - 1), Math.round(preferred.width)));
        widths[preferred.id] = chosen;
        allocate(expanded.filter(id => id !== preferred.id), budget - chosen);
      } else if (expanded.length) {
        allocate(expanded, budget);
      }
      // Preserve the pre-fit preference, separately from the currently allocated width.
      if (this.layout.available !== undefined) {
        for (const id of expanded) if (widths[id] !== this.paneWidth(id) && this.paneWidth(id) > 0 && !Number.isFinite(this.layout.folds[id]?.rememberedWidth)) {
          this.layout.folds[id] = { ...this.layout.folds[id], collapsed: false, rememberedWidth: this.paneWidth(id) };
        }
      }
      // With every window condensed, the unused rail remains empty.
      this.layout.available = total;
      const changed = this.order.some(id => this.layout.panes[id] !== widths[id]);
      this.order.forEach(id => { this.layout.panes[id] = widths[id]; });
      if (changed && notify) this.emit();
      return changed;
    }
    resizePair(left, right, leftWidth, rightWidth) {
      this.pane(left); this.pane(right);
      if (this.order.indexOf(right) !== this.order.indexOf(left) + 1) throw Error('Adjacent panes required');
      if (![leftWidth, rightWidth, leftWidth + rightWidth].every(Number.isFinite)) throw Error('Invalid widths');
      if (this.isCollapsed(left) || this.isCollapsed(right)) throw Error('Expand adjacent windows before resizing');
      const expanded = this.order.filter(id => !this.isCollapsed(id));
      const budget = expanded.reduce((sum, id) => sum + this.paneWidth(id), 0);
      const minimum = this.layout.available === undefined ? MIN_PANE : paneMinimum(budget, expanded.length);
      const total = Math.max(minimum * 2, Math.round(leftWidth + rightWidth));
      const width = Math.max(minimum, Math.min(total - minimum, Math.round(leftWidth)));
      this.layout.panes[left] = width; this.layout.panes[right] = total - width;
      // A deliberate divider adjustment replaces both adjacent width preferences.
      for (const id of [left, right]) {
        const hadLimit = Number.isFinite(this.layout.folds[id]?.widthLimit);
        this.layout.folds[id] = { collapsed: false, ...(hadLimit ? { widthLimit: this.paneWidth(id) } : {}) };
      }
      this.emit();
    }
  }
  return { WorkspaceCore, EventJournal, EVENT_LIMIT, MAX_ROWS, MIN_COLUMN, MIN_PANE, COMPACT_PANE, HISTORY_LIMIT, COLLAPSED_PANE, NARROW_PANE, transferIntent, fitPaneWidths };
});
