"""Essential evidence, separate from optional bulky result transport."""
import hashlib
import json
import os
import re
from pathlib import Path


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=True, allow_nan=False).encode()


def input_hash(value):
    return hashlib.sha256(canonical(value)).hexdigest()


def sync_directory(path):
    # The NAS worker is POSIX: persist directory entries as well as file data.
    # Windows synthetic tests exercise file FlushFileBuffers via fsync; they
    # establish neither POSIX directory durability nor NAS power-loss behavior.
    if os.name == 'posix':
        descriptor = os.open(str(path), os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)


class DurableJournal:
    def __init__(self, root, request_id, attempt_id):
        for value in (request_id, attempt_id):
            if not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}', value):
                raise ValueError('Invalid execution identity')
        self.path = Path(root) / request_id / attempt_id
        self.root = Path(root)
        self.started = False

    def begin(self, request):
        if request.get('request_id') != self.path.parent.name or request.get('attempt_id') != self.path.name:
            raise ValueError('Journal/request identity mismatch')
        self.path.mkdir(parents=True, exist_ok=False)  # Existing attempt is inspected, never replayed.
        for directory in (self.path, self.path.parent, self.root, self.root.parent):
            sync_directory(directory)
        self.append({'event': 'intent', 'request': request, 'input_sha256': input_hash(request)})
        self.started = True

    def append(self, value):
        with (self.path / 'execution.jsonl').open('ab') as stream:
            stream.write(canonical(value) + b'\n')
            stream.flush()
            os.fsync(stream.fileno())
        sync_directory(self.path)

    def read(self):
        # Incomplete trailing evidence is an error, never silently discarded.
        raw = (self.path / 'execution.jsonl').read_bytes()
        if not raw.endswith(b'\n'):
            raise ValueError('Execution journal has an incomplete tail')
        return [json.loads(line) for line in raw.splitlines()]
