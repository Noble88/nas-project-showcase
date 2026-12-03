"""Offline preparation and verified NDS result guard. No automatic retry/transport."""
import base64
from dataclasses import dataclass
import hashlib
from .contracts import (ContractError, MUTATIONS, action_name, canonical_bytes, digest_text,
    exact, loads_strict, natural, require, uuid_text, validate_request, validate_result)

BODY_LIMIT = 8192
ENVELOPE_LIMIT = 16384
OUTPUT_LIMIT = 1024 * 1024  # first-pass client memory bound, explicit refusal


@dataclass(frozen=True)
class PreparedRequest:
    action: str
    body: bytes
    inputs: dict
    envelope: bytes


def prepare_request(action, body, envelope_builder):
    """Builder must return the actual bytes sent, including its delimiter."""
    action = action_name(action)
    value = loads_strict(body) if type(body) in (str, bytes) else body
    validate_request(value, action)
    encoded = canonical_bytes(value)
    require(len(encoded) <= BODY_LIMIT, 'unsupported_size: canonical body exceeds 8192 bytes')
    inputs = {'named': 'gnd.' + action, 'mode': 'transactional', 'parameters': [[encoded.decode('utf-8')]]}
    envelope = envelope_builder(inputs)
    require(type(envelope) is bytes, 'Envelope builder must return actual encoded bytes including delimiter')
    require(len(envelope) <= ENVELOPE_LIMIT, 'unsupported_size: actual envelope exceeds 16384 bytes')
    return PreparedRequest(action, encoded, inputs, envelope)


def submit(prepared, connector):
    """Explicit one-shot connector injection; caller retains uncertainty evidence."""
    require(type(prepared) is PreparedRequest, 'Use a prepared request')
    require(len(prepared.body) <= BODY_LIMIT and len(prepared.envelope) <= ENVELOPE_LIMIT, 'Prepared request exceeds limits')
    return connector(prepared.envelope)


def build_read(action, filters=None, *, generation=None, cursor=None, limit=100, order=None):
    """Construct bounded read. Server independently validates cursor/generation."""
    action = action_name(action)
    require(action not in MUTATIONS, 'Expected read action')
    require(type(limit) is int and 1 <= limit <= 500, 'Read limit must be 1..500')
    require(filters is None or type(filters) is dict, 'Filters must be object')
    allowed_filters = {
        'inventory.search.v1': ('environment_id', 'kind', 'name_prefix'),
        'item.context.v1': ('item_id',), 'relation.neighbors.v1': ('item_id',),
        'assessment.queue.v1': ('environment_id', 'mandatory_only'),
        'candidate.inspect.v1': ('candidate_id', 'case_id'),
        'operation.inspect.v1': ('operation_id',), 'history.list.v1': ('subject_id',),
        'review.list.v1': ('environment_id',)}
    require(set(filters or {}) <= set(allowed_filters[action]), 'Unsupported read filter')
    for key, value in (filters or {}).items():
        if key.endswith('_id'):
            uuid_text(value)
        elif key == 'mandatory_only':
            require(type(value) is bool, 'mandatory_only must be Boolean')
        elif key == 'kind':
            require(value in ('file', 'directory', 'shortcut'), 'Invalid item kind filter')
        else:
            require(type(value) is str, 'Name prefix must be text')
    if action in ('item.context.v1', 'relation.neighbors.v1'):
        require('item_id' in (filters or {}), 'item_id filter required')
    if action == 'candidate.inspect.v1':
        require(len(filters or {}) == 1, 'Exactly one candidate_id or case_id required')
    if action == 'operation.inspect.v1':
        require('operation_id' in (filters or {}), 'operation_id filter required')
    default_order = {'inventory.search.v1': 'name_key,id', 'history.list.v1': 'recorded_at,id',
                     'assessment.queue.v1': 'name_key,binding'}.get(action, 'id')
    require(order is None or order == default_order, 'Unsupported read order')
    value = {'filters': filters or {}, 'limit': limit, 'order': default_order}
    if generation is not None:
        value['generation'] = natural(generation)
    if cursor is not None:
        require(generation is not None, 'Cursor requires observed generation')
        require(type(cursor) is dict, 'Cursor must be object')
        exact(cursor, ('api', 'filters', 'order', 'last_key', 'generation'))
        require(cursor['api'] == action and cursor['filters'] == value['filters'] and
                cursor['generation'] == generation and cursor['order'] == value.get('order'), 'Cursor binding mismatch')
        require(type(cursor['last_key']) is list and len(cursor['last_key']) == 2 and
                all(type(x) is str for x in cursor['last_key']), 'Cursor requires exactly two text keys')
        value['cursor'] = cursor
    return validate_request({'api_version': 'gnd.v1', 'input': value}, action)


def _binary(text):
    require(type(text) is str, 'Base64 must be text')
    try:
        return base64.b64decode(text.encode('ascii'), validate=True)
    except (ValueError, UnicodeError) as error:
        raise ContractError('Invalid base64') from error


def _wire(value):
    exact(value, ('base64',), ('text',))
    raw = _binary(value['base64'])
    try:
        text = raw.decode('utf-8')
    except UnicodeError as error:
        raise ContractError('GND response is not UTF-8') from error
    require('text' not in value or value['text'] == text, 'NDS text/base64 mismatch')
    return text


def verify_attachment(descriptor, pages, request_id, attempt_id):
    """Validate actual AttachmentStore.read pages against pinned receipt metadata."""
    required = ('attachment_id', 'request_id', 'attempt_id', 'kind', 'format', 'status', 'bytes', 'sha256', 'records')
    exact(descriptor, required)
    require(descriptor['request_id'] == request_id and descriptor['attempt_id'] == attempt_id, 'Attachment execution identity mismatch')
    require(descriptor['kind'] == 'output' and descriptor['format'] == 'nds-jsonl-1' and descriptor['status'] == 'complete', 'Output is not complete NDS JSONL')
    natural(descriptor['bytes']); natural(descriptor['records']); digest_text(descriptor['sha256'])
    require(descriptor['bytes'] <= OUTPUT_LIMIT, 'Unsupported result size exceeds client bound')
    offset = 0; data = bytearray(); eof = False; count = 0
    for page in pages:
        count += 1
        require(not eof, 'Extra attachment page after EOF')
        require(type(page) is dict, 'Attachment page must be object')
        require(all(page.get(k) == descriptor[k] for k in required), 'Attachment page identity changed')
        require(page.get('finalized') is True, 'Attachment page is not finalized')
        require(type(page.get('offset')) is int and page['offset'] == offset, 'Attachment page offset/sequence mismatch')
        block = _binary(page.get('data'))
        require(len(block) <= 8192, 'Attachment page exceeds NDS page bound')
        require(hashlib.sha256(block).hexdigest() == page.get('chunk_sha256'), 'Attachment chunk digest mismatch')
        require(type(page.get('next_offset')) is int and page['next_offset'] == offset + len(block), 'Attachment next offset mismatch')
        offset += len(block)
        require(offset <= descriptor['bytes'], 'Attachment exceeds declared length')
        require(type(page.get('eof')) is bool and page['eof'] == (offset == descriptor['bytes']), 'Invalid EOF')
        eof = page['eof']
        require(eof or len(block) > 0, 'Attachment page made no progress')
        data.extend(block)
    require(count > 0 and eof and offset == descriptor['bytes'], 'Truncated attachment pages')
    require(hashlib.sha256(data).hexdigest() == descriptor['sha256'], 'Attachment total digest mismatch')
    return bytes(data)


def logical_records(raw, expected_count):
    require(raw.endswith(b'\n'), 'Truncated JSONL line')
    records = []; pending = bytearray(); fragment = 0; fragmented = False
    for line in raw.splitlines():
        require(line, 'Empty JSONL record')
        item = loads_strict(line)
        require(type(item) is dict, 'NDS record must be object')
        if item.get('type') == 'record-fragment':
            exact(item, ('type', 'record', 'fragment', 'final', 'data'))
            require(type(item['record']) is int and item['record'] == len(records) and
                    type(item['fragment']) is int and item['fragment'] == fragment and type(item['final']) is bool,
                    'Fragment sequence mismatch')
            block = _binary(item['data'])
            require(0 < len(block) <= 4096, 'Invalid fragment length')
            pending.extend(block); fragment += 1; fragmented = True
            if item['final']:
                records.append(loads_strict(bytes(pending)))
                pending.clear(); fragment = 0; fragmented = False
        else:
            require(not fragmented, 'Interleaved logical record')
            records.append(item)
    require(not fragmented and len(records) == expected_count, 'Truncated/extra logical records')
    for sequence, record in enumerate(records, 1):
        require(type(record) is dict and type(record.get('sequence')) is int and record['sequence'] == sequence, 'NDS logical sequence mismatch')
    return records


def parse_single_response(records, operation_id):
    require(len(records) == 4, 'Expected exactly one statement, row and response column')
    start, row, end, terminal = records
    exact(start, ('record', 'columns', 'statement', 'sequence'))
    require(start['record'] == 'result-start' and type(start['statement']) is int and start['statement'] == 1 and type(start['columns']) is list and len(start['columns']) == 1, 'Unexpected result start')
    column = start['columns'][0]
    exact(column, ('ordinal', 'name', 'type_oid', 'format', 'type_modifier'))
    require(type(column['ordinal']) is int and column['ordinal'] == 0 and _wire(column['name']) == 'response'
            and type(column['type_oid']) is int and column['type_oid'] == 3802 and type(column['format']) is int
            and column['format'] == 0 and type(column['type_modifier']) is int, 'Expected one JSONB response column')
    exact(row, ('record', 'values', 'statement', 'sequence'))
    require(row['record'] == 'row' and type(row['statement']) is int and row['statement'] == 1 and type(row['values']) is list and len(row['values']) == 1, 'Unexpected row')
    exact(end, ('record', 'command_tag', 'command_tuples', 'statement', 'sequence'))
    require(end['record'] == 'result-end' and type(end['statement']) is int and end['statement'] == 1 and _wire(end['command_tag']) == 'SELECT 1', 'Unexpected result end')
    tuples = end['command_tuples']
    require((type(tuples) is int and tuples == 1) or (type(tuples) is str and tuples == '1') or
            (type(tuples) is dict and _wire(tuples) == '1'), 'Unexpected command tuple count')
    exact(terminal, ('record', 'sql_outcome', 'commit_outcome', 'sequence'))
    require(terminal['record'] == 'output-end' and terminal['sql_outcome'] == 'succeeded' and terminal['commit_outcome'] == 'committed', 'Output terminal outcome not committed')
    return validate_result(loads_strict(_wire(row['values'][0])), operation_id)


@dataclass(frozen=True)
class Inspection:
    can_proceed: bool
    failed_predicates: tuple
    sql_outcome: str
    commit_outcome: str
    response: dict | None

    def as_dict(self):
        return {'can_proceed': self.can_proceed, 'failed_predicates': list(self.failed_predicates),
                'sql_outcome': self.sql_outcome, 'commit_outcome': self.commit_outcome, 'response': self.response,
                'recovery': 'No automatic retry. Inspect original session/transaction and operation before deliberate resubmission.'}


def inspect_result(receipt, pages, *, request_id, attempt_id, operation_id, hold_clear=False):
    """hold_clear must come from current trusted CNRH hold inspection, not actor JSON."""
    failures = []; response = None
    receipt = receipt if type(receipt) is dict else {}
    details = receipt.get('result') if type(receipt.get('result')) is dict else {}
    sql = details.get('sql_outcome', 'unknown'); commit = details.get('commit_outcome', 'unknown')
    for predicate, ok in (
        ('NDS request/attempt identity', receipt.get('request_id') == request_id and receipt.get('attempt_id') == attempt_id),
        ('NDS successful final outcome', receipt.get('outcome') == 'succeeded'),
        ('NDS quiescence', receipt.get('quiescent') is True),
        ('NDS diagnostics acceptable', receipt.get('diagnostics_ok') is True),
        ('SQL succeeded and commit observed', sql == 'succeeded' and commit == 'committed'),
        ('Current hold inspection explicitly clear', hold_clear is True)):
        if not ok:
            failures.append(predicate)
    try:
        raw = verify_attachment(details.get('output'), pages, request_id, attempt_id)
        records = logical_records(raw, details['output']['records'])
        response = parse_single_response(records, operation_id)
    except (ContractError, TypeError, KeyError) as error:
        failures.append('Complete typed result integrity: ' + str(error))
    if response is not None:
        accepted = response['status'] == 'applied' or (response['status'] == 'replayed' and response['original_status'] == 'applied')
        if not accepted:
            failures.append('Application progression requires applied or verified replay of applied')
    return Inspection(not failures, tuple(failures), sql, commit, response)
