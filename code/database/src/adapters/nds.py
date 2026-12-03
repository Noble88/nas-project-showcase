"""Python 3.8 compatible bridge to the isolated modern NDS worker."""
import json
import hashlib
import os
from pathlib import Path
import subprocess


def package_hash(root):
    package = Path(root) / 'nds'
    digest = hashlib.sha256()
    for path in [package] + list(package.rglob('*')):
        if path.name == '__pycache__' or path.suffix in ('.pyc', '.pyo'):
            raise ValueError('NDS package contains unsealed bytecode cache')
        if path.is_file() and path.suffix != '.py':
            raise ValueError('NDS package contains unsealed non-source file')
        if path.is_symlink() or getattr(path.stat(), 'st_file_attributes', 0) & 1024:
            raise ValueError('NDS package may not contain symbolic/reparse paths')
    for path in sorted(package.rglob('*.py'), key=lambda value: value.relative_to(package).as_posix()):
        if path.is_symlink() or any(p.is_symlink() for p in (path.parent, package)) or getattr(path.stat(), 'st_file_attributes', 0) & 1024:
            raise ValueError('NDS package may not contain symbolic/reparse paths')
        digest.update(path.relative_to(package).as_posix().encode('utf-8') + b'\0')
        digest.update(path.read_bytes() + b'\0')
    return digest.hexdigest()


def run(instance, row, effects):
    instance = Path(instance)
    run_path = instance / 'runs' / row['id']
    receipt = run_path / 'nds-receipt.json'
    launched = False
    try:
        if receipt.exists():
            raise RuntimeError('NDS receipt already exists; inspect this attempt, never replay')
        root = Path(__file__).resolve().parents[2]
        raw_config = (instance / 'nds-config.json').read_bytes()
        binding = {'config_sha256': hashlib.sha256(raw_config).hexdigest(), 'package_sha256': package_hash(root)}
        if row.get('nds_configuration') != binding:
            raise ValueError('NDS package/config differs from immutable accepted release binding')
        config = json.loads(raw_config)
        executable = Path(config['python_executable'])
        if not executable.is_absolute() or hashlib.sha256(executable.read_bytes()).hexdigest() != config['python_sha256']:
            raise ValueError('NDS modern interpreter identity mismatch')
        bootstrap = "import runpy,sys;sys.path.insert(0,sys.argv.pop(1));runpy.run_module('nds.worker',run_name='__main__')"
        command = [str(executable), '-B', '-I', '-c', bootstrap, str(root), '--instance', str(instance), '--request', row['id']]
        # Retain unexpected prints too. Child stdout must never disappear into
        # the common launcher's DEVNULL; no shell interpolation is involved.
        with (run_path / 'nds-stdout.log').open('xb') as out, (run_path / 'nds-stderr.log').open('xb') as err:
            child = subprocess.Popen(command, stdout=out, stderr=err, shell=False, cwd=str(root))
            launched = True
            code = child.wait()
            out.flush(); os.fsync(out.fileno())
            err.flush(); os.fsync(err.fileno())
        if code != 0 or not receipt.exists():
            raise RuntimeError('NDS child ended without confirmed receipt; inspect saved execution directly')
        value = json.loads(receipt.read_text(encoding='utf-8'))
        if not isinstance(value, dict) or type(value.get('quiescent')) is not bool:
            raise ValueError('Malformed NDS child receipt')
        if value.pop('request_id', None) != row['id'] or value.pop('attempt_id', None) != row['attempt']:
            raise ValueError('NDS child receipt identity mismatch')
        from contracts import receipt as validate_receipt
        validate_receipt(dict(value, request_id=row['id'], attempt_id=row['attempt']))
        effects.update(value.pop('effects', {}))
        return value
    except Exception as error:
        return {'outcome': 'failed', 'quiescent': not launched, 'diagnostics_ok': False,
                'error': str(error)[:4096], 'result': {'sql_outcome': 'unknown' if launched else 'not-attempted',
                                                     'output': {'status': 'missing'}}}
