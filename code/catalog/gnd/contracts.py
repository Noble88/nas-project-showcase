"""Strict raw JSON boundary and common GND contracts (stdlib only)."""
import json
import re
import uuid

API_VERSION = 'gnd.v1'
MUTATIONS = tuple(x + '.v1' for x in (
    'profile.register', 'environment.configure', 'organization.record',
    'reference.record', 'candidate.prepare', 'candidate.abandon', 'occurrence.prepare', 'occurrence.publish', 'assessment.record',
    'relation.record', 'relation.decide', 'receipt.import', 'admit.publish',
    'metadata.amend', 'withdraw.begin', 'withdraw.complete', 'readmit.publish',
    'derive.publish', 'retire'))
READS = tuple(x + '.v1' for x in (
    'inventory.search', 'item.context', 'relation.neighbors', 'assessment.queue',
    'candidate.inspect', 'operation.inspect', 'history.list', 'review.list'))
ERROR_CODES = ('revision_conflict', 'operation_identity_conflict', 'profile_conflict',
    'mandatory_requirement_unsatisfied', 'stale_assessment', 'invalid_endpoint',
    'transition_not_allowed', 'manifest_mismatch', 'placement_unverified',
    'shared_reference_conflict', 'cursor_stale')


class ContractError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise ContractError(message)


def exact(value, required, optional=()):
    require(type(value) is dict, 'Expected object')
    require(set(required) <= set(value) <= set(required) | set(optional),
            'Missing or unsupported fields: ' + ','.join(sorted(set(value) ^ set(required))))


def uuid_text(value):
    require(type(value) is str, 'UUID must be text')
    try:
        parsed = uuid.UUID(value)
    except (ValueError, AttributeError) as error:
        raise ContractError('Invalid UUID') from error
    require(str(parsed) == value, 'UUID must be canonical lowercase text')
    return value


def natural(value):
    require(type(value) is int and value >= 0, 'Expected nonnegative integer')
    return value


def digest_text(value):
    require(type(value) is str and re.fullmatch('[0-9a-f]{64}', value), 'Invalid SHA-256')
    return value


def _pairs(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'Duplicate JSON key: ' + key)
        result[key] = value
    return result


def _invalid_number(value):
    raise ContractError('Floats and nonfinite numbers are forbidden: ' + value)


def _walk(value, depth=0):
    require(depth <= 64, 'JSON nesting exceeds 64')
    if type(value) is dict:
        for key, child in value.items():
            require(type(key) is str, 'Object keys must be text')
            _walk(key, depth + 1)
            _walk(child, depth + 1)
    elif type(value) is list:
        for child in value:
            _walk(child, depth + 1)
    elif type(value) is str:
        try:
            value.encode('utf-8')
        except UnicodeError as error:
            raise ContractError('Invalid Unicode scalar') from error
    else:
        require(value is None or type(value) in (bool, int), 'Unsupported JSON value; exact numbers use strings')


def loads_strict(raw):
    require(type(raw) in (str, bytes), 'Raw JSON must be text or bytes')
    try:
        value = json.loads(raw.decode('utf-8') if type(raw) is bytes else raw,
                           object_pairs_hook=_pairs, parse_float=_invalid_number,
                           parse_constant=_invalid_number)
        _walk(value)
        return value
    except (ValueError, UnicodeError, RecursionError) as error:
        if isinstance(error, ContractError):
            raise
        raise ContractError('Malformed UTF-8 JSON: ' + str(error)) from error


def canonical_bytes(value):
    _walk(value)
    return json.dumps(value, sort_keys=True, ensure_ascii=False, allow_nan=False,
                      separators=(',', ':')).encode('utf-8')


def revision_map(value):
    require(type(value) is dict, 'Revisions must be object')
    for key, version in value.items():
        uuid_text(key)
        natural(version)


def action_name(action):
    require(type(action) is str, 'Action must be text')
    action = action.removeprefix('gnd.')
    require(action in MUTATIONS + READS, 'Unknown action')
    return action


def validate_request(value, action):
    action = action_name(action)
    if action in MUTATIONS:
        exact(value, ('api_version', 'operation_id', 'flow_id', 'expected_revisions', 'actor', 'input'))
        uuid_text(value['operation_id']); uuid_text(value['flow_id'])
        revision_map(value['expected_revisions'])
        exact(value['actor'], ('id', 'basis'))
        require(all(type(x) is str and x.strip() for x in value['actor'].values()), 'Actor id/basis required')
    else:
        exact(value, ('api_version', 'input'))
    require(value['api_version'] == API_VERSION, 'API version mismatch')
    require(type(value['input']) is dict, 'Input must be object')
    _walk(value)
    return value


def validate_result(value, operation_id=None, _original=False):
    exact(value, ('api_version', 'operation_id', 'status', 'data', 'revisions', 'generation',
                  'coverage', 'warnings', 'error'), ('original_status', 'original_result'))
    require(value['api_version'] == API_VERSION, 'API version mismatch')
    if value['operation_id'] is not None:
        uuid_text(value['operation_id'])
    require(value['operation_id'] == operation_id, 'Operation identity mismatch')
    require(value['status'] in ('applied', 'replayed', 'rejected', 'found'), 'Unknown result status')
    require(value['status'] in ('found', 'rejected') if operation_id is None else value['status'] != 'found',
            'Read/mutation result identity mismatch')
    require(type(value['data']) is dict and type(value['coverage']) is dict, 'Data/coverage must be objects')
    revision_map(value['revisions']); natural(value['generation'])
    require(type(value['warnings']) is list and all(type(x) is str for x in value['warnings']), 'Invalid warnings')
    error = value['error']
    if error is not None:
        exact(error, ('code', 'message', 'details'))
        require(error['code'] in ERROR_CODES and type(error['message']) is str and type(error['details']) is dict, 'Invalid error')
    require((error is not None) == (value['status'] == 'rejected'), 'Status/error mismatch')
    if value['status'] == 'replayed':
        require(not _original and 'original_status' in value and 'original_result' in value, 'Replay requires retained original result')
        original = validate_result(value['original_result'], operation_id, True)
        require(original['status'] in ('applied', 'rejected') and value['original_status'] == original['status'], 'Invalid original status')
        require(all(value[k] == original[k] for k in ('data', 'revisions', 'generation', 'coverage', 'warnings')), 'Replay differs from original result')
    else:
        require('original_status' not in value and 'original_result' not in value, 'Unexpected replay fields')
    _walk(value)
    return value
