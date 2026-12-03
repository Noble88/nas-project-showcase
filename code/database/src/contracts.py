"""Shared versioned contract validation; no queue, filesystem or execution effects."""
import hashlib
import json
import math
import re

MAX_FRAME = 65536


class Rejected(ValueError):
    pass


class AdmissionBlocked(Rejected):
    """Valid work is waiting for coordinator capacity, not invalid instructions."""
    pass


def encoded(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=True, allow_nan=False)


def digest(value):
    return hashlib.sha256(encoded(value).encode()).hexdigest()


def check(condition, reason):
    if not condition:
        raise Rejected(reason)


def failure_scope(manifest):
    """Absence is the legacy operation policy; only workspace is opt-in."""
    check(type(manifest) is dict, 'Contract must be an object')
    if 'failure_scope' not in manifest:
        return 'operation'
    check(type(manifest['failure_scope']) is str and manifest['failure_scope'] == 'workspace',
          'Invalid failure scope')
    return 'workspace'


def identifier(value):
    check(type(value) is str and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}', value), 'Invalid identity')
    return value


def finite(value, low=0, high=86400):
    check(type(value) in (int, float) and math.isfinite(value) and low <= value <= high, 'Numeric bound violated')
    return value


def decode(raw):
    check(len(raw) <= MAX_FRAME, 'Message too large')
    def unique(pairs):
        result = {}
        for key, value in pairs:
            check(key not in result, 'Duplicate JSON field')
            result[key] = value
        return result
    def invalid_constant(value):
        raise Rejected('Nonfinite JSON number')
    return json.loads(raw, object_pairs_hook=unique, parse_constant=invalid_constant)


class Catalog:
    def __init__(self, manifests):
        self.items = {}
        for manifest in manifests:
            validate_manifest(manifest)
            operation = manifest['operation']
            check(operation not in self.items, 'Duplicate operation')
            self.items[operation] = decode(encoded(manifest))
        known = {m['workspace'] for m in self.items.values()}
        for m in self.items.values():
            affected = m.get('temporary_access', [])
            check(type(affected) is list, 'Affected workspaces must be a list')
            for workspace in affected:
                identifier(workspace)
            check(len(set(affected)) == len(affected), 'Duplicate affected workspace')
            check(set(affected) <= known and m['workspace'] not in affected,
                  'Access targets must be known other workspaces')

    def validate(self, instruction):
        check(type(instruction) is dict and set(instruction) == {'operation', 'version', 'inputs'}, 'Instruction fields differ from contract')
        identifier(instruction['operation'])
        check(instruction['operation'] in self.items, 'Operation unavailable')
        m = self.items[instruction['operation']]
        check(instruction['version'] == m['version'], 'Contract version unavailable')
        values = instruction['inputs']
        check(type(values) is dict, 'Inputs must be an object')
        specs = m.get('inputs', {})
        check(set(values) <= set(specs), 'Unrecognized input')
        for name, spec in specs.items():
            check(name in values or not spec.get('required', True), 'Missing input: ' + name)
            if name not in values:
                continue
            value = values[name]
            kind = spec['type']
            expected = {'string': (str,), 'integer': (int,), 'number': (int, float), 'boolean': (bool,), 'object': (dict,), 'array': (list,)}
            check(kind in expected and type(value) in expected[kind], 'Wrong input type: ' + name)
            if kind in ('number', 'integer'):
                check(math.isfinite(value), 'Nonfinite input')
                check(value >= spec.get('minimum', value) and value <= spec.get('maximum', value), 'Input outside bounds: ' + name)
            if kind == 'string':
                check(len(value) <= spec.get('max_length', 4096), 'Input text too long')
                if 'pattern' in spec:
                    check(re.fullmatch(spec['pattern'], value) is not None, 'Input format mismatch: ' + name)
            if 'enum' in spec:
                check(value in spec['enum'], 'Input outside choices: ' + name)
        check(len(encoded(instruction).encode()) <= MAX_FRAME // 2, 'Instruction too large')
        return m


def validate_manifest(manifest):
    """Single-manifest admission checks, independent of the live catalog."""
    failure_scope(manifest)
    identifier(manifest['operation'])
    identifier(manifest['workspace'])
    identifier(manifest['version'])
    finite(manifest['completion_seconds'], 0.001)
    check(type(manifest.get('inputs', {})) is dict, 'Input declaration must be an object')
    affected = manifest.get('temporary_access', [])
    check(type(affected) is list, 'Affected workspaces must be a list')
    for workspace in affected:
        identifier(workspace)
    check(len(set(affected)) == len(affected), 'Duplicate affected workspace')
    check(manifest['workspace'] not in affected, 'Access targets must be other workspaces')


def receipt(value):
    required = {'request_id', 'attempt_id', 'outcome', 'quiescent', 'effects'}
    allowed = required | {'error', 'result', 'successor', 'diagnostics_ok', 'diagnostic_errors'}
    check(type(value) is dict and required <= set(value) <= allowed, 'Malformed receipt fields')
    identifier(value['request_id']); identifier(value['attempt_id'])
    check(value['outcome'] in ('succeeded', 'invalid', 'rejected', 'failed'), 'Unknown terminal outcome')
    check(type(value['quiescent']) is bool, 'Missing quiescence declaration')
    check(type(value['effects']) is dict, 'Effects must be an object')
    check(type(value.get('diagnostics_ok', True)) is bool, 'Invalid diagnostic coverage')
    if 'diagnostic_errors' in value:
        errors = value['diagnostic_errors']
        check(type(errors) is list and len(errors) <= 2, 'Invalid diagnostic errors')
        check(not errors or value.get('diagnostics_ok') is False, 'Diagnostic coverage contradicts errors')
        for error in errors:
            check(type(error) is dict and set(error) == {'source', 'stage', 'reason'}, 'Invalid diagnostic error fields')
            identifier(error['source'])
            check(error['stage'] in ('start', 'finish'), 'Invalid diagnostic stage')
            check(type(error['reason']) is str and len(error['reason']) <= 1024, 'Invalid diagnostic error reason')
    if 'error' in value:
        check(type(value['error']) is str and len(value['error']) <= 4096, 'Invalid error text')
    if value['outcome'] in ('succeeded', 'invalid', 'rejected'):
        check(value['quiescent'], 'Success/rejection cannot leave worker active')
    if value['outcome'] in ('invalid', 'rejected'):
        check(not value['effects'], 'Rejection must confirm no effects')
    check(len(encoded(value).encode()) <= MAX_FRAME, 'Receipt too large')
    return decode(encoded(value))
