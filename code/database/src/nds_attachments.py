"""Log-owned, create-only NDS attachments. Capture status is not SQL outcome.

Logical records have no total size limit. Oversized JSON records are represented
by ordered base64 record-fragment lines; concatenating decoded data reconstructs
the original UTF-8 JSON record. Readers expose bounded bytes, never paths.
The configured root must be private to the logging/worker identities.
"""
import base64
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import uuid

from contracts import check, decode, encoded, identifier

PAGE_BYTES = 8192
FRAGMENT_BYTES = 4096
FORMAT = 'nds-jsonl-1'


def _safe(path, directory=False):
    info = path.lstat()
    check(not stat.S_ISLNK(info.st_mode) and not (getattr(info, 'st_file_attributes', 0) & 0x400),
          'Attachment symlink/reparse path refused')
    check(stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode), 'Unsafe attachment path type')
    if not directory:
        check(info.st_nlink == 1, 'Attachment hard link refused')
    return info


def _directories(path, create=False):
    # Do not resolve first: resolving would hide a configured symlink.
    path = Path(os.path.abspath(str(path)))
    for component in reversed((path,) + tuple(path.parents)):
        if create and not component.exists():
            try:
                component.mkdir(mode=0o700)
            except FileExistsError:
                pass
        _safe(component, directory=True)
    return path


def _open(path, flags):
    _directories(path.parent)
    fd = os.open(str(path), flags | getattr(os, 'O_NOFOLLOW', 0) | getattr(os, 'O_BINARY', 0), 0o600)
    try:
        info = _safe(path)
        actual = os.fstat(fd)
        check((info.st_dev, info.st_ino) == (actual.st_dev, actual.st_ino), 'Attachment path changed')
        return os.fdopen(fd, 'r+b' if flags & os.O_RDWR else ('wb' if flags & os.O_WRONLY else 'rb'), buffering=0)
    except BaseException:
        os.close(fd)
        raise


def _write_all(stream, data, observed=None):
    view = memoryview(data)
    while view:
        count = stream.write(view)
        check(type(count) is int and 0 < count <= len(view), 'Attachment write made no progress')
        if observed:
            observed(view[:count])
        view = view[count:]


def _sync_directory(path):
    if os.name != 'nt':
        fd = os.open(str(path), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


@contextmanager
def _locked(path):
    with _open(path/'write.lock', os.O_RDWR) as stream:
        if os.name == 'nt':
            import msvcrt
            msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(stream.fileno(), fcntl.LOCK_EX)
        yield


def _json_chunks(value, depth=0):
    """Avoid a second full-size encoding of a large cell or binary value."""
    check(depth <= 64, 'Attachment record nesting exceeds bound')
    if isinstance(value, str):
        yield b'"'
        for offset in range(0, len(value), 1024):
            yield json.dumps(value[offset:offset+1024], ensure_ascii=True)[1:-1].encode('ascii')
        yield b'"'
    elif isinstance(value, (bytes, bytearray, memoryview)):
        yield b'{"encoding":"base64","data":"'
        for offset in range(0, len(value), 3072):
            yield base64.b64encode(value[offset:offset+3072])
        yield b'"}'
    elif type(value) is dict:
        yield b'{'
        for index, (key, item) in enumerate(value.items()):
            check(type(key) is str, 'JSON record keys must be strings')
            if index:
                yield b','
            yield from _json_chunks(key, depth+1)
            yield b':'
            yield from _json_chunks(item, depth+1)
        yield b'}'
    elif type(value) in (list, tuple):
        yield b'['
        for index, item in enumerate(value):
            if index:
                yield b','
            yield from _json_chunks(item, depth+1)
        yield b']'
    else:
        check(value is None or type(value) in (int, float, bool), 'Unsupported JSON record value')
        yield json.dumps(value, allow_nan=False, separators=(',', ':')).encode('ascii')


class OutputWriter:
    def __init__(self, store, descriptor, stream):
        self.store, self.descriptor, self.stream = store, descriptor, stream
        self.digest = hashlib.sha256()
        self.size = 0
        self.records = 0
        self.failed = False
        self.closed = False

    def _observed(self, data):
        self.digest.update(data)
        self.size += len(data)

    def _line(self, raw):
        _write_all(self.stream, raw+b'\n', self._observed)

    def emit(self, record):
        check(not self.closed and not self.failed, 'Attachment writer is closed or failed')
        check(type(record) is dict, 'Output record must be an object')
        pending = bytearray()
        fragment = 0
        try:
            for chunk in _json_chunks(record):
                pending.extend(chunk)
                while len(pending) > FRAGMENT_BYTES:
                    data = bytes(pending[:FRAGMENT_BYTES]); del pending[:FRAGMENT_BYTES]
                    self._line(encoded({'type':'record-fragment','record':self.records,'fragment':fragment,
                                        'final':False,'data':base64.b64encode(data).decode('ascii')}).encode('ascii'))
                    fragment += 1
            if fragment:
                self._line(encoded({'type':'record-fragment','record':self.records,'fragment':fragment,
                                    'final':True,'data':base64.b64encode(pending).decode('ascii')}).encode('ascii'))
            else:
                self._line(bytes(pending))
            self.records += 1
        except BaseException:
            self.failed = True
            raise

    def finalize(self, status='complete'):
        check(not self.closed, 'Attachment already finalized/closed')
        check(status in ('complete', 'partial'), 'Invalid capture status')
        check(status != 'complete' or not self.failed, 'Failed capture cannot be complete')
        try:
            self.stream.flush(); os.fsync(self.stream.fileno())
            descriptor = dict(self.descriptor, status=status, bytes=self.size,
                              sha256=self.digest.hexdigest(), records=self.records)
            self.store._publish(descriptor)
            return descriptor
        finally:
            self.closed = True
            self.stream.close()

    def close(self):
        if not self.closed:
            self.closed = True
            self.stream.close()  # No manifest: the prefix remains explicitly missing finalization.


class AttachmentStore:
    def __init__(self, root):
        self.root = Path(os.path.abspath(str(root)))

    def _path(self, attachment_id):
        check(type(attachment_id) is str and re.fullmatch(r'att-[0-9a-f]{32}', attachment_id), 'Invalid attachment identity')
        _directories(self.root)
        path = self.root / attachment_id
        _safe(path, directory=True)
        return path

    def _reference(self, ref, request_id, attempt_id=None):
        identifier(request_id)
        if attempt_id is not None:
            identifier(attempt_id)
        if type(ref) is dict:
            check(ref.get('request_id', request_id) == request_id, 'Attachment request scope mismatch')
            check(ref.get('attempt_id', attempt_id) in (None, attempt_id), 'Attachment attempt scope mismatch')
            ref = ref.get('attachment_id')
        return self._path(ref)

    def _read_json(self, path):
        with _open(path, os.O_RDONLY) as stream:
            raw = stream.read(8193)
        check(len(raw) <= 8192, 'Attachment metadata exceeds bound')
        return decode(raw)

    def _identity(self, ref, request_id, attempt_id=None, kind=None):
        path = self._reference(ref, request_id, attempt_id)
        value = self._read_json(path/'identity.json')
        check(value['attachment_id'] == path.name and value['request_id'] == request_id, 'Attachment identity mismatch')
        check(value['attempt_id'] is None or value['attempt_id'] == attempt_id, 'Attachment attempt mismatch')
        check(kind is None or value['kind'] == kind, 'Wrong attachment kind')
        return path, value

    def _begin(self, request_id, attempt_id, kind):
        identifier(request_id)
        if attempt_id is not None:
            identifier(attempt_id)
        _directories(self.root, create=True)
        attachment_id = 'att-' + uuid.uuid4().hex
        path = self.root/attachment_id
        path.mkdir(mode=0o700)
        value = {'attachment_id':attachment_id,'request_id':request_id,'attempt_id':attempt_id,
                 'kind':kind,'format':FORMAT if kind == 'output' else 'utf8-script-1'}
        with _open(path/'identity.json', os.O_WRONLY|os.O_CREAT|os.O_EXCL) as stream:
            _write_all(stream, encoded(value).encode('ascii')); os.fsync(stream.fileno())
        with _open(path/'write.lock', os.O_WRONLY|os.O_CREAT|os.O_EXCL) as stream:
            _write_all(stream, b'0'); os.fsync(stream.fileno())
        data = _open(path/'data', os.O_WRONLY|os.O_CREAT|os.O_EXCL)
        _sync_directory(path); _sync_directory(self.root)
        return value, data

    def begin_output(self, request_id, attempt_id):
        identifier(attempt_id)
        descriptor, stream = self._begin(request_id, attempt_id, 'output')
        return OutputWriter(self, descriptor, stream)

    def _publish(self, descriptor):
        path = self._path(descriptor['attachment_id'])
        # The terminal manifest is the sole publication marker; never replace it.
        check(not (path/'manifest.json').exists(), 'Attachment manifest already exists')
        partial = path/'manifest.partial'
        with _open(partial, os.O_WRONLY|os.O_CREAT|os.O_EXCL) as stream:
            _write_all(stream, encoded(descriptor).encode('ascii')); os.fsync(stream.fileno())
        if os.name == 'nt':
            os.rename(str(partial), str(path/'manifest.json'))
        else:
            os.link(str(partial), str(path/'manifest.json')); partial.unlink()
        _sync_directory(path)

    def info(self, ref, request_id, attempt_id=None, kind='output'):
        path, identity = self._identity(ref, request_id, attempt_id, kind)
        if not (path/'manifest.json').exists():
            return dict(identity, status='missing', finalized=False, integrity='not-verified', reason='Missing finalization')
        result = self._read_json(path/'manifest.json')
        check(all(result.get(k) == v for k, v in identity.items()), 'Manifest identity mismatch')
        check(result['status'] in ('complete','partial') and type(result['bytes']) is int and result['bytes'] >= 0,
              'Invalid attachment manifest')
        check(type(result['sha256']) is str and re.fullmatch('[0-9a-f]{64}', result['sha256']), 'Invalid attachment digest')
        if type(ref) is dict:
            check(all(ref.get(k, result[k]) == result[k] for k in ('bytes','sha256','kind','format')),
                  'Captured attachment content identity mismatch')
        check(_safe(path/'data').st_size == result['bytes'], 'Attachment truncated or extended')
        # Capture finalization and retained-content verification are separate.
        # Raw pages carry chunk digests; consumers must verify the pinned total
        # digest after exhausting all pages before treating the data as verified.
        return dict(result, finalized=True, integrity='not-verified')

    def read(self, ref, request_id, attempt_id=None, offset=0, limit=PAGE_BYTES):
        check(type(offset) is int and offset >= 0 and type(limit) is int and 1 <= limit <= PAGE_BYTES, 'Invalid attachment page')
        info = self.info(ref, request_id, attempt_id)
        check(info['status'] != 'missing', 'Attachment missing finalization')
        check(offset <= info['bytes'], 'Attachment offset beyond end')
        with _open(self._path(info['attachment_id'])/'data', os.O_RDONLY) as stream:
            stream.seek(offset); block = stream.read(min(limit, info['bytes']-offset))
        check(len(block) == min(limit, info['bytes']-offset), 'Attachment truncated during read')
        return dict(info, offset=offset, next_offset=offset+len(block), eof=offset+len(block)==info['bytes'],
                    data=base64.b64encode(block).decode('ascii'), chunk_sha256=hashlib.sha256(block).hexdigest())

    def begin_input(self, request_id):
        value, stream = self._begin(request_id, None, 'input')
        stream.close()
        return value

    def append_input(self, ref, request_id, offset, data):
        check(type(offset) is int and offset >= 0 and isinstance(data, bytes) and 0 < len(data) <= PAGE_BYTES, 'Invalid input chunk')
        path, identity = self._identity(ref, request_id, kind='input')
        with _locked(path):
            check(not (path/'manifest.json').exists(), 'Input already immutable')
            with _open(path/'data', os.O_RDWR) as stream:
                check(os.fstat(stream.fileno()).st_size == offset, 'Input cursor mismatch')
                stream.seek(offset); _write_all(stream, data); os.fsync(stream.fileno())
        return dict(identity, next_offset=offset+len(data))

    def finalize_input(self, ref, request_id, expected_bytes, expected_sha256):
        path, identity = self._identity(ref, request_id, kind='input')
        with _locked(path):
            return self._finalize_input(path, identity, expected_bytes, expected_sha256)

    def _finalize_input(self, path, identity, expected_bytes, expected_sha256):
        check(not (path/'manifest.json').exists(), 'Input already immutable')
        check(type(expected_bytes) is int and expected_bytes >= 0, 'Invalid input size')
        check(type(expected_sha256) is str and re.fullmatch('[0-9a-f]{64}', expected_sha256), 'Invalid input digest')
        digest = hashlib.sha256(); size = 0
        # UTF-8 is checked incrementally, including multibyte page boundaries.
        import codecs
        utf8 = codecs.getincrementaldecoder('utf-8')()
        with _open(path/'data', os.O_RDONLY) as stream:
            while True:
                block = stream.read(PAGE_BYTES)
                if not block:
                    break
                digest.update(block); size += len(block); utf8.decode(block)
            utf8.decode(b'', final=True)
        check(size == expected_bytes and digest.hexdigest() == expected_sha256, 'Input content identity mismatch')
        result = dict(identity, status='complete', bytes=size, sha256=digest.hexdigest())
        self._publish(result)
        return result

    @contextmanager
    def resolve_input(self, ref, request_id, attempt_id=None):
        info = self.info(ref, request_id, attempt_id, kind='input')
        check(info['status'] == 'complete', 'Input is not finalized')
        # Copy into an anonymous temporary file while verifying: the executing
        # reader sees the verified snapshot even if the retained file changes.
        import tempfile
        with tempfile.TemporaryFile(mode='w+b') as snapshot:
            digest = hashlib.sha256(); size = 0
            with _open(self._path(info['attachment_id'])/'data', os.O_RDONLY) as stream:
                while True:
                    block = stream.read(PAGE_BYTES)
                    if not block:
                        break
                    digest.update(block); size += len(block); _write_all(snapshot, block)
            check(size == info['bytes'] and digest.hexdigest() == info['sha256'], 'Input content verification failed')
            snapshot.seek(0)
            yield snapshot
