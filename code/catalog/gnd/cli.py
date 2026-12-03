"""Offline-only GND request, manifest and retained-result inspection."""
import argparse
import sys
from pathlib import Path
from .client import BODY_LIMIT, ENVELOPE_LIMIT, inspect_result
from .contracts import ContractError, action_name, canonical_bytes, loads_strict, require, validate_request, validate_result
from .manifests import validate_manifest, validate_receipt, validate_withdrawal_context


def read(path):
    return loads_strict(Path(path).read_bytes())


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    prepare = commands.add_parser('prepare', help='Prepare named NDS inputs only; no transport envelope is invented')
    prepare.add_argument('action'); prepare.add_argument('path')
    validate = commands.add_parser('validate')
    validate.add_argument('kind', choices=('request', 'result', 'manifest', 'receipt', 'withdrawal-context'))
    validate.add_argument('path'); validate.add_argument('--action'); validate.add_argument('--operation-id')
    validate.add_argument('--actual-envelope', help='Check actual encoded envelope file including its delimiter')
    inspect = commands.add_parser('inspect', help='Inspect retained NDS receipt and actual output_read page list')
    inspect.add_argument('receipt'); inspect.add_argument('pages')
    inspect.add_argument('--request-id', required=True); inspect.add_argument('--attempt-id', required=True)
    inspect.add_argument('--operation-id')
    inspect.add_argument('--hold-clear', action='store_true', help='Operator confirms current trusted CNRH hold inspection is clear')
    args = parser.parse_args(argv)
    try:
        if args.command == 'inspect':
            report = inspect_result(read(args.receipt), read(args.pages), request_id=args.request_id,
                attempt_id=args.attempt_id, operation_id=args.operation_id, hold_clear=args.hold_clear)
            print(canonical_bytes(report.as_dict()).decode('utf-8'))
            return 0 if report.can_proceed else 2
        value = read(args.path)
        if args.command == 'prepare':
            action = action_name(args.action)
            validate_request(value, action)
            raw = canonical_bytes(value)
            require(len(raw) <= BODY_LIMIT, 'unsupported_size: body exceeds 8192 bytes')
            result = {'body_bytes': len(raw), 'envelope_checked': False,
                'inputs': {'named': 'gnd.' + action, 'mode': 'transactional', 'parameters': [[raw.decode('utf-8')]]}}
        else:
            if args.kind == 'request':
                validate_request(value, args.action)
                require(len(canonical_bytes(value)) <= BODY_LIMIT, 'unsupported_size: body exceeds 8192 bytes')
            elif args.kind == 'result':
                validate_result(value, args.operation_id)
            elif args.kind == 'manifest':
                validate_manifest(value)
            elif args.kind == 'receipt':
                validate_receipt(value)
            else:
                validate_withdrawal_context(value)
            if args.actual_envelope:
                require(len(Path(args.actual_envelope).read_bytes()) <= ENVELOPE_LIMIT,
                        'unsupported_size: actual encoded envelope exceeds 16384 bytes')
            result = {'valid': True, 'envelope_checked': bool(args.actual_envelope)}
        print(canonical_bytes(result).decode('utf-8'))
        return 0
    except (ContractError, OSError, TypeError) as error:
        print(str(error), file=sys.stderr)
        return 2


if __name__ == '__main__':
    raise SystemExit(main())
