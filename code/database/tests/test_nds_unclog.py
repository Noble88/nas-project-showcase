import copy
import sys
import unittest
from pathlib import Path
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nds.journal import input_hash
from nds.unclog import inspect, linked_correction
from nds.postgres import PsycopgBackend


class Observer:
    def __init__(self, instance, session, status='aborted', visibility=True):
        self.instance = instance; self.current = session; self.status = status
        self.cancelled = 0; self.visibility = visibility; self.closed = False
    def connect(self): pass
    def identity(self): return self.instance
    def find_session(self, saved): return self.current
    def can_observe_session(self, saved): return self.visibility
    def xid_status(self, xid):
        if isinstance(self.status, Exception): raise self.status
        return self.status
    def cancel_owned(self, saved): self.cancelled += 1; return True
    def close(self): self.closed = True


class UnclogTests(unittest.TestCase):
    def setUp(self):
        self.request = {'request_id': 'r', 'attempt_id': 'a', 'sql': 'INSERT INTO t VALUES(1)', 'mode': 'transactional'}
        self.instance = {'system_identifier': '123', 'timeline': 1, 'history_epoch': 'epoch-a', 'database': 'db', 'database_oid': '1'}
        self.session = {'pid': 12, 'backend_start': '1792972800000000', 'backend_start_format': 'unix-microseconds',
                        'user': 'app', 'database': 'db', 'application_name': 'nds'}
        self.records = [{'event': 'intent', 'request': self.request, 'input_sha256': input_hash(self.request)},
                        {'event': 'registered', 'request_id': 'r', 'attempt_id': 'a',
                         'input_sha256': input_hash(self.request), 'instance': self.instance,
                         'session': self.session, 'full_xid': '4294967300', 'mode': 'transactional'},
                        {'event': 'statement-attempt', 'ordinal': 1}]
    def observer(self, session=None, status='aborted', visibility=True):
        return Observer(copy.deepcopy(self.instance), session, status, visibility)

    def test_absent_owned_backend_and_aborted_xid_directly_observed(self):
        value = inspect(self.records, self.observer())
        self.assertEqual(value['database_outcome'], 'aborted')
        self.assertTrue(value['quiescent'])
        self.assertFalse(value['rerun_safe'])
        self.assertTrue(value['held'])
        self.assertFalse(value['reservation_released'])

    def test_instance_epoch_timeline_or_database_mismatch_stays_unknown(self):
        for key in self.instance:
            observer = self.observer()
            observer.instance[key] = 'different'
            value = inspect(self.records, observer, cancel=True)
            self.assertEqual(value['database_outcome'], 'unknown')
            self.assertFalse(value['quiescent'])
            self.assertEqual(observer.cancelled, 0)

    def test_pid_reuse_not_cancelled(self):
        session = dict(self.session, backend_start='1792976400000000')
        observer = self.observer(session)
        value = inspect(self.records, observer, cancel=True)
        self.assertTrue(value['quiescent'])
        self.assertEqual(observer.cancelled, 0)

    def test_timezone_equivalent_legacy_start_text_never_proves_pid_reuse(self):
        self.session.pop('backend_start_format')
        self.session['backend_start'] = '2026-10-26 00:00:00+00'
        current = dict(self.session, backend_start='2026-10-25 17:00:00-07', state='active')
        observer = self.observer(current, status='aborted')
        report = inspect(self.records, observer, cancel=True)
        self.assertFalse(report['quiescent'])
        self.assertFalse(report['session_exact'])
        self.assertEqual(observer.cancelled, 0)

    def test_mutable_or_masked_metadata_never_proves_old_backend_gone(self):
        for field, value in [('application_name', 'changed'), ('user', 'another'), ('user', None), ('backend_start', None)]:
            with self.subTest(field=field, value=value):
                observer = self.observer(dict(self.session, **{field: value}, state='idle'))
                report = inspect(self.records, observer, cancel=True)
                self.assertFalse(report['quiescent'])
                self.assertEqual(observer.cancelled, 0)

    def test_absence_without_visibility_not_stop_proof(self):
        value = inspect(self.records, self.observer(visibility=False))
        self.assertFalse(value['quiescent'])

    def test_cancel_success_only_signal_not_stop_proof(self):
        observer = self.observer(dict(self.session, state='active'), status='in progress')
        value = inspect(self.records, observer, cancel=True)
        self.assertTrue(value['cancel_signal_sent'])
        self.assertFalse(value['quiescent'])
        self.assertEqual(value['database_outcome'], 'unknown')
        self.assertTrue(value['held'])

    def test_real_backend_refuses_detached_pid_cancellation_without_protocol_key(self):
        observer = self.observer(dict(self.session, state='active'), status='in progress')
        real = PsycopgBackend({})
        real.session = lambda: dict(self.session, pid=99)
        observer.cancel_owned = real.cancel_owned
        value = inspect(self.records, observer, cancel=True)
        self.assertIn('protocol key unavailable', value['cancel_refused'])
        self.assertFalse(value['cancel_signal_sent'])
        self.assertFalse(value['quiescent'])

    def test_idle_snapshot_is_not_worker_stop(self):
        value = inspect(self.records, self.observer(dict(self.session, state='idle')))
        self.assertFalse(value['quiescent'])

    def test_lost_commit_confirmation_can_be_observed_committed_no_replay(self):
        value = inspect(self.records, self.observer(status='committed'))
        self.assertEqual(value['database_outcome'], 'committed')
        self.assertFalse(value['rerun_safe'])

    def test_old_status_unavailable_remains_unknown(self):
        value = inspect(self.records, self.observer(status=RuntimeError('xid too old')))
        self.assertEqual(value['database_outcome'], 'unknown')

    def test_native_unknown_stays_held(self):
        self.request['mode'] = 'native'
        self.records[0]['input_sha256'] = self.records[1]['input_sha256'] = input_hash(self.request)
        self.records[1].update(mode='native', full_xid=None)
        value = inspect(self.records, self.observer())
        self.assertEqual(value['database_outcome'], 'unknown')
        with self.assertRaises(ValueError): linked_correction(value, dict(self.request, request_id='new'), {'direct_observations': ['checked'], 'residual_effect_review': 'checked'})

    def test_deliberate_correction_is_new_link_only_after_residual_review(self):
        value = inspect(self.records, self.observer())
        corrected = dict(self.request, request_id='new', attempt_id='new-a', sql='INSERT INTO t VALUES(2)')
        with self.assertRaises(ValueError): linked_correction(value, corrected, {})
        linked = linked_correction(value, corrected, {'direct_observations': ['SELECT confirms no row'], 'residual_effect_review': 'No sequence, external function or other nontransactional side effect'})
        self.assertEqual(linked['correction_of']['request_id'], 'r')
        self.assertEqual(linked['request_id'], 'new')
        self.assertNotIn('correction_of', corrected)
        self.assertTrue(value['held'])


if __name__ == '__main__': unittest.main()
