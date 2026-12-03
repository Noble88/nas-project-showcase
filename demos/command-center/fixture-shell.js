(function (root, factory) {
  const api = factory();
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.TccFixtures = api;
})(globalThis, function () {
  'use strict';
  const catalogs = [
    { id: 'preservation', title: 'Preservation', subtitle: 'A catalog of preserved things', origin: 'GND-inspired fictional data',
      columns: [{ key: 'title', label: 'Title', required: true, layoutKey: 'general.title', help: 'The Name Of The Preserved Record' }, { key: 'kind', label: 'Kind', help: 'Specific Format Alongside Broad Content Kind' }, { key: 'collection', label: 'Collection', help: 'The Fictional Group This Record Belongs To' }, { key: 'state', label: 'Availability', help: 'Availability Of A Readable Description In This Demo', values: { 'Available': 'A Fictional Description Can Be Opened.', 'Not Available': 'No Readable Description Is Supplied For This Fictional Record.' } }] },
    { id: 'tasks', title: 'Tasks', subtitle: 'Work, context & next steps', origin: 'Task System-inspired fictional data',
      columns: [{ key: 'title', label: 'Goal', required: true, layoutKey: 'general.title', help: 'The Intended Outcome Of The Fictional Task' }, { key: 'area', label: 'Area', help: 'The Subject Of The Task' }, { key: 'state', label: 'Status', help: 'A Task Label, Not A Connection Or Editing Capability', values: { 'Active': 'This Fictional Task Is Being Worked On.', 'Planned': 'This Fictional Task Has Not Started.' } }, { key: 'next', label: 'Next Step', help: 'The Next Intended Action, Supplied As Fictional Text' }] }
  ];
  const rows = {
    preservation: [
      { id: 'p-atlas', title: 'Atlas Of Imaginary Places', format: '.md', kind: 'Document', collection: 'Field Notes', state: 'Available' },
      { id: 'p-coast', title: 'Coastline Study', format: '.mp4', kind: 'Video', collection: 'Field Notes', state: 'Available' },
      { id: 'p-sound', title: 'Evening Sound Study', format: '.flac', kind: 'Audio', collection: 'Sound Sketches', state: 'Not Available' },
      { id: 'p-map', title: 'Map Fragment', format: '.png', kind: 'Image', collection: 'Field Notes', state: 'Available' }
    ],
    tasks: [
      { id: 't-labels', title: 'Review Collection Labels', area: 'Catalog', state: 'Active', next: 'Compare Two Examples' },
      { id: 't-notes', title: 'Arrange Field Notes', area: 'Writing', state: 'Planned', next: 'Choose A Structure' },
      { id: 't-reader', title: 'Try A Reading Layout', area: 'Interface', state: 'Active', next: 'Review A Mockup' }
    ]
  };
  const bodies = {
    'p-atlas': 'An atlas can be more than a list of places. It can preserve the relationship between a place, a story, and the observations that give it meaning.\n\nThis fictional record tests a reading workspace: clear text, useful context, and a way to keep a second item beside it.\n\nNone of these records refers to your actual preserved content.',
    'p-coast': 'A fictional video record. This workspace shows its catalog description only. Playback and media tools belong to later increments.\n\nA catalog can describe content without opening its underlying file.',
    'p-map': 'An illustrative image record without a real image file. This tests how an item remains recognizable across catalog and detail workspaces.',
    't-labels': 'Goal\nMake labels understandable at a glance.\n\nNext Step\nCompare two fictional examples and note where the names are ambiguous.\n\nThis is demonstration task data, not a copy of Task System.',
    't-notes': 'Goal\nFind a useful structure for a small set of notes.\n\nNext Step\nChoose a grouping before adding more content.\n\nThe task workspace supplies task-specific context through the same shared navigation.',
    't-reader': 'Goal\nTry a calm reading workspace alongside a separate reference.\n\nNext Step\nKeep one item in the Work Window, then change what is open in the main pane.'
  };
  class FixtureShell {
    constructor() { this.scenario = 'normal'; this.calls = { list: 0, read: 0 }; }
    describe() { return structuredClone(catalogs); }
    setScenario(value) {
      if (!['normal', 'slow', 'failed', 'unavailable', 'unknown', 'partial', 'stale'].includes(value)) throw Error('Unsupported fixture scenario');
      this.scenario = value;
    }
    async result() {
      const scenario = this.scenario;
      if (scenario === 'slow') await new Promise(resolve => setTimeout(resolve, 1800));
      if (scenario === 'failed') throw Error('Fictional read failure');
      if (scenario === 'unavailable') return { status: 'unavailable', message: 'This fictional provider is unavailable. Other workspaces remain usable.' };
      if (scenario === 'unknown') return { status: 'unknown', message: 'No trustworthy result was received. Nothing is confirmed. Change the scenario and Refresh to try again.' };
      return { status: 'ready', observedAt: scenario === 'stale' ? '2026-01-01T00:00:00.000Z' : new Date().toISOString(), freshness: scenario === 'stale' ? 'stale' : 'current', complete: scenario !== 'partial' };
    }
    async list({ catalogId, limit }) {
      ++this.calls.list;
      const result = await this.result();
      if (result.status !== 'ready') return result;
      if (!Object.hasOwn(rows, catalogId)) return { status: 'unavailable', message: 'This catalog is outside the fictional scope.' };
      const count = result.complete ? limit : 2;
      return { ...result, rows: structuredClone(rows[catalogId].slice(0, count)) };
    }
    async read({ catalogId, resourceId }) {
      ++this.calls.read;
      const result = await this.result();
      if (result.status !== 'ready') return result;
      const row = rows[catalogId]?.find(r => r.id === resourceId);
      if (!row || !bodies[resourceId]) return { status: 'unavailable', message: 'This fictional item has no readable content in this demonstration.' };
      return { ...result, record: { ...row, body: bodies[resourceId] } };
    }
  }
  return { FixtureShell };
});
