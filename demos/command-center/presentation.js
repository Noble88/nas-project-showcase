(function (root, factory) {
  const api = factory();
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.TccPresentation = api;
})(globalThis, function () {
  'use strict';
  function condition(workspace) {
    const p = workspace;
    if (p.status === 'empty' || p.kind === 'home') return { blocking: false, tone: 'quiet', message: '' };
    const observed = p.observedAt ? new Date(p.observedAt).toLocaleString() : '';
    const parts = [];
    if (p.copied) parts.push('Copied Display · Not Refreshed');
    if (p.historical) parts.push('History View · Not Refreshed');
    if (p.status === 'loading') parts.push('Reading…');
    else if (p.status !== 'ready') parts.push(p.message || 'No current result confirmed.');
    if (observed) parts.push((p.freshness === 'stale' || p.retained ? 'Old Observation: ' : 'Observed: ') + observed);
    if (p.complete === false && Array.isArray(p.rows)) parts.push('Partial Result');
    return { blocking: p.status === 'unavailable', tone: p.status === 'failed' || p.status === 'unknown' || p.freshness === 'stale' || p.complete === false ? 'notice' : 'quiet', message: parts.join(' · ') };
  }

  function eventDescription(event) {
    if (event.type === 'read-discarded') return event.message;
    const parts = [event.type === 'read-started' ? 'Read started' :
      event.status === 'ready' ? 'Read completed' : 'Read ' + event.status];
    if (event.type !== 'read-started' && event.message) parts.push(event.message);
    if (event.partial) parts.push('Partial result');
    if (event.observedAt) parts.push((event.freshness === 'stale' || event.retained ? 'Old observation: ' : 'Observed: ') + new Date(event.observedAt).toLocaleString());
    return parts.join(' · ');
  }

  return { condition, eventDescription };
});
