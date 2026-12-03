"""Client guards exercised against actual retained NDS writer/executor modules.

Backend below is synthetic: this proves format compatibility, not PostgreSQL or
native CNRH transport qualification.
"""
import base64
import copy
import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from gnd.client import build_read, inspect_result, logical_records, prepare_request, submit
from gnd.cli import main
from gnd.contracts import ContractError, canonical_bytes
from test_contracts import ID, FLOW, request, result

BASE = Path(__file__).resolve().parents[1]
NDS = BASE.parent / 'database'
sys.path.insert(0, str(NDS / 'src'))
sys.path.insert(0, str(NDS))
# Dependencies are provided by the reader's Python environment.
from nds.executor import execute
from nds.postgres import wire
from nds_attachments import AttachmentStore


class Journal:
    started = False
    def begin(self, request): self.started = True
    def append(self, value): pass


class Backend:
    def __init__(self, response): self.response = response
    def connect(self): pass
    def identity(self): return {'fixture': 'synthetic-only'}
    def session(self): return {'fixture': 'synthetic-only'}
    def begin(self): return '1'
    def execute(self, sql, params, emit):
        emit({'record': 'result-start', 'columns': [{'ordinal': 0, 'name': wire(b'response'),
              'type_oid': 3802, 'format': 0, 'type_modifier': -1}]})
        emit({'record': 'row', 'values': [wire(canonical_bytes(self.response))]})
        emit({'record': 'result-end', 'command_tag': wire(b'SELECT 1'), 'command_tuples': 1})
    def transaction_state(self): return 'IDLE'
    def commit(self): pass
    def rollback(self): pass
    def close(self): pass


class ClientTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=BASE)
        self.store = AttachmentStore(Path(self.temp.name) / 'attachments')

    def tearDown(self): self.temp.cleanup()

    def fixture(self, response=None, journal=None):
        writer = self.store.begin_output('request-1', 'attempt-1')
        receipt = execute({'request_id': 'request-1', 'attempt_id': 'attempt-1',
            'sql': 'SELECT 1;', 'mode': 'transactional', 'parameters': [[]]},
            Backend(response if response is not None else result()), journal or Journal(), writer)
        receipt.update(request_id='request-1', attempt_id='attempt-1')
        return receipt, self.pages(receipt['result']['output'])

    def pages(self, descriptor):
        pages = []; offset = 0
        while True:
            page = self.store.read(descriptor, 'request-1', 'attempt-1', offset, 271)
            pages.append(page); offset = page['next_offset']
            if page['eof']: return pages

    def inspect(self, receipt, pages, **kwargs):
        return inspect_result(receipt, pages, request_id='request-1', attempt_id='attempt-1',
                              operation_id=ID, hold_clear=kwargs.get('hold_clear', True))

    def rewritten(self, receipt, records):
        writer = self.store.begin_output('request-1', 'attempt-1')
        for record in records: writer.emit(record)
        receipt = copy.deepcopy(receipt); receipt['result']['output'] = writer.finalize()
        return receipt, self.pages(receipt['result']['output'])

    def records(self, receipt, pages):
        raw = b''.join(base64.b64decode(p['data']) for p in pages)
        return logical_records(raw, receipt['result']['output']['records'])

    def test_actual_nds_executor_writer_result_passes(self):
        receipt, pages = self.fixture()
        self.assertTrue(self.inspect(receipt, pages).can_proceed)
        self.assertEqual(self.inspect(receipt, pages).commit_outcome, 'committed')

    def test_applied_replay_passes_rejected_replay_stops(self):
        for status in ('applied', 'rejected'):
            original = result(status)
            replay = dict(copy.deepcopy(original), status='replayed', error=None,
                          original_status=status, original_result=original)
            receipt, pages = self.fixture(replay)
            self.assertEqual(self.inspect(receipt, pages).can_proceed, status == 'applied')

    def test_domain_rejection_is_transport_committed_but_stops(self):
        receipt, pages = self.fixture(result('rejected'))
        report = self.inspect(receipt, pages)
        self.assertFalse(report.can_proceed)
        self.assertEqual(report.commit_outcome, 'committed')
        self.assertEqual(report.response['error']['code'], 'revision_conflict')

    def test_real_executor_logging_failure_after_commit_stops(self):
        class Fault(Journal):
            def append(self, value):
                if value['event'] == 'finished': raise OSError('synthetic log failure after COMMIT')
        receipt, pages = self.fixture(journal=Fault())
        self.assertEqual(receipt['result']['commit_outcome'], 'committed')
        self.assertFalse(receipt['diagnostics_ok'])
        report = self.inspect(receipt, pages)
        self.assertFalse(report.can_proceed)
        self.assertEqual(report.commit_outcome, 'committed')
        self.assertIn('NDS diagnostics acceptable', report.failed_predicates)

    def test_each_transport_predicate_stops(self):
        original, pages = self.fixture()
        for field, bad in [('outcome', 'failed'), ('quiescent', False), ('diagnostics_ok', False),
                           ('request_id', 'other'), ('attempt_id', 'other')]:
            receipt = copy.deepcopy(original); receipt[field] = bad
            with self.subTest(field=field): self.assertFalse(self.inspect(receipt, pages).can_proceed)
        self.assertFalse(self.inspect(original, pages, hold_clear=False).can_proceed)
        for field in ('sql_outcome', 'commit_outcome'):
            receipt = copy.deepcopy(original); receipt['result'][field] = 'unknown'
            self.assertFalse(self.inspect(receipt, pages).can_proceed)

    def test_truncated_extra_swapped_corrupt_pages_stop(self):
        receipt, pages = self.fixture()
        variants = [pages[:-1], pages + pages[-1:], list(reversed(pages)), []]
        for field, value in [('chunk_sha256', '0' * 64), ('offset', 7), ('attempt_id', 'other'),
                             ('data', '!!!!'), ('finalized', False), ('eof', 'true')]:
            bad = copy.deepcopy(pages); bad[0][field] = value; variants.append(bad)
        for index, bad in enumerate(variants):
            with self.subTest(index=index): self.assertFalse(self.inspect(receipt, bad).can_proceed)

    def test_descriptor_digest_count_partial_identity_stop(self):
        original, pages = self.fixture()
        for field, bad in [('status', 'partial'), ('sha256', '0' * 64), ('records', 3), ('request_id', 'other')]:
            receipt = copy.deepcopy(original); receipt['result']['output'][field] = bad
            changed = copy.deepcopy(pages)
            for p in changed: p[field] = bad
            with self.subTest(field=field): self.assertFalse(self.inspect(receipt, changed).can_proceed)

    def test_valid_digest_malformed_extra_truncated_records_stop(self):
        receipt, pages = self.fixture(); records = self.records(receipt, pages)
        variants = [records[:-1], records + [dict(records[-1], sequence=5)]]
        for field, value in [('sequence', 5), ('statement', 2), ('values', [wire(b'{}'), wire(b'{}')])]:
            bad = copy.deepcopy(records); bad[1][field] = value; variants.append(bad)
        bad = copy.deepcopy(records); bad[0]['columns'][0]['name'] = wire(b'wrong'); variants.append(bad)
        bad = copy.deepcopy(records); bad[1]['values'][0] = wire(b'{"x":1,"x":2}'); variants.append(bad)
        bad = copy.deepcopy(records); bad[1]['values'][0]['text'] = 'different'; variants.append(bad)
        for index, bad in enumerate(variants):
            r, p = self.rewritten(receipt, bad)
            with self.subTest(index=index): self.assertFalse(self.inspect(r, p).can_proceed)

    def test_fragmented_actual_writer_is_reassembled_and_ordered(self):
        response = result(); response['data']['large'] = 'é' * 10000
        receipt, pages = self.fixture(response)
        report = self.inspect(receipt, pages)
        self.assertTrue(report.can_proceed)
        self.assertEqual(report.response, response)
        raw = b''.join(base64.b64decode(p['data']) for p in pages)
        self.assertIn(b'record-fragment', raw)
        with self.assertRaises(ContractError): logical_records(raw[:-1], 4)
        lines = raw.splitlines()
        index = next(i for i, line in enumerate(lines) if json.loads(line).get('type') == 'record-fragment')
        fragment = json.loads(lines[index]); fragment['fragment'] = 7
        changed = lines[:]; changed[index] = canonical_bytes(fragment)
        with self.assertRaises(ContractError): logical_records(b'\n'.join(changed) + b'\n', 4)
        # Insert an unfragmented logical record before the fragment finishes.
        changed = lines[:index + 1] + [b'{"record":"row","sequence":2}'] + lines[index + 1:]
        with self.assertRaises(ContractError): logical_records(b'\n'.join(changed) + b'\n', 4)

    def test_prepare_body_and_actual_encoded_envelope_limits(self):
        r = request(); r['input'] = {'text': 'é\\"' * 500}
        received = []
        def builder(inputs):
            received.append(inputs)
            return json.dumps({'actual_fixture_envelope': inputs}, ensure_ascii=True).encode() + b'\n'
        prepared = prepare_request('candidate.prepare.v1', r, builder)
        self.assertEqual(prepared.inputs, received[0])
        self.assertEqual(prepared.inputs['parameters'], [[canonical_bytes(r).decode()]])
        submit(prepared, lambda raw: self.assertEqual(raw, prepared.envelope))
        with self.assertRaises(ContractError): prepare_request('candidate.prepare.v1', r, lambda inputs: b'x' * 16385)
        self.assertEqual(len(prepare_request('candidate.prepare.v1', r, lambda inputs: b'x' * 16384).envelope), 16384)
        with self.assertRaises(ContractError): prepare_request('candidate.prepare.v1', r, lambda inputs: 'not bytes')
        r['input']['text'] = 'x' * 8192
        called = []
        with self.assertRaises(ContractError): prepare_request('candidate.prepare.v1', r, lambda inputs: called.append(inputs))
        self.assertEqual(called, [])

    def test_exact_body_limit_and_escaped_actual_envelope_boundary(self):
        r = request(); r['input'] = {'text': ''}
        overhead = len(canonical_bytes(r))
        r['input']['text'] = 'x' * (8192 - overhead)
        self.assertEqual(len(prepare_request('candidate.prepare.v1', r, lambda inputs: b'{}\n').body), 8192)
        r['input']['text'] += 'x'
        with self.assertRaises(ContractError): prepare_request('candidate.prepare.v1', r, lambda inputs: b'{}\n')
        r['input']['text'] = 'é\\"' * 500
        def builder(size):
            def actual(inputs):
                # A synthetic test transport with explicitly encoded padding;
                # package code never invents this surrounding envelope.
                envelope = {'fixture': inputs, 'padding': ''}
                overhead = len(json.dumps(envelope, ensure_ascii=True, separators=(',', ':')).encode() + b'\n')
                envelope['padding'] = 'x' * (size - overhead)
                return json.dumps(envelope, ensure_ascii=True, separators=(',', ':')).encode() + b'\n'
            return actual
        self.assertEqual(len(prepare_request('candidate.prepare.v1', r, builder(16384)).envelope), 16384)
        with self.assertRaises(ContractError): prepare_request('candidate.prepare.v1', r, builder(16385))

    def test_read_cursor_is_bound_to_generation_api_filter_order(self):
        cursor = {'api': 'inventory.search.v1', 'filters': {'name_prefix': 'a'}, 'order': 'name_key,id',
                  'last_key': ['a', ID], 'generation': 7}
        body = build_read('inventory.search.v1', {'name_prefix': 'a'}, generation=7, cursor=cursor, order='name_key,id')
        self.assertEqual(body['input']['cursor'], cursor)
        for changes in ({'generation': 8}, {'filters': {}}, {'action': 'history.list.v1'}, {'limit': 501}):
            args = dict(action='inventory.search.v1', filters={'name_prefix': 'a'}, generation=7, cursor=cursor, order='name_key,id')
            args.update(changes)
            with self.subTest(changes=changes), self.assertRaises(ContractError): build_read(**args)

    def test_offline_cli_prepare_validate_and_inspect(self):
        folder = Path(self.temp.name)
        body = folder / 'body.json'; body.write_bytes(canonical_bytes(request()))
        out = io.StringIO()
        with redirect_stdout(out): code = main(['prepare', 'candidate.prepare.v1', str(body)])
        self.assertEqual(code, 0); self.assertFalse(json.loads(out.getvalue())['envelope_checked'])
        receipt, pages = self.fixture()
        r = folder / 'receipt.json'; p = folder / 'pages.json'
        r.write_bytes(canonical_bytes(receipt)); p.write_bytes(canonical_bytes(pages))
        with redirect_stdout(io.StringIO()):
            self.assertEqual(main(['inspect', str(r), str(p), '--request-id', 'request-1', '--attempt-id', 'attempt-1', '--operation-id', ID]), 2)
            self.assertEqual(main(['inspect', str(r), str(p), '--request-id', 'request-1', '--attempt-id', 'attempt-1', '--operation-id', ID, '--hold-clear']), 0)
        body.write_text('{"duplicate":0,"duplicate":1}')
        with redirect_stderr(io.StringIO()): self.assertEqual(main(['validate', 'request', str(body), '--action', 'candidate.prepare.v1']), 2)
