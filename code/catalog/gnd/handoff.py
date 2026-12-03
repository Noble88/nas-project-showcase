"""Shared handoff: ordinary caller supplies identities, trusted importer observes."""
from .contracts import ContractError, canonical_bytes, validate_request
from .manifests import validate_manifest, validate_receipt, manifest_digest
from datetime import datetime, timedelta


def prepare_placement(owner, manifest, *, candidate_body, publication_body, envelope_builder, directory_guard=None):
    """Preflight the real encoded envelope before reserving or writing files.

    The caller provides the actual existing CNRH envelope constructor. A future
    receipt import must additionally preflight its own complete envelope.
    """
    return _prepare_fixed_placement(owner, manifest, candidate_body=candidate_body,
        publication_body=publication_body, envelope_builder=envelope_builder, directory_guard=directory_guard,
        preparation='candidate.prepare.v1', publication='admit.publish.v1')


def prepare_occurrence_placement(owner, manifest, *, candidate_body, publication_body,
                                 envelope_builder, directory_guard=None):
    """Preflight one fixed same-revision extra placement before owner effects.

    Complete source occurrence identities/versions belong to the immutable
    manifest; SQL independently checks their current published ownership.
    """
    for member in manifest['members']:
        if not {'source_occurrence_id', 'source_occurrence_version'} <= set(member):
            raise ContractError('Extra placement requires exact source occurrence identity/version for every member')
    return _prepare_fixed_placement(owner, manifest, candidate_body=candidate_body,
        publication_body=publication_body, envelope_builder=envelope_builder, directory_guard=directory_guard,
        preparation='occurrence.prepare.v1', publication='occurrence.publish.v1')


def _prepare_fixed_placement(owner, manifest, *, candidate_body, publication_body, envelope_builder,
                             directory_guard, preparation, publication):
    # The two public entrypoints choose these constants. Requests never select
    # an arbitrary operation or constructor at this boundary.
    from .client import prepare_request
    validate_manifest(manifest)
    validate_request(candidate_body, preparation)
    validate_request(publication_body, publication)
    if candidate_body['flow_id'] != manifest['flow_id'] or publication_body['flow_id'] != manifest['flow_id']:
        raise ContractError('Manifest/publication flow mismatch')
    if candidate_body['input'].get('manifest') != manifest:
        raise ContractError('Candidate preflight must contain the exact complete manifest')
    if candidate_body['input'].get('manifest_sha256') != manifest_digest(manifest):
        raise ContractError('Candidate preflight digest must bind the exact complete manifest')
    if publication_body['input'].get('candidate_id') != manifest['candidate_id']:
        raise ContractError('Publication candidate identity mismatch')
    prepared_candidate = prepare_request(preparation, candidate_body, envelope_builder)
    prepared = prepare_request(publication, publication_body, envelope_builder)
    reservation = owner.reserve(manifest, directory_guard=directory_guard)
    return {'reservation': reservation, 'prepared_publication': prepared,
            'prepared_candidate': prepared_candidate,
            'manifest_sha256': manifest_digest(manifest)}


def _body_from_evidence(proof, *, operation_id, expected_revisions, actor, verified_at):
    """Pure assembly; the owner persists it under its guard before returning."""
    receipt = proof['receipt']
    validate_receipt(receipt, proof['manifest'] if receipt['state'] != 'withdrawn' else None)
    if not isinstance(verified_at, str) or not verified_at.endswith('Z'):
        raise ContractError('Trusted observation timestamp must be UTC text')
    try:
        parsed = datetime.fromisoformat(verified_at)
    except ValueError:
        raise ContractError('Trusted observation timestamp must be UTC text') from None
    if parsed.utcoffset() != timedelta(0):
        raise ContractError('Trusted observation timestamp must be UTC text')
    body = {'api_version': 'gnd.v1', 'operation_id': operation_id,
            'flow_id': receipt['flow_id'], 'expected_revisions': expected_revisions,
            'actor': actor, 'input': {'receipt': receipt,
                'provenance': {'evidence_ref': proof['evidence_ref'],
                    'authorization_token': proof['authorization']['token'], 'verified_at': verified_at},
                'authorization': proof['authorization']}}
    if receipt['state'] == 'withdrawn':
        body['input']['provenance']['case_id'] = proof['case_id']
        body['input']['provenance']['original_manifest_sha256'] = proof['original_manifest_sha256']
        body['input']['provenance']['withdrawal_manifest'] = proof['withdrawal_manifest']
    validate_request(body, 'receipt.import.v1')
    if len(canonical_bytes(body)) > 8192:
        raise ContractError('Receipt import exceeds inline body limit')
    return body


def receipt_import_capability(owner, *, reservation_id, receipt_id, operation_id,
                              expected_revisions, actor, verified_at, capability,
                              disposition_guard=None, directory_guard=None, envelope_builder=None, _fault=None):
    """Private trusted-owner use: persist the full signed body before delivery.

    Ordinary requesters only receive/use the returned bearer packet. The key,
    signer and evidence directory must be inaccessible to those requesters.
    Reissuing an existing exact operation returns its original timestamp/body.
    """
    packet = owner.trusted_evidence(reservation_id, receipt_id,
        disposition_guard=disposition_guard, directory_guard=directory_guard, _capability=capability,
        _import_request={'operation_id': operation_id, 'expected_revisions': expected_revisions,
                         'actor': actor, 'verified_at': verified_at}, _fault=_fault)['capability']
    if envelope_builder is not None:
        from .client import ENVELOPE_LIMIT
        encoded = envelope_builder({'capability': packet})
        if type(encoded) is not bytes or len(encoded) > ENVELOPE_LIMIT:
            raise ContractError('Receipt capability actual envelope unavailable or oversized')
    return packet


def receipt_import_body(owner, **kwargs):
    """Retained helper returns the exact persistently issued six-field body."""
    return receipt_import_capability(owner, **kwargs)['body']


def verify_handoff(receipt, manifest):
    validate_receipt(receipt, manifest)
    if receipt['state'] != 'placed' or any(member['outcome'] != 'complete' for member in receipt['members']):
        raise ContractError('Placement is partial/unpublished; inspect exact owner journal')
    return receipt
