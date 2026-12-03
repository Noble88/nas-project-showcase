"""One execution; durable identity before requested SQL; no retries anywhere."""
from .journal import canonical, input_hash
from .sql import InputValidationError, plan


def execute(request, backend, journal, output):
    result = {'outcome': 'failed', 'quiescent': True, 'diagnostics_ok': True,
              'effects': {}, 'result': {'sql_outcome': 'not-attempted', 'commit_outcome': 'not-attempted'}}
    details = result['result']
    connected = False
    registered = False
    attempted = False
    commit_sent = False
    capture_failed = False
    sequence = 0
    input_validated = False

    def log(value):
        try:
            journal.append(value)
        except Exception:
            result['diagnostics_ok'] = False
            raise

    def emit(record):
        nonlocal capture_failed, sequence
        sequence += 1
        if capture_failed:
            return
        try:
            output.emit(dict(record, sequence=sequence))
        except Exception:
            capture_failed = True
            result['diagnostics_ok'] = False

    try:
        try:
            journal.begin(request)
        except Exception:
            result['diagnostics_ok'] = False
            raise
        statements = plan(request['sql'], request.get('mode', 'transactional'))
        params = request.get('parameters', [[] for _ in statements])
        if not isinstance(params, list) or len(params) != len(statements) or any(not isinstance(p, list) for p in params):
            raise InputValidationError('parameters must contain one positional parameter list per parsed statement')
        # Validate typed parameter transport before connecting or effects.
        from .postgres import ParameterValidationError, parameter
        for bindings in params:
            for value in bindings:
                try:
                    parameter(value)
                except ParameterValidationError as error:
                    raise InputValidationError(str(error)) from error
        input_validated = True
        backend.connect()
        connected = True
        identity = backend.identity()
        session = backend.session()
        if len(canonical({'instance': identity, 'session': session})) > 8192:
            raise ValueError('Execution association exceeds supported metadata bound')
        mode = request.get('mode', 'transactional')
        xid = backend.begin() if mode == 'transactional' else None
        registration = {'event': 'registered', 'request_id': request['request_id'],
                        'attempt_id': request['attempt_id'], 'input_sha256': input_hash(request),
                        'mode': mode, 'instance': identity, 'session': session, 'full_xid': xid}
        log(registration)
        registered = True
        result['effects']['execution'] = {'request_id': request['request_id'], 'attempt_id': request['attempt_id']}
        details.update(instance=identity, session=session, full_xid=xid, commit_outcome='unknown')
        for ordinal, (sql, bindings) in enumerate(zip(statements, params), 1):
            log({'event': 'statement-attempt', 'ordinal': ordinal})
            attempted = True
            result['quiescent'] = False
            backend.execute(sql, bindings, lambda event: emit(dict(event, statement=ordinal)))
            log({'event': 'statement-observed', 'ordinal': ordinal,
                            'transaction_state': backend.transaction_state()})
        details['sql_outcome'] = 'succeeded'
        if mode == 'transactional':
            log({'event': 'commit-intended', 'full_xid': xid})
            commit_sent = True
            backend.commit()
            details['commit_outcome'] = 'committed'
        else:
            # A native script ending with BEGIN is not successful/quiescent.
            if backend.transaction_state() != 'IDLE':
                raise ValueError('Native script ended with an open transaction; rolling back owned transaction')
            details['commit_outcome'] = 'native-boundaries-observed'
        result.update(outcome='succeeded', quiescent=True)
        log({'event': 'finished', 'sql_outcome': details['sql_outcome'],
                        'commit_outcome': details['commit_outcome']})
    except Exception as error:
        if isinstance(error, InputValidationError) and not input_validated and result['diagnostics_ok'] and journal.started:
            result['outcome'] = 'invalid'
        details['error'] = str(error)[:4096]  # Exact server error remains in ordered output/journal.
        if details['sql_outcome'] != 'succeeded':
            details['sql_outcome'] = 'failed' if attempted else 'not-attempted'
        # COMMIT loss is always unknown; never issue an automatic second COMMIT.
        if connected and not commit_sent:
            try:
                backend.rollback()
                result['quiescent'] = True
                details['commit_outcome'] = ('aborted' if request.get('mode', 'transactional') == 'transactional'
                                             else 'native-partial-or-unknown')
            except Exception:
                result['quiescent'] = False
                details['commit_outcome'] = 'unknown'
        elif commit_sent and details.get('commit_outcome') != 'committed':
            result['quiescent'] = False
            details['commit_outcome'] = 'unknown'
        if not registered and not attempted:
            result['effects'] = {}
        try:
            if journal.started:
                log({'event': 'failure', 'error': str(error), 'attempted': attempted,
                     'commit_outcome': details['commit_outcome'], 'quiescent': result['quiescent']})
        except Exception:
            result['diagnostics_ok'] = False
    finally:
        if connected:
            try:
                backend.close()
            except Exception:
                # Closing a socket is not confirmation of backend termination.
                pass
        emit({'record': 'output-end', 'sql_outcome': details['sql_outcome'],
              'commit_outcome': details['commit_outcome']})
        try:
            details['output'] = output.finalize(status='partial' if capture_failed else 'complete')
        except Exception:
            result['diagnostics_ok'] = False
            details['output'] = {'status': 'missing', 'reason': 'missing-finalization'}
    return result
