"""Code-owned bearer capability for one exact receipt-import SQL operation.

Keys belong to the same trusted boundary as the importer database credential.
No key lookup, key generation, requester identity or network service is supplied.
"""
import hashlib
import hmac
import re

from .contracts import ContractError, canonical_bytes, digest_text, exact, loads_strict, validate_request

FORMAT = 'gnd.receipt-capability.v1'
OPERATION = 'gnd.receipt.import.v1'
VERSION = 'v1'
FIELDS = ('format', 'key_id', 'deployment_id', 'restore_id', 'configuration_sha256',
          'operation', 'version', 'body', 'signature')


class InvalidCapability(ValueError):
    """Untrusted proof is malformed, altered or bound to another deployment."""


class CapabilityUnavailable(RuntimeError):
    """Trusted key/configuration is unavailable; not an authorization verdict."""


class ReceiptCapability:
    def __init__(self, *, key, key_id, deployment_id, restore_id, configuration_sha256):
        if type(key) is not bytes or len(key) < 32:
            raise CapabilityUnavailable('Receipt capability key unavailable or invalid')
        if any(type(value) is not str or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}', value)
               for value in (key_id, deployment_id, restore_id)):
            raise CapabilityUnavailable('Receipt capability context unavailable or invalid')
        try:
            digest_text(configuration_sha256)
        except ContractError:
            raise CapabilityUnavailable('Receipt capability configuration identity invalid') from None
        self._key = key
        self.context = {'format': FORMAT, 'key_id': key_id, 'deployment_id': deployment_id,
            'restore_id': restore_id, 'configuration_sha256': configuration_sha256,
            'operation': OPERATION, 'version': VERSION}

    def _issue_from_owner(self, body):
        """Private issuer: invoked only inside FileOwner.trusted_evidence guard."""
        validate_request(body, 'receipt.import.v1')
        if len(canonical_bytes(body)) > 8192:
            raise ContractError('Receipt import exceeds inline body limit')
        payload = dict(self.context, body=loads_strict(canonical_bytes(body)))
        signature = hmac.new(self._key, canonical_bytes(payload), hashlib.sha256).hexdigest()
        return dict(payload, signature=signature)

    def verify(self, packet):
        """Return a detached exact body or a bounded nonsecret rejection.

        A packet is bearer authority, not authenticated caller identity. Runtime
        key availability was established separately by the constructor.
        """
        try:
            exact(packet, FIELDS)
            if any(packet[field] != value for field, value in self.context.items()):
                raise InvalidCapability('Receipt capability target mismatch')
            signature = digest_text(packet['signature'])
            validate_request(packet['body'], 'receipt.import.v1')
            if len(canonical_bytes(packet['body'])) > 8192:
                raise InvalidCapability('Receipt capability body exceeds bound')
            payload = {field: packet[field] for field in FIELDS if field != 'signature'}
            expected = hmac.new(self._key, canonical_bytes(payload), hashlib.sha256).hexdigest()
            if not hmac.compare_digest(expected, signature):
                raise InvalidCapability('Receipt capability signature mismatch')
            return loads_strict(canonical_bytes(packet['body']))
        except (ContractError, TypeError, KeyError, UnicodeError, RecursionError):
            raise InvalidCapability('Malformed receipt capability') from None
