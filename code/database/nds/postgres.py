"""Real Psycopg/libpq backend, single-row retrieval and lossless protocol values.

The observer role needs pg_control_system/checkpoint, pg_stat_activity and
pg_xact_status access. nds_admin.instance_identity(history_epoch text) is owned
by maintenance, protected from the execution role, and changes after restore,
replacement or divergent history. Its row is a provisioned prerequisite.
"""
import base64
import binascii
import json


def wire(raw):
    if raw is None:
        return None
    value = {'base64': base64.b64encode(bytes(raw)).decode('ascii')}
    try:
        value['text'] = bytes(raw).decode('utf-8')
    except UnicodeDecodeError:
        pass
    return value


class ParameterValidationError(ValueError):
    """Known unsupported/malformed caller parameter transport."""


def parameter(value):
    if value is None:
        return None, 0, 0
    if isinstance(value, dict) and set(value) == {'base64'}:
        if not isinstance(value['base64'], str):
            raise ParameterValidationError('Binary parameter base64 must be text')
        try:
            encoded_binary = value['base64'].encode('ascii')
        except UnicodeEncodeError as error:
            raise ParameterValidationError('Binary parameter base64 must be ASCII text') from error
        try:
            return base64.b64decode(encoded_binary, validate=True), 17, 1
        except binascii.Error as error:
            raise ParameterValidationError('Binary parameter is not valid base64') from error
    if isinstance(value, bool):
        return (b'true' if value else b'false'), 0, 0
    if isinstance(value, (str, int)):
        return str(value).encode('utf-8'), 0, 0
    # Decimal, dates and exact numeric input use caller supplied text. Binary
    #64 is explicit; JSON floats are excluded to avoid silently rounded input.
    raise ParameterValidationError('Parameter must be null, boolean, integer, exact text, or base64 binary')


class SQLFailure(RuntimeError):
    pass


class PsycopgBackend:
    def __init__(self, connection_kwargs):
        self.kwargs = dict(connection_kwargs)
        self.connection = None
        self._emit = lambda event: None

    def connect(self):
        import psycopg
        self.connection = psycopg.connect(**self.kwargs, autocommit=True)
        self.connection.pgconn.notice_handler = self._notice

    def _notice(self, result):
        self._emit({'record': 'notice', 'fields': self._error_fields(result)})

    @staticmethod
    def _error_fields(result):
        from psycopg.pq import DiagnosticField
        return {field.name: wire(result.error_field(field)) for field in DiagnosticField
                if result.error_field(field) is not None}

    def _one(self, sql, params=None):
        # Bounded administrative queries only; requested output uses libpq below.
        return self.connection.execute(sql, params).fetchone()

    def identity(self):
        row = self._one('SELECT c.system_identifier::text, k.timeline_id, '
                        'i.history_epoch, current_database(), d.oid::text '
                        'FROM pg_control_system() c CROSS JOIN pg_control_checkpoint() k '
                        'CROSS JOIN nds_admin.instance_identity i '
                        'JOIN pg_database d ON d.datname=current_database()')
        if row is None or not row[2]:
            raise RuntimeError('Protected instance history identity unavailable')
        # Exactly one row required, not a caller configured arbitrary identity.
        if self._one('SELECT count(*) FROM nds_admin.instance_identity')[0] != 1:
            raise RuntimeError('Ambiguous instance history identity')
        return dict(zip(('system_identifier', 'timeline', 'history_epoch', 'database', 'database_oid'), row))

    def session(self):
        row = self._one('SELECT pid, ((extract(epoch FROM backend_start)*1000000)::numeric(30,0))::text, usename, datname, application_name '
                        'FROM pg_stat_activity WHERE pid=pg_backend_pid()')
        return dict(zip(('pid', 'backend_start', 'user', 'database', 'application_name'), row),
                    backend_start_format='unix-microseconds')

    def begin(self):
        self.connection.execute('BEGIN')
        return self._one('SELECT pg_current_xact_id()::text')[0]

    def transaction_state(self):
        return self.connection.info.transaction_status.name

    def execute(self, sql, params, emit):
        from psycopg import generators
        from psycopg.pq import ExecStatus
        pg = self.connection.pgconn
        bindings = [parameter(v) for v in params]
        self._emit = emit
        pg.send_query_params(sql.encode('utf-8'), [v[0] for v in bindings],
                             param_types=[v[1] for v in bindings],
                             param_formats=[v[2] for v in bindings], result_format=0)
        pg.set_single_row_mode()
        self.connection.wait(generators.send(pg))
        started = False
        failure = None
        while True:
            value = self.connection.wait(generators.fetch(pg))
            if value is None:
                break
            if value.status in (ExecStatus.SINGLE_TUPLE, ExecStatus.TUPLES_OK):
                if not started:
                    emit({'record': 'result-start', 'columns': [
                        {'ordinal': i, 'name': wire(value.fname(i)), 'type_oid': value.ftype(i),
                         'format': value.fformat(i), 'type_modifier': value.fmod(i)}
                        for i in range(value.nfields)]})
                    started = True
                for row in range(value.ntuples):
                    emit({'record': 'row', 'values': [wire(value.get_value(row, col)) for col in range(value.nfields)]})
                if value.status == ExecStatus.TUPLES_OK:
                    emit({'record': 'result-end', 'command_tag': wire(value.command_status),
                          'command_tuples': wire(value.command_tuples) if isinstance(value.command_tuples, bytes) else value.command_tuples})
                    started = False
            elif value.status == ExecStatus.COMMAND_OK:
                emit({'record': 'command', 'command_tag': wire(value.command_status)})
            elif value.status in (ExecStatus.FATAL_ERROR, ExecStatus.BAD_RESPONSE, ExecStatus.NONFATAL_ERROR):
                fields = self._error_fields(value)
                emit({'record': 'error', 'fields': fields, 'message': wire(value.error_message)})
                failure = SQLFailure(value.error_message.decode('utf-8', errors='replace'))
            elif value.status == ExecStatus.COPY_OUT:
                emit({'record': 'copy-start', 'format': 'base64'})
                while True:
                    data = self.connection.wait(generators.copy_from(pg))
                    if hasattr(data, 'status'):
                        emit({'record': 'command', 'command_tag': wire(data.command_status)})
                        break
                    emit({'record': 'copy-data', 'value': wire(data)})
                emit({'record': 'copy-end'})
                break  # copy_from consumed the final command and null boundary.
            else:
                raise SQLFailure('Unsupported libpq result status: ' + value.status.name)
        self._emit = lambda event: None
        if failure:
            raise failure

    def commit(self):
        self.connection.execute('COMMIT')

    def rollback(self):
        # Successful ROLLBACK response demonstrates this owned session idle.
        self.connection.execute('ROLLBACK')
        if self.transaction_state() != 'IDLE':
            raise RuntimeError('Owned backend did not confirm idle after rollback')

    def close(self):
        self.connection.close()

    def find_session(self, saved):
        row = self._one('SELECT pid, ((extract(epoch FROM backend_start)*1000000)::numeric(30,0))::text, usename, datname, application_name, state, '
                        'backend_xid::text, query FROM pg_stat_activity WHERE pid=%s', [saved['pid']])
        if row is None:
            return None
        return dict(zip(('pid', 'backend_start', 'user', 'database', 'application_name', 'state', 'backend_xid', 'query'), row),
                    backend_start_format='unix-microseconds')

    def can_observe_session(self, saved):
        return bool(self._one("SELECT current_user=%s OR pg_has_role(current_user,'pg_read_all_stats','USAGE')",
                              [saved['user']])[0])

    def xid_status(self, xid):
        return self._one('SELECT pg_xact_status(%s::xid8)', [str(xid)])[0]

    def cancel_owned(self, saved):
        # A bare PID cancellation has a revalidation/signal race. Only libpq's
        # secret key on the original owned connection can target it safely.
        # An inspection connection is different and therefore refuses cancel.
        if self.session() != saved:
            raise RuntimeError('Detached cancellation refused: original owned protocol key unavailable')
        self.connection.cancel()
        return True  # signal delivery only, never proof the statement stopped.
