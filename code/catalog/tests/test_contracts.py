import copy
import hashlib
import json
from pathlib import Path
import unittest
from gnd.contracts import ContractError, canonical_bytes, loads_strict, validate_request, validate_result
from gnd.manifests import locator, manifest_digest, receipt_digest, validate_manifest, validate_receipt, validate_withdrawal_context

ID = '11111111-1111-4111-8111-111111111111'
FLOW = '22222222-2222-4222-8222-222222222222'


def request():
    return {'api_version': 'gnd.v1', 'operation_id': ID, 'flow_id': FLOW,
            'expected_revisions': {ID: 0}, 'actor': {'id': 'fixture', 'basis': 'test'}, 'input': {}}


def result(status='applied'):
    return {'api_version': 'gnd.v1', 'operation_id': ID, 'status': status, 'data': {},
            'revisions': {ID: 1}, 'generation': 1, 'coverage': {}, 'warnings': [],
            'error': {'code': 'revision_conflict', 'message': 'changed', 'details': {}} if status == 'rejected' else None}


def manifest():
    return {'format': 'gnd.manifest.v1', 'candidate_id': ID, 'flow_id': FLOW,
            'item_id': ID, 'revision_id': FLOW, 'profile_set_id': ID, 'environment_id': FLOW,
            'members': [{'key': 'primary', 'kind': 'file', 'required': True,
                         'source': {'root_id': 'SOURCE', 'relative_path': 'a.bin'},
                         'destination': {'root_id': 'DEST', 'relative_path': 'a.bin'},
                         'sha256': hashlib.sha256(b'abc').hexdigest(), 'byte_length': 3}]}


def receipt():
    m = manifest()
    r = {'format': 'gnd.file-receipt.v1', 'receipt_id': FLOW, 'candidate_id': ID,
         'flow_id': FLOW, 'manifest_sha256': manifest_digest(m), 'reservation_id': ID,
         'reservation_generation': 1, 'state': 'placed', 'members': [
             {'key': 'primary', 'outcome': 'complete', 'sha256': m['members'][0]['sha256'], 'byte_length': 3}]}
    r['evidence_sha256'] = receipt_digest(r)
    return r


class ContractsTests(unittest.TestCase):
    def test_canonical_exact_utf8_and_order(self):
        self.assertEqual(canonical_bytes({'z': 1, 'a': 'é'}), b'{"a":"\xc3\xa9","z":1}')
        self.assertEqual(loads_strict(canonical_bytes(request())), request())

    def test_bad_raw_json_numbers_duplicates_utf8(self):
        for raw in [b'{"a":1,"a":2}', b'{"a":{"b":0,"b":1}}', b'{"a":NaN}',
                    b'{"a":Infinity}', b'{"a":1.0}', b'{} trailing', b'"\xff"', b'"\\ud800"', b'\xef\xbb\xbf{}']:
            with self.subTest(raw=raw), self.assertRaises(ContractError):
                loads_strict(raw)

    def test_programmatic_noncanonical_values_refused(self):
        for value in [{'a': 1.0}, {1: 'a'}, {'a': (1, 2)}, {'a': float('nan')}, {'a': '\ud800'}]:
            with self.subTest(value=value), self.assertRaises(ContractError):
                canonical_bytes(value)

    def test_strict_request_envelope_and_uuid_versions(self):
        validate_request(request(), 'candidate.prepare.v1')
        for field, value in [('extra', 1), ('operation_id', 'bad'), ('expected_revisions', {ID: True}), ('input', [])]:
            r = request(); r[field] = value
            with self.subTest(field=field), self.assertRaises(ContractError):
                validate_request(r, 'candidate.prepare.v1')
        validate_request({'api_version': 'gnd.v1', 'input': {}}, 'inventory.search.v1')
        with self.assertRaises(ContractError):
            validate_request(request(), 'inventory.search.v1')

    def test_replay_retains_applied_or_rejected(self):
        for status in ('applied', 'rejected'):
            original = result(status)
            replay = dict(copy.deepcopy(original), status='replayed', error=None,
                          original_status=status, original_result=original)
            validate_result(replay, ID)
            replay['generation'] += 1
            with self.assertRaises(ContractError):
                validate_result(replay, ID)

    def test_malformed_result_identity_status_extras(self):
        for field, value in [('extra', True), ('operation_id', FLOW), ('status', 'success'), ('generation', True), ('error', {})]:
            r = result(); r[field] = value
            with self.subTest(field=field), self.assertRaises(ContractError):
                validate_result(r, ID)
        rejected_read = dict(result('rejected'), operation_id=None)
        validate_result(rejected_read)
        with self.assertRaises(ContractError): validate_result(dict(result(), operation_id=None))

    def test_manifest_digest_and_receipt_binding(self):
        m = manifest(); r = receipt()
        validate_manifest(m, {'SOURCE', 'DEST'})
        validate_receipt(r, m)
        self.assertEqual(manifest_digest(m), hashlib.sha256(canonical_bytes(m)).hexdigest())
        r['members'][0]['byte_length'] = 4; r['evidence_sha256'] = receipt_digest(r)
        with self.assertRaises(ContractError):
            validate_receipt(r, m)

    def test_receipt_corruption_and_missing_members(self):
        r = receipt(); r['state'] = 'partial'
        with self.assertRaises(ContractError): validate_receipt(r)
        r = receipt(); r['members'] = []; r['evidence_sha256'] = receipt_digest(r)
        with self.assertRaises(ContractError): validate_receipt(r, manifest())

    def test_safe_locators_and_normalized_duplicates(self):
        for path in ['/a', '../a', 'a/../b', 'a\\b', 'C:/a', 'a//b', 'a.', 'NUL.txt', 'a/CON', 'a/\x00', 'a<b', 'a?']:
            with self.subTest(path=path), self.assertRaises(ContractError):
                locator({'root_id': 'ROOT', 'relative_path': path})
        m = manifest(); m['members'].append(copy.deepcopy(m['members'][0]))
        m['members'][1]['key'] = 'other'; m['members'][1]['destination']['relative_path'] = 'A.BIN'
        m['members'][1]['source']['relative_path'] = 'other'
        with self.assertRaises(ContractError): validate_manifest(m)
        with self.assertRaises(ContractError): validate_manifest(manifest(), {'OTHER'})
        self.assertEqual(locator({'root_id': 'ROOT', 'relative_path': 'Straße/é'}),
                         locator({'root_id': 'ROOT', 'relative_path': 'STRASSE/e\u0301'}))

    def test_optional_manifest_revision_and_explicit_targets(self):
        m = manifest(); m['revision_no'] = 1
        child = m['members'][0]
        child.update(kind='directory', child_item_id=ID, child_revision_id=FLOW)
        del child['sha256']; del child['byte_length']
        validate_manifest(m)
        del child['child_revision_id']
        with self.assertRaises(ContractError): validate_manifest(m)

    def test_managed_shortcut_requires_byte_identity_and_explicit_target(self):
        m = manifest()
        member = m['members'][0]
        member.update(kind='shortcut', shortcut_target_id=ID)
        validate_manifest(m)
        r = receipt()
        r['manifest_sha256'] = manifest_digest(m)
        r['evidence_sha256'] = receipt_digest(r)
        validate_receipt(r, m)
        for field in ('sha256', 'byte_length', 'shortcut_target_id'):
            bad = copy.deepcopy(m)
            del bad['members'][0][field]
            with self.subTest(field=field), self.assertRaises(ContractError):
                validate_manifest(bad)
        r['members'][0]['byte_length'] += 1
        r['evidence_sha256'] = receipt_digest(r)
        with self.assertRaises(ContractError):
            validate_receipt(r, m)

    def test_extra_source_occurrence_binding_is_paired_and_positive(self):
        m = manifest()
        member = m['members'][0]
        member.update(source_occurrence_id=ID, source_occurrence_version=1)
        validate_manifest(m)
        for field, value in (('source_occurrence_id', 'bad'), ('source_occurrence_version', 0),
                             ('source_occurrence_version', True)):
            bad = copy.deepcopy(m)
            bad['members'][0][field] = value
            with self.subTest(field=field, value=value), self.assertRaises(ContractError):
                validate_manifest(bad)
        del member['source_occurrence_version']
        with self.assertRaises(ContractError):
            validate_manifest(m)

    def test_withdrawn_occurrence_pair_rejects_partial_or_nonwithdrawn_binding(self):
        r = receipt()
        r['state'] = 'withdrawn'
        r['members'][0].update(disposition='retained_shared', copy_verified=True,
                              occurrence_id=ID, occurrence_version=2)
        r['evidence_sha256'] = receipt_digest(r)
        validate_receipt(r, manifest())
        for change in ({'occurrence_version': 0}, {'occurrence_version': True}, {'occurrence_id': 'bad'}):
            bad = copy.deepcopy(r)
            bad['members'][0].update(change)
            bad['evidence_sha256'] = receipt_digest(bad)
            with self.subTest(change=change), self.assertRaises(ContractError):
                validate_receipt(bad)
        bad = copy.deepcopy(r)
        del bad['members'][0]['occurrence_version']
        bad['evidence_sha256'] = receipt_digest(bad)
        with self.assertRaises(ContractError): validate_receipt(bad)
        r['state'] = 'placed'
        del r['members'][0]['disposition']; del r['members'][0]['copy_verified']
        r['evidence_sha256'] = receipt_digest(r)
        with self.assertRaises(ContractError): validate_receipt(r)

    def test_withdrawn_receipt_requires_exact_verified_disposition(self):
        r = receipt(); r['state'] = 'withdrawn'; r['evidence_sha256'] = receipt_digest(r)
        with self.assertRaises(ContractError): validate_receipt(r)
        r['members'][0].update(disposition='retained_shared', copy_verified=True)
        r['evidence_sha256'] = receipt_digest(r)
        validate_receipt(r, manifest())
        r['state'] = 'placed'; r['evidence_sha256'] = receipt_digest(r)
        with self.assertRaises(ContractError): validate_receipt(r)
        r = receipt(); r['state'] = 'partial'; r['evidence_sha256'] = receipt_digest(r)
        validate_receipt(r)  # copied bytes alone need not mean completed withdrawal

    def test_withdrawal_context_retains_exact_case_bindings(self):
        value = {'format': 'gnd.withdrawal-context.v1', 'case_id': ID, 'flow_id': FLOW,
                 'item_ids': [ID], 'generation': 8, 'revisions': {ID: 3}, 'context': {},
                 'shared_dependencies': []}
        validate_withdrawal_context(value)
        validate_withdrawal_context(dict(value, state='pending'))
        with self.assertRaises(ContractError): validate_withdrawal_context(dict(value, state='readmitted'))
        value['item_ids'].append(ID)
        with self.assertRaises(ContractError): validate_withdrawal_context(value)

    def test_schema_and_named_inventory(self):
        from gnd.contracts import MUTATIONS, READS
        base = Path(__file__).resolve().parents[1]
        for path in (base / 'schemas').glob('*.json'):
            schema = loads_strict(path.read_bytes())
            self.assertEqual(schema['$schema'], 'https://json-schema.org/draft/2020-12/schema')
        ordinary = json.loads((base / 'config/named_operations.template.json').read_text())['named_operations']
        imported = json.loads((base / 'config/receipt_import.template.json').read_text())['named_operations']
        self.assertNotIn('gnd.receipt.import.v1', ordinary)
        self.assertEqual(set(ordinary) | set(imported), {'gnd.' + a for a in MUTATIONS + READS})
        for action, definition in (ordinary | imported).items():
            self.assertEqual(definition['sql'], 'SELECT gnd_api.' + action[4:].replace('.', '_') + '($1::jsonb) AS response;')
