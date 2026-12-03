"""Manual Unclogging Operation: inspect evidence, never release CNRH state."""
from copy import deepcopy
import re
from .journal import input_hash

SESSION_KEYS = ('pid', 'backend_start', 'backend_start_format', 'user', 'database', 'application_name')


def exact_session(current, saved):
    return current is not None and all(current.get(k) == saved.get(k) for k in SESSION_KEYS)


def reused_pid(current, saved):
    # Legacy timestamp text is timezone/DateStyle dependent; a changed spelling
    # never proves that a process died. Only the explicit stable representation
    # can provide a positive differing-start witness.
    return (current is not None and current.get('pid') == saved.get('pid')
            and current.get('backend_start_format') == saved.get('backend_start_format') == 'unix-microseconds'
            and all(isinstance(v.get('backend_start'), str) and re.fullmatch(r'[0-9]+', v['backend_start'])
                    for v in (current, saved))
            and current['backend_start'] != saved['backend_start'])


def inspect(records, backend, cancel=False):
    intent = next(r for r in records if r['event'] == 'intent')
    request = intent['request']
    if input_hash(request) != intent['input_sha256']:
        raise ValueError('Retained request hash mismatch')
    registrations = [r for r in records if r['event'] == 'registered']
    report = {'request_id': request['request_id'], 'attempt_id': request['attempt_id'],
              'intended': request, 'attempted_statements': [r['ordinal'] for r in records if r['event'] == 'statement-attempt'],
              'database_outcome': 'unknown', 'quiescent': False, 'held': True,
              'rerun_safe': False, 'reservation_released': False, 'cancel_signal_sent': False}
    if len(registrations) != 1:
        report['reason'] = 'Missing or ambiguous durable registration; no backend association inferred'
        return report
    saved = registrations[0]
    if saved['input_sha256'] != intent['input_sha256'] or any(saved[k] != request[k] for k in ('request_id', 'attempt_id')):
        raise ValueError('Registration binding mismatch')
    backend.connect()
    try:
        current_identity = backend.identity()
        report['observed_instance'] = current_identity
        if current_identity != saved['instance']:
            report['reason'] = 'Cluster/database/history identity differs; transaction evidence is not transferable'
            return report
        current = backend.find_session(saved['session'])
        visibility = backend.can_observe_session(saved['session'])
        exact = exact_session(current, saved['session'])
        report.update(session=current, session_exact=exact, observation_visibility=visibility)
        if cancel and exact and visibility:
            try:
                report['cancel_signal_sent'] = backend.cancel_owned(saved['session'])
            except Exception as error:
                report['cancel_refused'] = str(error)
            current = backend.find_session(saved['session'])
            exact = exact_session(current, saved['session'])
            report.update(session_after_cancel=current, session_exact=exact)
        # A masked metadata field or mutable application_name is not process
        # death. Even an idle snapshot can be between native script statements.
        absent = current is None and visibility
        reused = reused_pid(current, saved['session'])
        report['quiescent'] = bool(absent or reused)
        if saved['mode'] == 'transactional' and saved['full_xid']:
            try:
                status = backend.xid_status(saved['full_xid'])
                report['observed_xid_status'] = status
                if status in ('committed', 'aborted'):
                    report['database_outcome'] = status
                elif status == 'in progress':
                    report['quiescent'] = False
            except Exception as error:
                report['xid_inspection_error'] = str(error)
        # A retained terminal executor record says its finite statement loop
        # ended. Without that, idle alone never proves the worker stopped.
        terminal = records[-1] if records else {}
        terminal_stop = (terminal.get('event') == 'finished' or
                         (terminal.get('event') == 'failure' and terminal.get('quiescent') is True))
        if terminal_stop and report['database_outcome'] in ('committed', 'aborted') and visibility:
            report['quiescent'] = True
        report['reason'] = ('Native script has no one-transaction proof; reconcile each effect directly'
                            if saved['mode'] == 'native' else
                            'Transaction status covers transactional database effects; review nontransactional/external effects before correction')
        return report
    finally:
        backend.close()


def linked_correction(report, corrected_request, safety_evidence):
    """Manual operation-specific evidence only; this helper never submits/replays.

    Call after direct state queries have established the corrected action safe.
    An aborted xid alone cannot prove sequence/function/external effects absent.
    Arbitrary uncertain native scripts deliberately cannot use this helper.
    """
    if report['intended'].get('mode', 'transactional') == 'native':
        raise ValueError('Native arbitrary-script correction requires a separately reviewed request')
    if not report['quiescent'] or report['database_outcome'] != 'aborted':
        raise ValueError('Original transaction is not confirmed aborted and quiescent')
    if not isinstance(safety_evidence, dict) or not safety_evidence.get('direct_observations') or not safety_evidence.get('residual_effect_review'):
        raise ValueError('Direct state observations and nontransactional/external residual review required')
    original = report['intended']
    if corrected_request['request_id'] == original['request_id']:
        raise ValueError('Correction must be a deliberately new request')
    value = deepcopy(corrected_request)
    value['correction_of'] = {'request_id': original['request_id'], 'attempt_id': original['attempt_id'],
                              'input_sha256': input_hash(original), 'inspection': deepcopy(report),
                              'safety_evidence': deepcopy(safety_evidence)}
    return value
