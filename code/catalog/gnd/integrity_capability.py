"""Dedicated integrity bearer; its key is never the receipt-import key."""
import hashlib
import hmac
import re
from datetime import datetime

from .capabilities import InvalidCapability, CapabilityUnavailable
from .contracts import ContractError, canonical_bytes, exact, uuid_text, digest_text, loads_strict
from .manifests import locator

OPERATION='gnd.integrity.check.v1'
BODY_FIELDS=('report_id','issued_at','item_id','revision_id','member_key','occurrence_id',
             'occurrence_version','verification_id','trigger_ref','trigger_sha256')
IDENTITY_FIELDS=('system_identifier','timeline','history_epoch','database','database_oid')


def validate_body(body):
    exact(body,BODY_FIELDS)
    for field in ('report_id','item_id','revision_id','occurrence_id','verification_id'):uuid_text(body[field])
    if type(body['occurrence_version']) is not int or body['occurrence_version']<=0:
        raise ContractError('Positive occurrence version required')
    if type(body['member_key']) is not str or not 1<=len(body['member_key'])<=128:
        raise ContractError('Bounded exact member key required')
    if type(body['issued_at']) is not str or not re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z',body['issued_at']):
        raise ContractError('Exact UTC issuance timestamp required')
    try:datetime.strptime(body['issued_at'],'%Y-%m-%dT%H:%M:%S.%fZ')
    except ValueError:raise ContractError('Valid UTC issuance timestamp required') from None
    locator(body['trigger_ref']);digest_text(body['trigger_sha256'])
    if len(canonical_bytes(body))>8192:raise ContractError('Integrity body exceeds bound')
    return body


class IntegrityCapability:
    def __init__(self,*,key,key_id,deployment_id,restore_id,configuration_sha256,database_identity):
        if type(key) is not bytes or len(key)<32:raise CapabilityUnavailable('Integrity key unavailable')
        if any(type(v) is not str or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}',v)
               for v in (key_id,deployment_id,restore_id)):
            raise CapabilityUnavailable('Integrity context unavailable')
        try:
            digest_text(configuration_sha256);exact(database_identity,IDENTITY_FIELDS)
            if (any(type(database_identity[k]) is not str or not 1<=len(database_identity[k])<=128
                    for k in ('system_identifier','history_epoch','database','database_oid'))
                or type(database_identity['timeline']) is not int or database_identity['timeline']<=0
                or database_identity['history_epoch']!=restore_id):
                raise ContractError('Integrity database context differs')
        except (ContractError,TypeError):raise CapabilityUnavailable('Integrity identity unavailable') from None
        self._key=key
        self.context=loads_strict(canonical_bytes(dict(format='gnd.integrity-capability.v1',key_id=key_id,
            deployment_id=deployment_id,restore_id=restore_id,configuration_sha256=configuration_sha256,
            database_identity=database_identity,operation=OPERATION,version='v1')))

    def _issue_from_owner(self,body):
        validate_body(body)
        payload=dict(self.context,body=loads_strict(canonical_bytes(body)))
        return dict(payload,signature=hmac.new(self._key,canonical_bytes(payload),hashlib.sha256).hexdigest())

    def verify(self,packet):
        try:
            exact(packet,tuple(self.context)+('body','signature'))
            if any(packet[k]!=v for k,v in self.context.items()):raise InvalidCapability('Integrity target mismatch')
            validate_body(packet['body']);signature=digest_text(packet['signature'])
            payload={k:v for k,v in packet.items() if k!='signature'}
            expected=hmac.new(self._key,canonical_bytes(payload),hashlib.sha256).hexdigest()
            if not hmac.compare_digest(signature,expected):raise InvalidCapability('Integrity signature mismatch')
            return loads_strict(canonical_bytes(packet['body']))
        except (ContractError,TypeError,KeyError,UnicodeError,RecursionError):
            raise InvalidCapability('Malformed integrity capability') from None
