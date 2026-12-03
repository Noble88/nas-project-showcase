(function () {
  'use strict';
  const shell = new TccFixtures.FixtureShell();
  const core = new TccCore.WorkspaceCore(shell);
  const catalogs = core.describe();
  const rail = document.getElementById('pane-rail');
  const frames = new Map(), rendered = new Map(), scrollPositions = new Map();
  const dragType = 'application/x-tcc-workspace';
  let workspaceDrag = null, dragSerial = 0;
  const tooltip = document.getElementById('tooltip');
  const columnPanel = document.getElementById('column-panel');
  let columnMenu = null;
  const el = (tag, className, text) => {
    const n = document.createElement(tag);
    if (className) n.className = className;
    if (text !== undefined) n.textContent = text;
    return n;
  };
  function help(node, text) { node.dataset.help = text.split(' · ').join('\n'); return node; }
  function icon(symbol, label, action, id) {
    const b = el('button', 'icon-button', symbol);
    b.type = 'button'; b.setAttribute('aria-label', label); help(b, label);
    if (id) b.id = id;
    b.addEventListener('click', action);
    return b;
  }
  function divider() { return el('span', 'divider'); }
  function clearDropTargets() {
    for (const frame of frames.values()) {
      frame.classList.toggle('drop-target', false); delete frame.dataset.dropLabel;
      for (const entry of frame.querySelectorAll('.tab-entry')) {
        entry.classList.toggle('tab-drop-before', false); entry.classList.toggle('tab-drop-after', false);
      }
    }
  }
  function cancelWorkspaceDrag(notify = true) {
    const wasDragging = !!workspaceDrag; workspaceDrag = null; clearDropTargets();
    if (wasDragging && notify) core.emit();
  }
  function draggableWorkspace(node, source, workspace, tabId = null) {
    if (workspace.kind === 'home' || workspace.status === 'empty') return;
    node.draggable = true; node.classList.add('workspace-drag-handle');
    help(node, (node.dataset.help || workspaceName(workspace)) +
      (tabId ? ' · Drag Within This Tab Strip: Reorder · Alt+Shift+Left/Right: Reorder One Position · Ctrl Within This Strip: No Action' : '') +
      ' · Drag To Another Window: Move · Ctrl+Drop To Another Window: Copy Display · Drop On A Collapsed Window: Open Narrowly · Escape: Cancel Drag');
    node.addEventListener('dragstart', event => {
      cancelWorkspaceDrag(false); showHelp(null);
      if (!event.dataTransfer || event.shiftKey || event.altKey || event.metaKey || !core.paneIds().includes(source) || core.isCollapsed(source)) { event.preventDefault(); return; }
      workspaceDrag = { source, tabId, sessionId: workspace.sessionId, token: 'tcc-drag-' + (++dragSerial) };
      try {
        event.dataTransfer.effectAllowed = 'copyMove';
        event.dataTransfer.setData(dragType, workspaceDrag.token);
      } catch (_) { cancelWorkspaceDrag(); event.preventDefault(); }
    });
    node.addEventListener('dragend', cancelWorkspaceDrag);
  }
  function canDropWorkspace(target, event) {
    return !!workspaceDrag && !!event.dataTransfer && !event.shiftKey && !event.altKey && !event.metaKey &&
      core.canTransferTo(workspaceDrag.source, target, { ...workspaceDrag, reveal: true });
  }
  function reorderDestination(frame, target, event) {
    if (!workspaceDrag?.tabId || workspaceDrag.source !== target || !event.dataTransfer ||
      event.ctrlKey || event.shiftKey || event.altKey || event.metaKey || core.isCollapsed(target)) return null;
    const subject = core.transferSubject(target, workspaceDrag.tabId);
    if (subject?.workspace.sessionId !== workspaceDrag.sessionId) return null;
    const strip = event.target.closest('.tab-strip');
    if (!strip || !frame.contains(strip)) return null;
    const tabs = core.tabs(target), entry = event.target.closest('.tab-entry');
    if (!entry) return { before: null, marker: strip.querySelectorAll('.tab-entry')[tabs.length - 1], after: true };
    const index = tabs.findIndex(t => t.id === entry.dataset.tabId);
    if (index < 0 || !Number.isFinite(event.clientX)) return null;
    const rect = entry.getBoundingClientRect(), after = event.clientX >= rect.left + rect.width / 2;
    return { before: after ? tabs[index + 1]?.id || null : tabs[index].id, marker: entry, after };
  }
  function focusTab(tabId) {
    const node = document.getElementById('tab-' + tabId);
    node?.focus({ preventScroll: true }); node?.scrollIntoView({ block: 'nearest', inline: 'nearest' });
  }
  function dropTarget(frame, target) {
    frame.addEventListener('dragover', event => {
      // External files/links are never interpreted or opened by this viewer.
      event.preventDefault(); clearDropTargets();
      const order = reorderDestination(frame, target, event);
      if (order) {
        event.dataTransfer.dropEffect = 'move'; order.marker?.classList.add(order.after ? 'tab-drop-after' : 'tab-drop-before'); return;
      }
      if (!canDropWorkspace(target, event)) { if (event.dataTransfer) event.dataTransfer.dropEffect = 'none'; return; }
      event.dataTransfer.dropEffect = event.ctrlKey ? 'copy' : 'move';
      frame.classList.add('drop-target');
      frame.dataset.dropLabel = (event.ctrlKey ? 'Copy Here' : 'Move Here') + (core.isCollapsed(target) ? ' · Open Narrowly' : '');
    });
    frame.addEventListener('dragleave', event => {
      if (!frame.contains(event.relatedTarget)) clearDropTargets();
    });
    frame.addEventListener('drop', event => {
      event.preventDefault(); event.stopPropagation();
      let valid = false;
      const order = reorderDestination(frame, target, event);
      try { valid = (order || canDropWorkspace(target, event)) && event.dataTransfer.getData(dragType) === workspaceDrag.token; } catch (_) { /* Unsupported payload access cancels this local drag. */ }
      const pending = workspaceDrag; cancelWorkspaceDrag(false);
      if (!valid) { if (pending) core.emit(); return; }
      if (order) {
        const changed = core.reorderTab(target, pending.tabId, order.before, { sessionId: pending.sessionId });
        if (!changed) core.emit();
        focusTab(pending.tabId); return;
      }
      const result = core.transferTo(pending.source, target, { tabId: pending.tabId, sessionId: pending.sessionId, clone: event.ctrlKey === true, reveal: true });
      if (result.moved || result.copied) focusWindow(result.to);
    });
  }
  function drag(handle, start, change) {
    handle.addEventListener('pointerdown', event => {
      if (event.button !== 0) return;
      event.preventDefault(); event.stopPropagation();
      const initial = start(); if (initial === null) return; const x = event.clientX;
      handle.setPointerCapture(event.pointerId);
      const move = next => change(initial, next.clientX - x);
      const end = () => {
        handle.removeEventListener('pointermove', move);
        handle.removeEventListener('pointerup', end);
        handle.removeEventListener('pointercancel', end);
      };
      handle.addEventListener('pointermove', move); handle.addEventListener('pointerup', end); handle.addEventListener('pointercancel', end);
    });
    handle.addEventListener('keydown', event => {
      if (!['ArrowLeft', 'ArrowRight'].includes(event.key)) return;
      event.preventDefault();
      const initial = start(); if (initial !== null) change(initial, (event.key === 'ArrowRight' ? 1 : -1) * (event.shiftKey ? 40 : 10));
    });
  }
  let frameOrder = '';
  function ensureFrames() {
    const ids = core.paneIds();
    const nextOrder = ids.map(id => id + ':' + core.isCollapsed(id)).join('|');
    if (frameOrder === nextOrder) return;
    for (const [id, host] of frames) {
      if (!ids.includes(id)) { host.remove(); frames.delete(id); rendered.delete(id); }
    }
    rail.querySelectorAll('.pane-divider').forEach(node => node.remove());
    ids.forEach((id, index) => {
      if (index > 0) {
        const left = ids[index - 1], handle = el('div', 'pane-divider');
        handle.tabIndex = 0; handle.setAttribute('role', 'separator'); handle.setAttribute('aria-orientation', 'vertical');
        handle.setAttribute('aria-label', 'Resize Adjacent Workspaces');
        const blocked = core.isCollapsed(left) || core.isCollapsed(id);
        handle.setAttribute('aria-disabled', String(blocked)); handle.tabIndex = blocked ? -1 : 0;
        help(handle, blocked ? 'Expand Adjacent Work Windows To Resize' : 'Drag To Resize Adjacent Workspaces · Arrow Keys Adjust Width');
        drag(handle, () => core.isCollapsed(left) || core.isCollapsed(id) ? null : [core.paneWidth(left), core.paneWidth(id)], (initial, delta) => core.resizePair(left, id, initial[0] + delta, initial[1] - delta));
        rail.append(handle);
      }
      if (!frames.has(id)) {
        const frame = el(id === 'main' ? 'main' : 'section', 'workspace');
        frame.id = id; frames.set(id, frame); dropTarget(frame, id);
      }
      const frame = frames.get(id);
      frame.setAttribute('aria-label', id === 'main' ? 'Main Workspace' : 'Additional Work Window ' + index);
      rail.append(frame);
    });
    frameOrder = nextOrder;
  }
  function applyWidths() {
    const style = getComputedStyle(rail);
    const available = Math.max(0, rail.clientWidth - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0) - 9 * (core.paneIds().length - 1));
    core.fitPanes(available, false);
    for (const id of core.paneIds()) {
      const host = frames.get(id); host.style.width = core.paneWidth(id) + 'px';
      const table = host.querySelector('table');
      if (!table) continue;
      let total = 0;
      for (const col of table.querySelectorAll('col')) {
        const width = core.columnWidth(table.dataset.catalog, col.dataset.key);
        col.style.width = width + 'px'; total += width;
      }
      table.style.width = total + 'px';
    }
  }
  function focusWindow(target) {
    const frame = frames.get(target); if (!frame) return;
    frame.scrollIntoView({ block: 'nearest', inline: 'nearest' });
    (core.isCollapsed(target) ? frame.querySelector('.condense-button') : frame.querySelector('[role="tab"][aria-selected="true"]') || frame.querySelector('h1')).focus({ preventScroll: true });
  }
  function transfer(target, direction, mode, clone = false) {
    const result = clone ? core.clone(target, direction, mode) : core.move(target, direction, mode);
    if (result.moved || result.copied) focusWindow(result.to);
  }
  function transferArrow(target, direction, movable) {
    const right = direction === 'right';
    const label = 'Move ' + (right ? 'Right' : 'Left') + ' · Click: Next Expanded Window · Right-Click / Alt+Enter: Farthest Expanded Window · Collapsed Windows Are Skipped' +
      (right ? ' · Shift+Click / Shift+Enter: New Window' : '') +
      ' · Add Ctrl: Copy Display Instead Of Moving · Copy Does Not Refresh Or Repeat A Request · Middle-Click Not Included Yet';
    const invoke = event => {
      const mode = TccCore.transferIntent(event, direction);
      if (mode) transfer(target, direction, mode, event.ctrlKey === true);
    };
    const button = icon(right ? '→' : '←', label, event => invoke(event), 'move-' + target + '-' + direction);
    button.disabled = !movable || core.moveDestination(target, direction) === null;
    if (movable && button.disabled) help(button, 'No Expanded Window To The Left · Reopen One Deliberately To Use It');
    button.addEventListener('contextmenu', event => {
      event.preventDefault();
      if (!button.disabled) invoke({ button: 2, shiftKey: event.shiftKey, ctrlKey: event.ctrlKey, metaKey: event.metaKey, altKey: event.altKey });
    });
    button.addEventListener('auxclick', event => { if (event.button === 1) event.preventDefault(); });
    button.addEventListener('keydown', event => {
      if (event.key === 'Enter' || event.key === ' ') {
        event.preventDefault(); if (!button.disabled) invoke(event);
      }
    });
    return button;
  }
  function workspaceName(p) {
    return p.kind === 'explorer' ? catalogs.find(c => c.id === p.catalogId).title + ' · Explorer' :
      p.kind === 'record' ? (p.record?.title || 'Record') : p.kind === 'home' ? 'Home' : 'Work Window';
  }
  function condenseButton(target) {
    const collapsed = core.isCollapsed(target);
    const name = target === 'main' ? 'Main Window' : 'Work Window';
    const label = collapsed
      ? 'Expand ' + name + ' · Click / Enter: Remembered Width · Right-Click / Alt+Enter: Narrow Width · Workspace State And Pending Reads Are Retained'
      : 'Condense ' + name + ' · Click / Enter: Collapse To A Thin Column' +
        (core.canRestoreWidth(target) ? ' · Right-Click / Alt+Enter: Restore Remembered Width' : '') +
        ' · Workspace State And Pending Reads Are Retained';
    const toggle = () => {
      if (core.isCollapsed(target)) core.reopenWindow(target);
      else core.collapseWindow(target);
      document.getElementById('condense-' + target)?.focus({ preventScroll: true });
    };
    const narrow = () => {
      if (core.isCollapsed(target)) core.reopenWindow(target, 'narrow');
      else core.restoreWindowWidth(target);
      document.getElementById('condense-' + target)?.focus({ preventScroll: true });
    };
    const button = icon(target === 'main' ? 'M' : 'W', label, toggle, 'condense-' + target);
    button.classList.add('condense-button'); button.setAttribute('aria-expanded', String(!collapsed));
    button.addEventListener('contextmenu', event => { event.preventDefault(); narrow(); });
    button.addEventListener('keydown', event => {
      if (!['Enter', ' '].includes(event.key)) return;
      event.preventDefault(); if (event.altKey) narrow(); else toggle();
    });
    return button;
  }
  function title(host, target, p) {
    const bar = el('header', 'pane-title'); bar.dataset.windowRow = 'true';
    const movable = p.status !== 'empty' && p.kind !== 'home';
    bar.append(condenseButton(target));
    if (target !== 'main') bar.append(transferArrow(target, 'left', movable));
    const h = el('h1', target === 'main' ? '' : 'sr-only', workspaceName(p)); h.tabIndex = -1; help(h, workspaceName(p));
    if (target === 'main') {
      draggableWorkspace(h, target, p);
      const history = core.historyState();
      const back = icon('‹', 'Back · Restore Prior Display Without Reading Again', () => { core.navigateHistory('back'); focusWindow('main'); }, 'main-back');
      const forward = icon('›', 'Forward · Restore Later Display Without Reading Again', () => { core.navigateHistory('forward'); focusWindow('main'); }, 'main-forward');
      back.disabled = !history.back; forward.disabled = !history.forward;
      const home = icon('⌂', 'Main Menu · Additional Work Windows Stay Open', () => core.home(), 'main-home');
      bar.append(back, forward, home, h);
    } else {
      bar.append(h);
      const tabs = core.tabs(target), strip = el('div', 'tab-strip'); strip.setAttribute('role', 'tablist'); strip.setAttribute('aria-label', 'Work Window Tabs');
      strip.addEventListener('wheel', event => {
        if (event.ctrlKey) return;
        const delta = Math.abs(event.deltaX) > Math.abs(event.deltaY) ? event.deltaX : event.deltaY;
        if (!delta) return;
        event.preventDefault(); event.stopPropagation();
        const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? strip.clientWidth : 1;
        strip.scrollLeft += delta * unit; strip.scrollTop = 0;
      }, { passive: false });
      tabs.forEach((tab, index) => {
        const entry = el('div', 'tab-entry' + (tab.active ? ' active' : ''));
        entry.dataset.tabId = tab.id;
        const name = workspaceName(tab.workspace), id = 'tab-' + tab.id;
        const activate = icon('', name, () => core.activateTab(target, tab.id), id);
        activate.className = 'tab-select'; activate.textContent = name;
        draggableWorkspace(activate, target, tab.workspace, tab.id);
        activate.setAttribute('role', 'tab'); activate.setAttribute('aria-selected', String(tab.active)); activate.tabIndex = tab.active ? 0 : -1;
        activate.addEventListener('keydown', event => {
          if (!['ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(event.key)) return;
          if (event.altKey && event.shiftKey && !event.ctrlKey && !event.metaKey && ['ArrowLeft', 'ArrowRight'].includes(event.key)) {
            event.preventDefault();
            if (workspaceDrag) return;
            const next = index + (event.key === 'ArrowRight' ? 1 : -1);
            if (next >= 0 && next < tabs.length) {
              const before = event.key === 'ArrowLeft' ? tabs[next].id : tabs[next + 1]?.id || null;
              core.reorderTab(target, tab.id, before, { sessionId: tab.workspace.sessionId }); focusTab(tab.id);
            }
            return;
          }
          if (event.altKey || event.shiftKey || event.ctrlKey || event.metaKey) return;
          event.preventDefault();
          const next = event.key === 'Home' ? 0 : event.key === 'End' ? tabs.length - 1 :
            (index + (event.key === 'ArrowRight' ? 1 : -1) + tabs.length) % tabs.length;
          core.activateTab(target, tabs[next].id); document.getElementById('tab-' + tabs[next].id)?.focus();
        });
        const close = icon('×', 'Close Tab: ' + name + ' · Other Tabs Stay', () => { core.closeTab(target, tab.id); focusWindow(target); }, 'close-' + tab.id);
        close.className = 'tab-close'; entry.append(activate, close); strip.append(entry);
      });
      if (!tabs.length) strip.append(el('span', 'empty-tab-label', 'Empty Work Window'));
      bar.append(strip, icon('⊗', 'Close This Entire Work Window And Its Read-Only Tabs', () => {
        const ids = core.paneIds(), previous = ids[ids.indexOf(target) - 1];
        core.closeWindow(target); focusWindow(previous);
      }, 'close-window-' + target));
    }
    bar.append(transferArrow(target, 'right', movable)); host.append(bar);
  }
  function controls(host, target, p, catalog) {
    const controls = el('div', 'controls');
    const rows = [1, 2, 3].map(index => { const row = el('div', 'control-row'); row.dataset.contextRow = String(index); controls.append(row); return row; });
    const up = icon('↑', 'Return To This Workspace’s Database View · Not A Filesystem Folder-Up Operation', () => void core.browse(p.catalogId, target));
    up.disabled = p.kind !== 'record'; rows[0].append(up, divider());
    rows[0].append(help(el('span', 'crumb', catalog ? catalog.title + (p.kind === 'record' ? ' / Record' : ' / Records') : p.kind === 'home' ? 'TCC / Home' : 'No Workspace'), 'Scoped Database-Backed Exploration. These Fictional Records Do Not Enumerate Files Or Directories.'));
    rows[1].append(help(el('span', 'icon-button', '◈'), 'Environment Context'));
    rows[1].append(help(el('span', 'row-description', catalog ? catalog.origin : 'Local Workshop'), catalog ? catalog.origin + '. This Is One Shared Explorer With A Different Data Source, Not Another File Explorer.' : 'Local Navigation Remains Available Without NAS Access.'));
    if (p.catalogId) {
      const refresh = icon('⟳', 'Refresh This Workspace · Explicit Fictional Read', () => void core.refresh(target), 'refresh-' + target);
      rows[2].append(refresh);
    }
    if (p.kind === 'explorer') {
      const open = icon('↗', 'Open Selected Record Here · Or Double-Click Its Row', () => void core.openSelected(target, target), 'open-' + target);
      open.classList.add('primary'); open.disabled = !p.selected; rows[2].append(open, divider());
      const columns = icon('▥', 'Columns For ' + catalog.title + ' · Shared By All Explorers In This Environment' +
        (hiddenSort(p) ? ' · ' + hiddenSort(p) : ''), () => {
        if (columnMenu?.target === target) closeColumns(true);
        else { columnMenu = { target, catalogId: p.catalogId, sessionId: p.sessionId }; renderColumns(true); }
      }, 'columns-' + target);
      columns.classList.add('columns-button'); columns.setAttribute('aria-controls', 'column-panel');
      columns.setAttribute('aria-expanded', String(columnMenu?.target === target)); rows[2].append(columns);
      const field = el('select', 'search-field'); field.id = 'field-' + target; field.setAttribute('aria-label', 'Attribute To Search');
      help(field, 'Choose The Attribute Matched By Text · Temporary Demo Controls, Final Explorer Layout Still Open');
      for (const column of core.columnChoices(p.catalogId)) { const option = el('option', '', column.label + (column.visible ? '' : ' (Hidden)')); option.value = column.key; field.append(option); }
      field.value = p.searchField || 'title'; field.disabled = !p.rows;
      field.addEventListener('change', event => core.present({ searchField: event.target.value }, target));
      const search = el('input', 'search'); search.type = 'search'; search.id = 'filter-' + target; search.value = p.filter || ''; search.placeholder = 'Search Loaded…'; search.disabled = !p.rows;
      search.setAttribute('aria-label', 'Search Loaded Records'); help(search, 'Search Only Loaded Records In The Selected Attribute · Defaults To Title');
      search.addEventListener('input', event => core.present({ filter: event.target.value }, target));
      rows[2].append(field, search);
    }
    host.append(controls);
  }
  function tableView(scroll, target, p, catalog) {
    const table = el('table'); table.dataset.catalog = p.catalogId;
    const visible = core.visibleColumns(p.catalogId);
    const columns = el('colgroup');
    for (const column of visible) { const col = el('col'); col.dataset.key = column.key; columns.append(col); }
    table.append(columns);
    const head = el('thead'), row = el('tr');
    for (const column of visible) {
      const th = el('th'); th.scope = 'col'; th.setAttribute('aria-sort', p.sort === column.key ? (p.descending ? 'descending' : 'ascending') : 'none');
      const sort = el('button', '', column.label + (p.sort === column.key ? (p.descending ? ' ↓' : ' ↑') : ''));
      sort.type = 'button'; sort.id = 'sort-' + target + '-' + column.key;
      help(sort, column.help || ('Sort By ' + column.label + ' · Click Again To Reverse'));
      sort.addEventListener('click', () => core.present({ sort: column.key, descending: p.sort === column.key ? !p.descending : false }, target));
      const handle = el('span', 'column-divider'); handle.tabIndex = 0; handle.setAttribute('role', 'separator'); handle.setAttribute('aria-orientation', 'vertical'); handle.setAttribute('aria-label', 'Resize ' + column.label);
      help(handle, 'Resize ' + column.label + ' · Minimum 64 Pixels · Arrow Keys Also Work');
      drag(handle, () => core.columnWidth(p.catalogId, column.key), (initial, delta) => core.resizeColumn(p.catalogId, column.key, initial + delta));
      th.append(sort, handle); row.append(th);
    }
    head.append(row); table.append(head);
    const body = el('tbody');
    for (const record of core.rows(target)) {
      const tr = el('tr'); tr.dataset.record = record.id; tr.id = 'record-' + target + '-' + record.id; tr.tabIndex = 0;
      tr.setAttribute('aria-label', record.title);
      tr.addEventListener('click', () => core.select(record.id, target));
      tr.addEventListener('dblclick', () => void core.open(p.catalogId, record.id, target));
      tr.addEventListener('keydown', event => {
        if (event.key === 'Enter') { event.preventDefault(); void core.open(p.catalogId, record.id, target); }
        if (event.key === ' ') { event.preventDefault(); core.select(record.id, target); }
      });
      for (const column of visible) {
        const td = el('td');
        if (column.key === 'kind' && record.format) {
          td.append(el('span', 'format', record.format), el('span', 'kind-name', record.kind));
          help(td, record.format + ' | ' + record.kind);
        } else {
          td.textContent = record[column.key] || '—';
          const description = column.values?.[record[column.key]] || column.help;
          help(td, description ? record[column.key] + ' — ' + description : record[column.key] || 'No Value Supplied');
        }
        tr.append(td);
      }
      body.append(tr);
    }
    table.append(body); scroll.append(table);
    if (!core.rows(target).length) scroll.append(el('div', 'empty', 'No Loaded Records Match. This Is Not A Search Of The Entire Source.'));
  }
  function hiddenSort(p) {
    if (p.kind !== 'explorer' || !p.sort) return '';
    const column = core.columnChoices(p.catalogId).find(c => c.key === p.sort);
    return column && !column.visible ? 'Sorted By Hidden ' + column.label + (p.descending ? ' ↓' : ' ↑') : '';
  }
  function closeColumns(restoreFocus = false) {
    const target = columnMenu?.target; columnMenu = null; columnPanel.hidden = true;
    const button = document.getElementById('columns-' + target); button?.setAttribute('aria-expanded', 'false');
    if (restoreFocus) button?.focus({ preventScroll: true });
  }
  function renderColumns(focusFirst = false) {
    if (!columnMenu) return;
    const { target, catalogId, sessionId } = columnMenu;
    const p = core.snapshot()[target], anchor = document.getElementById('columns-' + target);
    if (!p || p.sessionId !== sessionId || p.kind !== 'explorer' || p.catalogId !== catalogId || core.isCollapsed(target) || !anchor) {
      const hadFocus = columnPanel.contains(document.activeElement); closeColumns();
      if (hadFocus) focusWindow(core.paneIds().includes(target) ? target : 'main');
      return;
    }
    const activeId = columnPanel.contains(document.activeElement) ? document.activeElement?.id : null;
    const catalog = catalogs.find(c => c.id === catalogId), choices = core.columnChoices(catalogId);
    columnPanel.replaceChildren(); columnPanel.hidden = false; anchor.setAttribute('aria-expanded', 'true');
    const heading = el('div', 'column-heading');
    heading.append(el('h2', '', catalog.title + ' · Columns'), icon('×', 'Close Column Choices', () => closeColumns(true), 'columns-close'));
    columnPanel.append(heading, el('p', 'column-scope', 'Applies To All ' + catalog.title + ' Explorers'));
    for (const column of choices) {
      const label = el('label', 'column-choice'), checkbox = el('input'); checkbox.type = 'checkbox';
      checkbox.id = 'column-choice-' + column.key; checkbox.checked = column.visible; checkbox.disabled = column.required === true;
      checkbox.setAttribute('aria-label', column.label + (column.required ? ' · Required' : ''));
      help(label, column.help || column.label);
      checkbox.addEventListener('change', event => core.setColumnVisible(catalogId, column.key, event.target.checked));
      label.append(checkbox, el('span', '', column.label + (column.required ? ' (Required)' : ''))); columnPanel.append(label);
    }
    if (hiddenSort(p)) columnPanel.append(el('p', 'column-sort-note', 'This Workspace: ' + hiddenSort(p)));
    const reset = el('button', 'column-reset', 'Reset Columns'); reset.type = 'button'; reset.id = 'columns-reset';
    reset.disabled = choices.every(c => c.visible); help(reset, 'Show The Environment’s Supplied Columns · Widths, Search & Sort Stay');
    reset.addEventListener('click', () => core.resetColumns(catalogId)); columnPanel.append(reset, el('p', 'column-note', 'Temporary Demo Settings · Reset On Reload'));
    const rect = anchor.getBoundingClientRect();
    columnPanel.style.left = Math.max(8, Math.min(rect.left, innerWidth - columnPanel.offsetWidth - 8)) + 'px';
    columnPanel.style.top = Math.max(8, Math.min(rect.bottom + 5, innerHeight - columnPanel.offsetHeight - 8)) + 'px';
    if (activeId) document.getElementById(activeId)?.focus({ preventScroll: true });
    else if (focusFirst) [...columnPanel.querySelectorAll('input')].find(input => !input.disabled)?.focus();
  }
  const logViews = new Map();
  function logView(p, target) {
    const key = p.logScopeId || p.sessionId || 'empty-' + target;
    if (!logViews.has(key)) logViews.set(key, { expanded: false, all: false, cursor: null, follow: true, height: 170, top: 0 });
    return logViews.get(key);
  }
  function status(body, target, p) {
    const activeId = document.activeElement?.id;
    body.querySelector('.pane-status')?.remove(); body.querySelector('.event-dock')?.remove();
    const view = logView(p, target), info = core.journal.info();
    const entries = core.journal.read(view.all ? null : p.logScopeId || '');
    const selected = view.cursor === null ? null : entries.find(event => event.id === view.cursor);
    const historical = view.cursor !== null, current = TccPresentation.condition(p);
    const newer = selected ? entries.filter(event => event.sequence > selected.sequence).length : 0;
    const stamp = event => new Date(event.receivedAt).toLocaleTimeString();
    let message = current.message || (p.kind === 'home' ? 'Home · No workspace read selected' : 'No workspace read selected');
    if (!historical && hiddenSort(p)) message = [message, hiddenSort(p)].filter(Boolean).join(' · ');
    if (historical) message = selected
      ? 'Earlier event ' + stamp(selected) + ' · ' + TccPresentation.eventDescription(selected)
      : 'Earlier entry is no longer retained · Choose Latest for the current condition';
    const refreshLog = focusId => {
      status(body, target, core.pane(target));
      if (focusId) document.getElementById(focusId)?.focus({ preventScroll: true });
    };
    const latest = () => { view.cursor = null; view.follow = true; refreshLog('status-' + target); };
    const step = direction => {
      if (!entries.length) return;
      const index = view.cursor === null ? entries.length : entries.findIndex(event => event.id === view.cursor);
      if (index < 0) return; // Eviction is explained; never silently substitute an entry.
      const next = index + direction;
      if (next >= entries.length) { latest(); return; }
      view.cursor = entries[Math.max(0, next)].id; view.follow = false;
      refreshLog('status-' + target);
    };
    const strip = el('div', 'pane-status ' + (historical ? 'notice' : current.tone)); strip.id = 'status-' + target; strip.tabIndex = 0;
    strip.setAttribute('role', 'status');
    help(strip, 'Workspace Status · Scroll Up/Down Or Use Arrow Keys: Earlier/Later Events · End: Latest Condition');
    strip.addEventListener('wheel', event => {
      if (event.ctrlKey || !event.deltaY || Math.abs(event.deltaX || 0) > Math.abs(event.deltaY) || !entries.length) return;
      event.preventDefault(); event.stopPropagation(); step(event.deltaY < 0 ? -1 : 1);
    }, { passive: false });
    strip.addEventListener('keydown', event => {
      if (event.target !== strip) return;
      if (event.key === 'ArrowUp' || event.key === 'ArrowDown') { event.preventDefault(); step(event.key === 'ArrowUp' ? -1 : 1); }
      if (event.key === 'End') { event.preventDefault(); latest(); }
    });
    const expand = icon(view.expanded ? '▾' : '≡', view.expanded ? 'Collapse Event History' : 'Expand Event History · Shared TCC Logger', () => {
      view.expanded = !view.expanded; refreshLog('log-toggle-' + target);
    }, 'log-toggle-' + target);
    expand.setAttribute('aria-expanded', String(view.expanded)); strip.append(expand);
    if (p.rows && !historical) strip.append(el('span', 'status-count', core.rows(target).length + ' / ' + p.rows.length + ' Loaded'));
    strip.append(help(el('span', 'status-text', message), message));
    if (historical) {
      strip.append(help(el('span', 'event-now', 'Now: ' + (p.historical ? 'saved view' : p.status)), current.message || 'Current workspace condition'));
      strip.append(icon('↧', 'Latest Condition' + (newer ? ' · ' + newer + ' Later Events' : ''), latest, 'log-latest-' + target));
    }
    body.append(strip);
    if (view.expanded) {
      const dock = el('section', 'event-dock'); dock.id = 'event-dock-' + target; dock.style.height = view.height + 'px';
      dock.setAttribute('aria-label', 'Temporary Shared Event History');
      const handle = help(el('div', 'event-resize'), 'Resize Event History · Drag Up/Down · Arrow Up/Down Adjust Height');
      handle.id = 'log-resize-' + target; handle.tabIndex = 0; handle.setAttribute('role', 'separator'); handle.setAttribute('aria-orientation', 'horizontal');
      handle.setAttribute('aria-label', 'Resize Event History');
      const setHeight = value => {
        view.height = Math.max(80, Math.min(400, Math.round(value))); dock.style.height = view.height + 'px';
        handle.setAttribute('aria-valuenow', String(view.height));
      };
      setHeight(view.height);
      handle.addEventListener('pointerdown', event => {
        if (event.button !== 0) return; event.preventDefault(); event.stopPropagation(); handle.setPointerCapture(event.pointerId);
        const initial = view.height, y = event.clientY;
        const move = next => setHeight(initial + y - next.clientY);
        const end = () => { handle.removeEventListener('pointermove', move); handle.removeEventListener('pointerup', end); handle.removeEventListener('pointercancel', end); };
        handle.addEventListener('pointermove', move); handle.addEventListener('pointerup', end); handle.addEventListener('pointercancel', end);
      });
      handle.addEventListener('keydown', event => {
        if (!['ArrowUp', 'ArrowDown'].includes(event.key)) return; event.preventDefault(); setHeight(view.height + (event.key === 'ArrowUp' ? 10 : -10));
      });
      const bar = el('div', 'event-toolbar');
      const scope = icon(view.all ? 'All Recent' : 'This Workspace', 'Toggle This Workspace / All Recent Events · Same Central Logger', () => {
        view.all = !view.all; view.cursor = null; view.follow = true; refreshLog('log-scope-' + target);
      }, 'log-scope-' + target);
      scope.className = 'event-scope'; scope.setAttribute('aria-pressed', String(view.all));
      bar.append(scope, help(el('span', 'event-count', entries.length + ' Entries'), 'Shared retention: ' + info.retained + ' / ' + info.limit + ' · ' + info.dropped + ' Earlier Events Removed'));
      bar.append(icon('↧', 'Follow Latest Events And Current Condition', latest, 'log-follow-' + target));
      bar.append(icon('×', 'Collapse Event History · Keep The Workspace', () => { view.expanded = false; refreshLog('log-toggle-' + target); }, 'log-close-' + target));
      const list = el('div', 'event-list'); list.id = 'event-list-' + target;
      list.setAttribute('role', 'region'); list.setAttribute('aria-label', view.all ? 'All Recent Events' : 'This Workspace Events');
      list.tabIndex = 0;
      for (const event of entries) {
        const row = el('button', 'event-entry' + (event.id === view.cursor ? ' selected' : ''));
        row.type = 'button'; row.id = 'log-' + target + '-' + event.id;
        row.setAttribute('aria-pressed', String(event.id === view.cursor));
        row.append(el('span', 'event-meta', '#' + event.sequence + ' · ' + stamp(event) + ' · ' + event.source),
          el('span', 'event-description', TccPresentation.eventDescription(event)));
        row.addEventListener('click', () => { view.top = list.scrollTop; view.cursor = event.id; view.follow = false; refreshLog(row.id); });
        list.append(row);
      }
      if (!entries.length) list.append(el('p', 'event-empty', 'No retained events for this selection.'));
      list.addEventListener('scroll', () => {
        view.top = list.scrollTop;
        view.follow = view.cursor === null && list.scrollTop + list.clientHeight >= list.scrollHeight - 4;
      });
      const footer = el('div', 'event-retention', info.dropped ? info.dropped + ' Earlier App Events Removed · Temporary History' : 'Temporary History · Up To ' + info.limit + ' Events Across TCC');
      dock.append(handle, bar, list, footer); body.append(dock);
      list.scrollTop = view.follow && view.cursor === null ? list.scrollHeight : view.top;
    }
    if (activeId) document.getElementById(activeId)?.focus({ preventScroll: true });
  }
  function content(host, target, p, catalog) {
    const body = el('div', 'pane-body'), scroll = el('div', 'content-scroll');
    scroll.addEventListener('scroll', () => { if (p.sessionId) scrollPositions.set(p.sessionId, { top: scroll.scrollTop, left: scroll.scrollLeft }); core.rememberViewport(p.sessionId, { top: scroll.scrollTop, left: scroll.scrollLeft }); });
    body.append(scroll);
    const condition = TccPresentation.condition(p);
    if (p.kind === 'home') {
      const box = el('div', 'empty'); box.append(el('h2', '', 'Choose A Space'), el('p', '', 'Additional Work Windows Keep Their Own Context.'));
      const choices = el('div', 'home-choices');
      for (const c of catalogs) { const b = el('button', '', c.title); b.type = 'button'; b.id = 'home-catalog-' + c.id; help(b, 'Open ' + c.title + ' In Main · Fictional Catalog Read'); b.addEventListener('click', () => void core.browse(c.id)); choices.append(b); }
      box.append(choices); scroll.append(box);
    } else if (p.status === 'empty') {
      const box = el('div', 'empty'); box.append(el('h2', '', 'Empty Work Window'), el('p', '', 'Use A Workspace’s Edge Arrow To Transfer It Here. Shift+Click A Right Arrow To Create A New Window.'));
      scroll.append(box);
    } else if (p.rows && !condition.blocking) tableView(scroll, target, p, catalog);
    else if (p.record && !condition.blocking) {
      const metadata = el('div', 'record-meta');
      for (const col of catalog.columns.slice(1)) {
        const value = col.key === 'kind' && p.record.format ? p.record.format + ' | ' + p.record.kind : p.record[col.key];
        metadata.append(help(el('span', '', col.label + ': ' + (value || '—')), col.help || col.label));
      }
      scroll.append(metadata, el('article', 'reading', p.record.body));
    } else {
      const placeholder = el('div', 'placeholder'); placeholder.setAttribute('aria-label', 'No Confirmed Content Loaded');
      for (let i = 0; i < 7; i++) placeholder.append(el('div', 'placeholder-line'));
      scroll.append(placeholder);
    }
    if (condition.blocking) {
      const overlay = el('div', 'condition-overlay'), message = el('div');
      overlay.setAttribute('role', 'region'); overlay.setAttribute('aria-label', 'Workspace Unavailable');
      message.append(el('h2', '', 'Workspace Unavailable'), el('p', '', condition.message), icon('⟳', 'Retry This Workspace', () => void core.refresh(target)));
      overlay.append(message); body.append(overlay);
    }
    status(body, target, p); host.append(body);
    const position = scrollPositions.get(p.sessionId) || p.viewport;
    if (position) { scroll.scrollTop = position.top; scroll.scrollLeft = position.left; }
  }
  function render(target, p) {
    const host = frames.get(target), active = document.activeElement;
    const stripScroll = host.querySelector('.tab-strip')?.scrollLeft || 0;
    const restore = host.contains(active) && active?.id ? { id: active.id, start: active.selectionStart, end: active.selectionEnd } : null;
    const oldScroll = host.querySelector('.content-scroll'), oldSession = host.dataset.session;
    if (oldScroll && oldSession) scrollPositions.set(oldSession, { top: oldScroll.scrollTop, left: oldScroll.scrollLeft });
    host.dataset.session = p.sessionId || ''; host.replaceChildren();
    const catalog = catalogs.find(c => c.id === p.catalogId);
    const collapsed = core.isCollapsed(target); host.classList.toggle('collapsed', collapsed);
    if (collapsed) {
      const bar = el('header', 'pane-title'); bar.dataset.windowRow = 'true'; bar.append(condenseButton(target));
      const count = core.tabs(target).length;
      const text = target === 'main' ? 'Main · ' + workspaceName(p) : count + (count === 1 ? ' Tab · ' : ' Tabs · ') + workspaceName(p);
      const caption = help(el('span', 'collapsed-caption', text), 'Condensed Window · Retained: ' + text);
      host.append(bar, caption);
    } else {
      title(host, target, p, catalog); controls(host, target, p, catalog); content(host, target, p, catalog);
    }
    const strip = host.querySelector('.tab-strip'); if (strip) strip.scrollLeft = stripScroll;
    if (restore) {
      const replacement = document.getElementById(restore.id);
      if (replacement) { replacement.focus({ preventScroll: true }); if (typeof restore.start === 'number') replacement.setSelectionRange(restore.start, restore.end); }
    }
  }
  function selection(target, p) {
    const host = frames.get(target);
    for (const tr of host.querySelectorAll('tr[data-record]')) {
      const selected = tr.dataset.record === p.selected;
      tr.classList.toggle('selected', selected); tr.setAttribute('aria-selected', String(selected));
    }
    const open = document.getElementById('open-' + target); if (open) open.disabled = !p.selected;
  }
  let helpTarget = null, helpTimer = null;
  function showHelp(target, delay = 2500) {
    if (target === helpTarget && target?.isConnected && (delay !== 0 || helpTimer === null)) return;
    if (helpTimer !== null) clearTimeout(helpTimer);
    helpTimer = null;
    helpTarget?.removeAttribute('aria-describedby'); tooltip.hidden = true; helpTarget = null;
    if (!target?.dataset.help) return;
    helpTarget = target;
    const reveal = () => {
      helpTimer = null;
      if (helpTarget !== target || !target.isConnected) return;
      tooltip.textContent = target.dataset.help; tooltip.hidden = false;
      target.setAttribute('aria-describedby', 'tooltip');
      const bounds = target.getBoundingClientRect();
      tooltip.style.left = Math.max(5, Math.min(bounds.left, innerWidth - tooltip.offsetWidth - 8)) + 'px';
      const top = bounds.bottom + tooltip.offsetHeight + 8 < innerHeight ? bounds.bottom + 5 : bounds.top - tooltip.offsetHeight - 5;
      tooltip.style.top = Math.max(5, Math.min(top, innerHeight - tooltip.offsetHeight - 5)) + 'px';
    };
    if (delay === 0) reveal(); else helpTimer = setTimeout(reveal, delay);
  }
  document.addEventListener('pointerover', event => showHelp(event.target.closest('[data-help]')));
  document.addEventListener('pointerout', event => showHelp(event.relatedTarget?.closest('[data-help]') || null));
  document.addEventListener('focusin', event => showHelp(event.target.closest('[data-help]'), 0));
  document.addEventListener('focusout', () => showHelp(null));
  document.addEventListener('pointerdown', () => showHelp(null));
  document.addEventListener('scroll', () => showHelp(null), true);
  document.addEventListener('visibilitychange', () => { if (document.hidden) showHelp(null); });
  document.addEventListener('keydown', event => { if (event.key === 'Escape') showHelp(null); });
  function revealMain() { if (core.isCollapsed('main')) core.reopenWindow('main', 'narrow'); }
  document.getElementById('global-home').addEventListener('click', () => { revealMain(); core.home(); focusWindow('main'); });
  help(document.getElementById('global-home'), 'Main Menu · Reopens Condensed Main Narrowly · Additional Work Windows Stay As They Are');
  const demoToggle = document.getElementById('demo-toggle'), demoPanel = document.getElementById('demo-panel');
  const scenario = document.getElementById('scenario');
  const conditionNames = { normal: 'Normal', slow: 'Slow', failed: 'Failed', unavailable: 'Unavailable', unknown: 'Unknown', partial: 'Partial', stale: 'Old' };
  help(demoToggle, 'Demo Conditions · Configure Future Fictional Reads · No NAS Connection');
  function closeDemo(restoreFocus = false) {
    if (demoPanel.hidden) return;
    demoPanel.hidden = true; demoToggle.setAttribute('aria-expanded', 'false');
    if (restoreFocus) demoToggle.focus({ preventScroll: true });
  }
  demoToggle.addEventListener('click', () => {
    if (!demoPanel.hidden) closeDemo();
    else { demoPanel.hidden = false; demoToggle.setAttribute('aria-expanded', 'true'); scenario.focus(); }
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && columnMenu) { event.preventDefault(); closeColumns(true); }
    if (event.key === 'Escape' && workspaceDrag) { event.preventDefault(); cancelWorkspaceDrag(); }
    if (event.key === 'Escape' && !demoPanel.hidden) { event.preventDefault(); closeDemo(true); }
  });
  document.addEventListener('dragend', cancelWorkspaceDrag);
  document.addEventListener('drop', event => { event.preventDefault(); cancelWorkspaceDrag(); });
  document.addEventListener('dragover', event => {
    if (!event.target.closest('.workspace')) clearDropTargets();
  });
  document.addEventListener('pointerdown', event => {
    if (columnMenu && !columnPanel.contains(event.target) && !document.getElementById('columns-' + columnMenu.target)?.contains(event.target)) closeColumns();
    if (!demoPanel.contains(event.target) && !demoToggle.contains(event.target)) closeDemo();
  });
  scenario.addEventListener('change', event => {
    const mode = event.target.value; shell.setScenario(mode);
    const label = conditionNames[mode]; document.getElementById('demo-condition').textContent = label;
    demoToggle.setAttribute('aria-label', 'Demo Conditions: ' + label);
    demoToggle.classList.toggle('modified', mode !== 'normal');
    help(demoToggle, 'Demo Conditions: ' + label + ' · Applies To The Next Explicit Fictional Read · No NAS Connection');
  });
  core.subscribe(state => {
    if (workspaceDrag) {
      const current = core.transferSubject(workspaceDrag.source, workspaceDrag.tabId)?.workspace;
      if (current?.sessionId !== workspaceDrag.sessionId || core.isCollapsed(workspaceDrag.source)) cancelWorkspaceDrag(false);
    }
    ensureFrames();
    // Capture every source viewport before any pane changes places.
    for (const host of frames.values()) {
      const scroll = host.querySelector('.content-scroll');
      if (scroll && host.dataset.session) scrollPositions.set(host.dataset.session, { top: scroll.scrollTop, left: scroll.scrollLeft });
    }
    applyWidths();
    for (const target of core.paneIds()) {
      const { selected, ...contentState } = state[target];
      const signature = JSON.stringify({ contentState, columns: state[target].kind === 'explorer' ? core.visibleColumns(state[target].catalogId).map(c => c.key) : null, journalRevision: core.journal.info().revision, collapsed: core.isCollapsed(target), restoreWidth: core.canRestoreWidth(target), leftDestination: core.moveDestination(target, 'left'), tabs: core.tabs(target).map(t => ({ id: t.id, active: t.active, name: workspaceName(t.workspace) })), history: target === 'main' ? core.historyState() : null });
      // Keep the native drag handle mounted while its read completes; transfer uses current Core state.
      if (rendered.get(target) !== signature && workspaceDrag?.source !== target) { render(target, state[target]); rendered.set(target, signature); }
      selection(target, state[target]);
    }
    const logScopes = new Set(core.journal.read().map(event => event.scopeId));
    for (const workspace of [state.main, ...core.paneIds().slice(1).flatMap(id => core.tabs(id).map(t => t.workspace))]) logScopes.add(workspace.logScopeId || workspace.sessionId);
    for (const id of core.paneIds()) logScopes.add(state[id].logScopeId || state[id].sessionId || 'empty-' + id);
    for (const key of logViews.keys()) if (!logScopes.has(key)) logViews.delete(key);
    const liveSessions = new Set([state.main.sessionId, ...core.paneIds().slice(1).flatMap(id => core.tabs(id).map(t => t.workspace.sessionId))]);
    for (const session of scrollPositions.keys()) if (!liveSessions.has(session)) scrollPositions.delete(session);
    applyWidths();
    for (const [id, host] of frames) {
      const position = scrollPositions.get(host.dataset.session) || state[id]?.viewport, scroll = host.querySelector('.content-scroll');
      if (position && scroll) { scroll.scrollTop = position.top; scroll.scrollLeft = position.left; }
    }
    document.getElementById('read-count').textContent = (shell.calls.list + shell.calls.read) + ' Fictional Reads';
    renderColumns();
    if (helpTarget && !helpTarget.isConnected) showHelp(null);
  });
  const resized = () => { core.emit(); showHelp(null); };
  if (typeof ResizeObserver !== 'undefined') new ResizeObserver(resized).observe(rail);
  else globalThis.addEventListener('resize', resized);
  core.home();
})();
