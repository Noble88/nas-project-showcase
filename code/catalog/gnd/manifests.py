"""Canonical manifest/receipt checks. Validation is not trusted file observation."""
import hashlib
import re
import unicodedata
from .contracts import canonical_bytes, digest_text, exact, natural, require, uuid_text


def locator(value, registered_roots=None):
    exact(value, ('root_id', 'relative_path'))
    root, path = value['root_id'], value['relative_path']
    require(type(root) is str and re.fullmatch('[A-Za-z0-9_-]+', root), 'Invalid root id')
    if registered_roots is not None:
        require(root in registered_roots, 'Unregistered root')
    require(type(path) is str and path and '\\' not in path and ':' not in path and '\x00' not in path, 'Unsafe relative path')
    parts = path.split('/')
    require(all(p and p not in ('.', '..') and p == p.rstrip(' .') and not any(ord(c) < 32 or c in '<>"|?*' for c in p) for p in parts), 'Unsafe path component')
    require(not any(re.fullmatch(r'(?i)(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\..*)?', p) for p in parts), 'Reserved path component')
    return root, unicodedata.normalize('NFC', unicodedata.normalize('NFC', path).casefold())


def validate_manifest(value, registered_roots=None):
    exact(value, ('format', 'candidate_id', 'flow_id', 'item_id', 'revision_id', 'profile_set_id', 'environment_id', 'members'), ('revision_no',))
    require(value['format'] == 'gnd.manifest.v1', 'Manifest format mismatch')
    for field in ('candidate_id', 'flow_id', 'item_id', 'revision_id', 'profile_set_id', 'environment_id'):
        uuid_text(value[field])
    if 'revision_no' in value:
        require(natural(value['revision_no']) > 0, 'Revision number must be positive')
    require(type(value['members']) is list and value['members'], 'Manifest members required')
    keys = set(); paths = {'source': set(), 'destination': set()}
    for member in value['members']:
        exact(member, ('key', 'kind', 'source', 'destination', 'required'),
              ('sha256', 'byte_length', 'child_item_id', 'child_revision_id', 'shortcut_target_id',
               'source_occurrence_id', 'source_occurrence_version'))
        require(type(member['key']) is str and member['key'] and member['key'] not in keys, 'Duplicate or invalid member key')
        keys.add(member['key'])
        require(member['kind'] in ('file', 'directory', 'shortcut') and type(member['required']) is bool, 'Invalid member kind/required')
        if member['kind'] == 'file':
            require('sha256' in member and 'byte_length' in member, 'File requires byte identity')
            digest_text(member['sha256']); natural(member['byte_length'])
            require(not any(k in member for k in ('child_item_id', 'child_revision_id', 'shortcut_target_id')), 'File has conflicting target')
        elif member['kind'] == 'directory':
            require('child_item_id' in member and 'child_revision_id' in member, 'Directory requires exact child binding')
            require(not any(k in member for k in ('sha256', 'byte_length', 'shortcut_target_id')), 'Directory has conflicting target')
        else:
            require(all(k in member for k in ('shortcut_target_id', 'sha256', 'byte_length')),
                    'Managed shortcut requires supplied byte identity and catalog target')
            digest_text(member['sha256']); natural(member['byte_length'])
            require(not any(k in member for k in ('child_item_id', 'child_revision_id')), 'Shortcut has conflicting child target')
        require(('source_occurrence_id' in member) == ('source_occurrence_version' in member),
                'Source occurrence identity/version must be paired')
        if 'source_occurrence_id' in member:
            uuid_text(member['source_occurrence_id'])
            require(natural(member['source_occurrence_version']) > 0, 'Source occurrence version must be positive')
        for field in ('child_item_id', 'child_revision_id', 'shortcut_target_id'):
            if field in member:
                uuid_text(member[field])
        for side in paths:
            key = locator(member[side], registered_roots)
            require(key not in paths[side], 'Duplicate normalized ' + side + ' path')
            paths[side].add(key)
    canonical_bytes(value)
    return value


def manifest_digest(value):
    validate_manifest(value)
    return hashlib.sha256(canonical_bytes(value)).hexdigest()


def receipt_digest(value):
    return hashlib.sha256(canonical_bytes({k: v for k, v in value.items() if k != 'evidence_sha256'})).hexdigest()


def validate_receipt(value, manifest=None):
    exact(value, ('format', 'receipt_id', 'candidate_id', 'flow_id', 'manifest_sha256', 'reservation_id',
                  'reservation_generation', 'state', 'members', 'evidence_sha256'))
    require(value['format'] == 'gnd.file-receipt.v1', 'Receipt format mismatch')
    for field in ('receipt_id', 'candidate_id', 'flow_id', 'reservation_id'):
        uuid_text(value[field])
    digest_text(value['manifest_sha256']); digest_text(value['evidence_sha256'])
    require(natural(value['reservation_generation']) > 0, 'Reservation generation must be positive')
    require(value['state'] in ('placed', 'withdrawn', 'partial'), 'Invalid receipt state')
    require(type(value['members']) is list and value['members'], 'Receipt members must be nonempty list')
    keys = set()
    for member in value['members']:
        exact(member, ('key', 'outcome', 'sha256', 'byte_length'),
              ('source', 'destination', 'error', 'disposition', 'copy_verified', 'occurrence_id', 'occurrence_version'))
        require(type(member['key']) is str and member['key'] and member['key'] not in keys, 'Invalid receipt member key')
        keys.add(member['key'])
        require(member['outcome'] in ('complete', 'partial', 'failed'), 'Invalid member outcome')
        if member['sha256'] is not None:
            digest_text(member['sha256'])
        if member['byte_length'] is not None:
            natural(member['byte_length'])
        for side in ('source', 'destination'):
            if side in member:
                locator(member[side])
        if 'error' in member:
            require(type(member['error']) is str, 'Receipt error must be text')
        if 'disposition' in member:
            require(value['state'] == 'withdrawn' and member['disposition'] in ('removed', 'retained_shared')
                    and member.get('copy_verified') is True, 'Invalid withdrawal disposition')
        if 'copy_verified' in member:
            require(value['state'] == 'withdrawn' and type(member['copy_verified']) is bool, 'Invalid withdrawal copy verification')
        if value['state'] == 'withdrawn':
            require(member.get('disposition') in ('removed', 'retained_shared') and member.get('copy_verified') is True,
                    'Withdrawn receipt requires verified disposition for every member')
        require(('occurrence_id' in member) == ('occurrence_version' in member),
                'Withdrawal occurrence identity/version must be paired')
        if 'occurrence_id' in member:
            require(value['state'] == 'withdrawn', 'Occurrence binding is only valid for withdrawn receipt')
            uuid_text(member['occurrence_id'])
            require(natural(member['occurrence_version']) > 0, 'Withdrawal occurrence version must be positive')
    require(value['evidence_sha256'] == receipt_digest(value), 'Receipt digest mismatch')
    if value['state'] != 'partial':
        require(all(m['outcome'] == 'complete' for m in value['members']), 'Complete receipt contains incomplete member')
    if manifest is not None:
        validate_manifest(manifest)
        require(value['candidate_id'] == manifest['candidate_id'] and value['flow_id'] == manifest['flow_id']
                and value['manifest_sha256'] == manifest_digest(manifest), 'Receipt manifest binding mismatch')
        require(keys == {m['key'] for m in manifest['members']}, 'Receipt membership mismatch')
        observed = {m['key']: m for m in value['members']}
        for expected in manifest['members']:
            actual = observed[expected['key']]
            if expected['kind'] in ('file', 'shortcut') and actual['outcome'] == 'complete':
                require(all(actual[k] == expected[k] for k in ('sha256', 'byte_length')), 'Receipt byte identity mismatch')
    return value


def validate_withdrawal_context(value):
    exact(value, ('format', 'case_id', 'flow_id', 'item_ids', 'generation', 'revisions', 'context', 'shared_dependencies'), ('state',))
    require(value['format'] == 'gnd.withdrawal-context.v1', 'Withdrawal context format mismatch')
    uuid_text(value['case_id']); uuid_text(value['flow_id'])
    require(type(value['item_ids']) is list and value['item_ids'], 'Withdrawal item identities required')
    for identity in value['item_ids']:
        uuid_text(identity)
    require(len(value['item_ids']) == len(set(value['item_ids'])), 'Duplicate withdrawal item identity')
    natural(value['generation'])
    from .contracts import revision_map
    revision_map(value['revisions'])
    require(type(value['context']) is dict and type(value['shared_dependencies']) is list and
            all(type(x) is dict for x in value['shared_dependencies']), 'Invalid withdrawal context')
    if 'state' in value:
        require(value['state'] in ('pending', 'complete'), 'Invalid withdrawal context state')
    canonical_bytes(value)
    return value
