import base64
import copy
import ast
import builtins
import hashlib
import json
import os
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / 'src'))
from adapters import nds as adapter
from nds.executor import execute
from nds.journal import DurableJournal
from nds.postgres import PsycopgBackend, SQLFailure, parameter, wire
from nds.sql import plan
from nds import worker as modern_worker


class FakeBackend:
    def __init__(self, fail_at=None, lose_commit=False, lose_rollback=False):
        self.fail_at = fail_at
        self.lose_commit = lose_commit
        self.lose_rollback = lose_rollback
        self.calls = []
        self.pending = []
        self.committed = []
        self.state = 'IDLE'
        self.closed = False

    def connect(self): self.calls.append('connect')
    def identity(self): return {'system_identifier': '123', 'timeline': 1, 'history_epoch': 'epoch-a', 'database': 'disposable', 'database_oid': '2'}
    def session(self): return {'pid': 12, 'backend_start': '2026-10-26 00:00:00+00', 'user': 'app', 'database': 'disposable', 'application_name': 'nds'}
    def begin(self): self.state = 'INTRANS'; self.calls.append('begin'); return '4294967302'
    def transaction_state(self): return self.state
    def execute(self, sql, params, emit):
        self.calls.append(sql)
        if self.fail_at is not None and self.fail_at in sql:
            self.state = 'INERROR' if self.state == 'INTRANS' else 'IDLE'
            emit({'record': 'error', 'sqlstate': '22012'})
            raise RuntimeError('injected SQL failure')
        emit({'record': 'notice', 'message': 'observed'})
        emit({'record': 'result-start', 'columns': [{'name': 'same'}, {'name': 'same'}]})
        emit({'record': 'row', 'values': [None, wire(b'\x00\xff')]})
        emit({'record': 'result-end', 'command_tag': 'SELECT 1'})
        if sql.upper().startswith('BEGIN'):
            self.state = 'INTRANS'
        elif sql.upper().startswith('COMMIT'):
            self.committed.extend(self.pending); self.pending = []; self.state = 'IDLE'
        elif self.state == 'INTRANS':
            self.pending.append(sql)
        else:
            self.committed.append(sql)
    def commit(self):
        self.calls.append('commit'); self.committed.extend(self.pending); self.pending = []; self.state = 'IDLE'
        if self.lose_commit: raise OSError('commit acknowledgement lost')
    def rollback(self):
        self.calls.append('rollback')
        if self.lose_rollback: raise OSError('connection lost')
        self.pending = []; self.state = 'IDLE'
    def close(self): self.closed = True


class Output:
    def __init__(self, fail=False, finalize_fail=False): self.records = []; self.fail = fail; self.finalize_fail = finalize_fail
    def emit(self, value):
        if self.fail: raise OSError('output disk full')
        self.records.append(value)
    def finalize(self, status):
        if self.finalize_fail: raise OSError('manifest unavailable')
        return {'status': status, 'bytes': len(str(self.records)), 'attachment_id': 'opaque'}


class ExecutorTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(self.temp.cleanup)
        self.journal = DurableJournal(self.temp.name, 'r1', 'a1')
        self.request = {'request_id': 'r1', 'attempt_id': 'a1', 'sql': 'SELECT $1; SELECT 2',
                        'parameters': [['exact'], []], 'mode': 'transactional', 'target': 'disposable'}

    def run_request(self, backend=None, output=None):
        backend = backend or FakeBackend()
        output = output or Output()
        result = execute(self.request, backend, self.journal, output)
        return result, backend, output

    def test_success_registers_full_xid_and_exact_inputs_before_effect(self):
        backend = FakeBackend()
        original = backend.execute
        def checked(*args):
            saved = self.journal.read()
            self.assertEqual(saved[0]['request'], self.request)
            self.assertEqual(saved[1]['full_xid'], '4294967302')
            self.assertEqual(saved[1]['session']['backend_start'], backend.session()['backend_start'])
            return original(*args)
        backend.execute = checked
        value, _, output = self.run_request(backend)
        self.assertEqual(value['outcome'], 'succeeded')
        self.assertEqual(value['result']['commit_outcome'], 'committed')
        self.assertTrue(value['quiescent'])
        self.assertEqual([v['record'] for v in output.records], ['notice', 'result-start', 'row', 'result-end'] * 2 + ['output-end'])
        self.assertEqual([v['sequence'] for v in output.records], list(range(1, 10)))

    def test_sql_error_rolls_back_and_does_not_execute_later_statement(self):
        self.request['sql'] = 'INSERT INTO t VALUES (1); SELECT 1/0; INSERT INTO t VALUES (2)'
        self.request.pop('parameters')
        value, backend, _ = self.run_request(FakeBackend(fail_at='1/0'))
        self.assertEqual(value['result']['commit_outcome'], 'aborted')
        self.assertEqual(backend.committed, [])
        self.assertFalse(any('VALUES (2)' in c for c in backend.calls))

    def test_registration_failure_has_no_requested_sql(self):
        original = self.journal.append
        def fail(value):
            if value['event'] == 'registered': raise OSError('essential log unavailable')
            original(value)
        self.journal.append = fail
        value, backend, _ = self.run_request()
        self.assertNotIn('SELECT $1', backend.calls)
        self.assertFalse(value['diagnostics_ok'])
        self.assertEqual(value['effects'], {})
        self.assertTrue(value['quiescent'])

    def test_commit_acknowledgement_loss_never_retries_and_unknown_not_quiescent(self):
        value, backend, _ = self.run_request(FakeBackend(lose_commit=True))
        self.assertEqual(backend.calls.count('commit'), 1)
        self.assertNotIn('rollback', backend.calls)
        self.assertEqual(len(backend.committed), 2)
        self.assertEqual(value['result']['commit_outcome'], 'unknown')
        self.assertFalse(value['quiescent'])
        calls = list(backend.calls)
        repeat = execute(self.request, backend, self.journal, Output())
        self.assertEqual(backend.calls, calls)
        self.assertEqual(repeat['effects'], {})
        self.assertEqual(len([r for r in self.journal.read() if r['event'] == 'intent']), 1)

    def test_output_loss_preserves_sql_success_and_logging_failure(self):
        value, backend, _ = self.run_request(output=Output(fail=True))
        self.assertEqual(value['outcome'], 'succeeded')
        self.assertEqual(value['result']['commit_outcome'], 'committed')
        self.assertFalse(value['diagnostics_ok'])
        self.assertEqual(value['result']['output']['status'], 'partial')
        self.assertEqual(len(backend.committed), 2)

    def test_finalization_loss_is_explicit_missing(self):
        value, _, _ = self.run_request(output=Output(finalize_fail=True))
        self.assertEqual(value['outcome'], 'succeeded')
        self.assertFalse(value['diagnostics_ok'])
        self.assertEqual(value['result']['output']['status'], 'missing')

    def test_detached_backend_error_not_confirmed_stopped(self):
        value, _, _ = self.run_request(FakeBackend(fail_at='SELECT', lose_rollback=True))
        self.assertFalse(value['quiescent'])
        self.assertEqual(value['result']['commit_outcome'], 'unknown')

    def test_native_partial_commits_stop_on_error(self):
        self.request.update(sql='INSERT INTO t VALUES(1); SELECT 1/0; INSERT INTO t VALUES(2)', mode='native')
        self.request.pop('parameters')
        value, backend, _ = self.run_request(FakeBackend(fail_at='1/0'))
        self.assertEqual(len(backend.committed), 1)
        self.assertEqual(value['result']['commit_outcome'], 'native-partial-or-unknown')
        self.assertIsNone(value['result']['full_xid'])

    def test_real_parser_blocks_embedded_transaction_controls(self):
        for sql in ('SELECT 1; COMMIT; SELECT 2', 'BEGIN', 'ROLLBACK', 'SAVEPOINT x',
                    "DO $$ BEGIN COMMIT; END $$", 'CALL commit_proc()', 'EXECUTE arbitrary',
                    'EXPLAIN ANALYZE SELECT 1', 'VACUUM', 'PREPARE TRANSACTION \'x\''):
            with self.subTest(sql=sql), self.assertRaises(ValueError): plan(sql, 'transactional')
        self.assertEqual(len(plan("SELECT ';'; SELECT $$;COMMIT$$; -- ;\n SELECT 3", 'transactional')), 3)
        self.assertEqual(len(plan('BEGIN; SELECT 1; COMMIT; VACUUM', 'native')), 4)

    def test_lossless_wire_and_parameter_encoding(self):
        self.assertEqual(wire(None), None)
        self.assertEqual(base64.b64decode(wire(b'\x00\xff')['base64']), b'\x00\xff')
        self.assertEqual(parameter({'base64': 'AP8='}), (b'\x00\xff', 17, 1))
        self.assertEqual(parameter('1234567890.12345678901234567890')[0], b'1234567890.12345678901234567890')
        with self.assertRaises(ValueError): parameter(1.2)

    def test_clean_invalid_input_has_no_effect_and_keeps_other_work_eligible(self):
        self.request['sql'] = 'SELECT 1; COMMIT'
        self.request.pop('parameters')
        value, backend, _ = self.run_request()
        self.assertEqual(value['outcome'], 'invalid')
        self.assertTrue(value['quiescent'])
        self.assertEqual(value['effects'], {})
        self.assertEqual(backend.calls, [])
        self.assertTrue(value['diagnostics_ok'])

    def test_unexpected_prevalidation_errors_are_failed_not_clean_invalid(self):
        for index, error in enumerate((RuntimeError('internal parser bug'),
                                       ValueError('internal parser value bug'),
                                       ModuleNotFoundError('pglast is unavailable'))):
            with self.subTest(error=type(error).__name__):
                journal = DurableJournal(Path(self.temp.name) / str(index), 'r1', 'a1')
                backend = FakeBackend()
                with patch('nds.executor.plan', side_effect=error):
                    value = execute(self.request, backend, journal, Output())
                self.assertEqual(value['outcome'], 'failed')
                self.assertEqual(value['effects'], {})
                self.assertEqual(backend.calls, [])

    def test_missing_parser_import_is_failed_and_caller_syntax_is_invalid(self):
        real_import = builtins.__import__
        def missing(name, *args, **kwargs):
            if name == 'pglast': raise ModuleNotFoundError('pglast is unavailable')
            return real_import(name, *args, **kwargs)
        with patch.object(builtins, '__import__', missing):
            value, backend, _ = self.run_request()
        self.assertEqual(value['outcome'], 'failed')
        self.assertEqual(backend.calls, [])
        journal = DurableJournal(Path(self.temp.name) / 'syntax', 'r1', 'a1')
        bad = dict(self.request, sql='SELECT FROM WHERE')
        value = execute(bad, FakeBackend(), journal, Output())
        self.assertEqual(value['outcome'], 'invalid')

    def test_known_bad_parameter_is_invalid_but_parameter_bug_is_failed(self):
        self.request['parameters'] = [[{'base64': '!not-base64!'}], []]
        value, backend, _ = self.run_request()
        self.assertEqual(value['outcome'], 'invalid')
        self.assertEqual(backend.calls, [])
        journal = DurableJournal(Path(self.temp.name) / 'bug', 'r1', 'a1')
        with patch('nds.postgres.parameter', side_effect=ValueError('internal codec bug')):
            value = execute(self.request, FakeBackend(), journal, Output())
        self.assertEqual(value['outcome'], 'failed')

    def test_real_backend_protocol_streams_rows_without_fetchall(self):
        # Real installed Psycopg enums/API entry points, simulated server wire
        # results. Live libpq/server behavior is a distinct qualification.
        from psycopg.pq import ExecStatus, DiagnosticField
        class PGResult:
            def __init__(self, status, rows=()): self.status = status; self.rows = rows
            nfields = 2
            command_status = b'SELECT 1'
            command_tuples = 1
            error_message = b'ERROR: division by zero\n'
            @property
            def ntuples(self): return len(self.rows)
            def fname(self, i): return b'duplicate'
            def ftype(self, i): return 1700 if i == 0 else 17
            def fformat(self, i): return 0
            def fmod(self, i): return -1
            def get_value(self, row, col): return self.rows[row][col]
            def error_field(self, field): return b'22012' if field == DiagnosticField.SQLSTATE else None
        class PG:
            def __init__(self, results): self.results = iter(results); self.calls = []
            def send_query_params(self, *args, **kwargs): self.calls.append((args, kwargs))
            def set_single_row_mode(self): self.calls.append('single-row')
        class Connection:
            def __init__(self, pg): self.pgconn = pg
            def wait(self, operation): return None if operation[0] == 'send' else next(self.pgconn.results)
        backend = PsycopgBackend({})
        pg = PG([PGResult(ExecStatus.SINGLE_TUPLE, [(b'123.00000000000000000001', None)]),
                 PGResult(ExecStatus.TUPLES_OK), None])
        backend.connection = Connection(pg)
        records = []
        with patch('psycopg.generators.send', lambda pg: ('send', pg)), patch('psycopg.generators.fetch', lambda pg: ('fetch', pg)):
            backend.execute('SELECT $1', ['exact'], records.append)
        self.assertEqual(pg.calls[0][1]['param_formats'], [0])
        self.assertEqual(pg.calls[1], 'single-row')
        self.assertEqual([r['record'] for r in records], ['result-start', 'row', 'result-end'])
        self.assertEqual(records[1]['values'][0]['text'], '123.00000000000000000001')
        self.assertIsNone(records[1]['values'][1])
        self.assertEqual(records[0]['columns'][0]['name'], records[0]['columns'][1]['name'])
        pg.results = iter([PGResult(ExecStatus.FATAL_ERROR), None])
        with patch('psycopg.generators.send', lambda pg: ('send', pg)), patch('psycopg.generators.fetch', lambda pg: ('fetch', pg)):
            with self.assertRaises(SQLFailure): backend.execute('SELECT 1/0', [], records.append)
        self.assertEqual(records[-1]['fields']['SQLSTATE']['text'], '22012')

    def test_python38_bridge_seals_package_config_and_retains_unexpected_output(self):
        ast.parse((ROOT / 'src' / 'adapters' / 'nds.py').read_text(), feature_version=(3, 8))
        instance = Path(self.temp.name)
        run = instance / 'runs' / 'r1'
        run.mkdir(parents=True)
        config = {'python_executable': sys.executable,
                  'python_sha256': hashlib.sha256(Path(sys.executable).read_bytes()).hexdigest(),
                  'connection_env': 'NDS_TEST_DSN', 'target_id': 'disposable', 'named_operations': {}}
        raw = json.dumps(config).encode()
        (instance / 'nds-config.json').write_bytes(raw)
        row = {'id': 'r1', 'attempt': 'a1', 'nds_configuration': {
            'config_sha256': hashlib.sha256(raw).hexdigest(), 'package_sha256': adapter.package_hash(ROOT)}}
        class Child:
            def __init__(self, command, stdout, stderr, shell, cwd):
                self.command = command
                stdout.write(b'unexpected diagnostic print\n')
                stderr.write(b'unexpected stderr\n')
                (run / 'nds-receipt.json').write_text(json.dumps({
                    'request_id': 'r1', 'attempt_id': 'a1', 'outcome': 'succeeded',
                    'quiescent': True, 'diagnostics_ok': True, 'effects': {}, 'result': {}}))
            def wait(self): return 0
        with patch.object(adapter.subprocess, 'Popen', Child):
            value = adapter.run(instance, row, {})
        self.assertEqual(value['outcome'], 'succeeded')
        self.assertIn(b'unexpected diagnostic', (run / 'nds-stdout.log').read_bytes())
        self.assertIn(b'unexpected stderr', (run / 'nds-stderr.log').read_bytes())
        # An attempt with a receipt is never silently launched a second time.
        with patch.object(adapter.subprocess, 'Popen') as spawn:
            repeated = adapter.run(instance, row, {})
            spawn.assert_not_called()
        self.assertEqual(repeated['outcome'], 'failed')

    def test_bridge_missing_receipt_after_child_launch_never_claims_quiescence(self):
        instance = Path(self.temp.name)
        run = instance / 'runs' / 'r1'
        run.mkdir(parents=True)
        raw = json.dumps({'python_executable': sys.executable,
                          'python_sha256': hashlib.sha256(Path(sys.executable).read_bytes()).hexdigest()}).encode()
        (instance / 'nds-config.json').write_bytes(raw)
        row = {'id': 'r1', 'attempt': 'a1', 'nds_configuration': {
            'config_sha256': hashlib.sha256(raw).hexdigest(), 'package_sha256': adapter.package_hash(ROOT)}}
        with patch.object(adapter.subprocess, 'Popen') as spawn:
            spawn.return_value.wait.return_value = 7
            value = adapter.run(instance, row, {})
        self.assertFalse(value['quiescent'])
        self.assertFalse(value['diagnostics_ok'])
        self.assertEqual(value['result']['sql_outcome'], 'unknown')

    def test_bridge_refuses_unsealed_config_before_launch(self):
        instance = Path(self.temp.name)
        run = instance / 'runs' / 'r1'
        run.mkdir(parents=True)
        (instance / 'nds-config.json').write_text('{}')
        with patch.object(adapter.subprocess, 'Popen') as spawn:
            value = adapter.run(instance, {'id': 'r1', 'attempt': 'a1', 'nds_configuration': {}}, {})
            spawn.assert_not_called()
        self.assertTrue(value['quiescent'])
        self.assertIn('binding', value['error'])

    def test_package_hash_refuses_bytecode_and_extension_import_bypass(self):
        root = Path(self.temp.name)
        package = root / 'nds'
        package.mkdir()
        (package / '__init__.py').write_text('')
        (package / 'worker.py').write_text('pass')
        adapter.package_hash(root)
        extra = package / 'worker.pyc'
        extra.write_bytes(b'unsealed cached executable')
        with self.assertRaisesRegex(ValueError, 'bytecode'): adapter.package_hash(root)
        extra.unlink()
        extra = package / 'worker.pyd'
        extra.write_bytes(b'unsealed extension executable')
        with self.assertRaisesRegex(ValueError, 'non-source'): adapter.package_hash(root)

    def test_direct_worker_rerun_and_atomic_publication_preserve_original_receipt(self):
        instance = Path(self.temp.name)
        run = instance / 'runs' / 'r1'
        run.mkdir(parents=True)
        (run / 'request.json').write_text(json.dumps({'id': 'r1', 'attempt': 'a1'}))
        target = run / 'nds-receipt.json'
        modern_worker.final(target, {'original': 'successful evidence'})
        original = target.read_bytes()
        with self.assertRaises(FileExistsError): modern_worker.final(target, {'replacement': 'must not publish'})
        with patch.object(sys, 'argv', ['nds.worker', '--instance', str(instance), '--request', 'r1']):
            with self.assertRaises(FileExistsError): modern_worker.main()
        self.assertEqual(target.read_bytes(), original)

    def test_modern_worker_named_read_and_change_preserve_definition_and_bindings(self):
        instance = Path(self.temp.name)
        config = {'connection_env': 'NDS_TEST_DSN', 'target_id': 'disposable', 'named_operations': {
            'read': {'version': 'v1', 'sql': 'SELECT $1'},
            'change': {'version': 'v2', 'sql': 'INSERT INTO t VALUES($1)'}}}
        raw = json.dumps(config).encode()
        (instance / 'nds-config.json').write_bytes(raw)
        for index, name in enumerate(('read', 'change'), 1):
            request_id = 'named' + str(index)
            run = instance / 'runs' / request_id
            run.mkdir(parents=True)
            row = {'id': request_id, 'attempt': 'a1', 'instruction': {'inputs': {
                'named': name, 'parameters': [['exact binding']]}}, 'nds_configuration': {
                'config_sha256': hashlib.sha256(raw).hexdigest(), 'package_sha256': adapter.package_hash(ROOT)}}
            (run / 'request.json').write_text(json.dumps(row))
            backend = FakeBackend()
            with patch.dict(os.environ, {'NDS_TEST_DSN': 'private connection credential'}), \
                 patch.object(modern_worker, 'PsycopgBackend', return_value=backend), \
                 patch.object(sys, 'argv', ['nds.worker', '--instance', str(instance), '--request', request_id]):
                modern_worker.main()
            receipt = json.loads((run / 'nds-receipt.json').read_text())
            self.assertEqual(receipt['outcome'], 'succeeded')
            retained = DurableJournal(instance / 'nds' / 'executions', request_id, 'a1').read()
            intended = retained[0]['request']
            self.assertEqual(intended['named']['definition'], config['named_operations'][name])
            self.assertEqual(intended['parameters'], [['exact binding']])
            self.assertNotIn('private connection credential', json.dumps(retained))


if __name__ == '__main__': unittest.main()
