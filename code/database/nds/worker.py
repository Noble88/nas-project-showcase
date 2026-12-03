"""Modern interpreter entry point; secrets stay in private nds-config.json."""
import argparse
import json
import hashlib
import os
from pathlib import Path
import sys
import uuid
from .executor import execute
from .journal import DurableJournal, sync_directory
from .postgres import PsycopgBackend
from .unclog import inspect


def final(path, value):
    temporary = path.with_name(path.name + '.tmp-' + str(uuid.uuid4()))
    with temporary.open('x', encoding='utf-8') as stream:
        json.dump(value, stream, ensure_ascii=True, allow_nan=False)
        stream.flush()
        os.fsync(stream.fileno())
    try:
        if os.name == 'nt':
            os.rename(temporary, path)  # Windows rename refuses an existing destination.
        else:
            os.link(temporary, path)  # POSIX atomic create-only, same filesystem.
        sync_directory(path.parent)
    finally:
        temporary.unlink(missing_ok=True)
        sync_directory(path.parent)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--instance', required=True)
    parser.add_argument('--request', required=True)
    parser.add_argument('--unclog', action='store_true')
    parser.add_argument('--cancel', action='store_true')
    args = parser.parse_args()
    instance = Path(args.instance).resolve()
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'src'))
    from nds_attachments import AttachmentStore
    from adapters.nds import package_hash
    from contracts import identifier
    identifier(args.request)
    row = json.loads((instance / 'runs' / args.request / 'request.json').read_text(encoding='utf-8'))
    if row['id'] != args.request:
        raise ValueError('Request identity mismatch')
    if not args.unclog and (instance / 'runs' / args.request / 'nds-receipt.json').exists():
        raise FileExistsError('Existing NDS receipt is preserved; inspect rather than rerun this attempt')
    raw_config = (instance / 'nds-config.json').read_bytes()
    binding = {'config_sha256': hashlib.sha256(raw_config).hexdigest(),
               'package_sha256': package_hash(Path(__file__).resolve().parents[1])}
    if row.get('nds_configuration') != binding:
        raise ValueError('Modern worker package/config binding differs from accepted request')
    config = json.loads(raw_config)
    # Credential content is never copied into request, journal or receipt.
    backend = PsycopgBackend({'conninfo': os.environ[config['connection_env']]})
    journal = DurableJournal(instance / 'nds' / 'executions', row['id'], row['attempt'])
    if args.unclog:
        report = inspect(journal.read(), backend, cancel=args.cancel)
        # Distinct report, never overwrites original evidence or clears a hold.
        final(journal.path / ('unclog-' + str(uuid.uuid4()) + '.json'), report)
        print(json.dumps(report, ensure_ascii=True))
        return
    store = AttachmentStore(instance / 'diagnostics' / 'attachments')
    writer = store.begin_output(row['id'], row['attempt'])
    inputs = row['instruction']['inputs']
    request = {'request_id': row['id'], 'attempt_id': row['attempt'],
               'mode': inputs.get('mode', 'transactional'), 'target': config['target_id']}
    execution_started = False
    try:
        choices = [k for k in ('sql', 'script_ref', 'named') if k in inputs]
        if len(choices) != 1:
            raise ValueError('Exactly one of sql, script_ref or named is required')
        if 'script_ref' in inputs:
            with store.resolve_input(inputs['script_ref'], row['id'], row['attempt']) as stream:
                # Input is immutable and verified. The parser currently needs the
                # complete SQL string; this input memory limit is documented.
                request['sql'] = stream.read().decode('utf-8')
            request['script_ref'] = inputs['script_ref']
        elif 'named' in inputs:
            definition = config['named_operations'][inputs['named']]
            request.update(sql=definition['sql'], named={'name': inputs['named'], 'definition': definition})
        else:
            request['sql'] = inputs['sql']
        if 'parameters' in inputs:
            request['parameters'] = inputs['parameters']
        execution_started = True
        value = execute(request, backend, journal, writer)
    except Exception as error:
        value = {'outcome': 'failed', 'quiescent': not execution_started, 'diagnostics_ok': False,
                 'effects': {}, 'error': str(error)[:4096]}
        try:
            writer.emit({'record': 'error', 'error': str(error)})
            value['result'] = {'output': writer.finalize(status='partial')}
        except Exception:
            pass
    value.update(request_id=row['id'], attempt_id=row['attempt'])
    final(instance / 'runs' / args.request / 'nds-receipt.json', value)


if __name__ == '__main__':
    main()
