import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

from .auth import exchange
from .mercury_client import Mercury


def diagnostic(command, error):
    if isinstance(error, subprocess.CalledProcessError):
        detail = error.stderr or ''
        if isinstance(detail, bytes):
            detail = detail.decode(errors='replace')
        message = f'{Path(error.cmd[0]).name} exited {error.returncode}: {detail}'
    elif type(error).__module__.startswith(('jsonschema', 'yaml')):
        message = 'invalid input document'
    else:
        message = str(error)
    for key, value in os.environ.items():
        if value and re.search('TOKEN|SECRET|PASSWORD|PRIVATE_KEY|CREDENTIAL', key, re.I):
            message = message.replace(value, '[redacted]')
    message = re.sub(r'https?://\S+', '[url]', message)
    message = re.sub(r'(?i)(bearer\s+|(?:token|secret|password)\s*[:=]\s*)\S+', r'\1[redacted]', message)
    print(json.dumps(dict(command=command, error=type(error).__name__, message=message[:2000])), file=sys.stderr)


def run_ids():
    primary = os.environ['BUILD_RUN_ID']
    ids = (os.getenv('BUILD_RUN_IDS') or primary).split(',')
    if (ids[0] != primary or len(set(ids)) != len(ids) or len(ids) > 20
            or not all(re.fullmatch('[1-9][0-9]{0,18}', item) for item in ids)):
        raise ValueError('invalid run IDs')
    return ids


def prepare(ids):
    from .source import checkout
    from .spec import stage_resources, validate

    root = Path('prepared')
    (root / 'sources').mkdir(parents=True)
    cache = {}
    matrices = {'android': [], 'ios': []}
    for run_id in ids:
        client = None
        try:
            client = Mercury(run_id, exchange)
            spec = validate(client.call('SPEC', 'spec'), run_id)
            client.report('prepare', 'running')
            directory = root / 'runs' / run_id
            directory.mkdir(parents=True)
            stage_resources(client, spec, directory / 'resources')
            sha = checkout(spec['buildInput'], root, cache)
            (directory / 'source-commit').write_text(sha)
            (directory / 'build-spec.json').write_text(json.dumps(spec, ensure_ascii=False))
            matrices[spec['platform']].append(dict(build_run_id=run_id, source_sha=sha,
                application_id=spec['buildInput']['app'].get('applicationId', '')))
        except Exception as error:
            diagnostic(f'prepare {run_id}', error)
            if client:
                try:
                    client.report('prepare', 'failed', 'runall prepare failed')
                except Exception as failure:
                    diagnostic(f'callback {run_id}', failure)
    if not any(matrices.values()):
        raise ValueError('no prepared runs')
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        for platform, items in matrices.items():
            print(f'{platform}_matrix={json.dumps(items)}', file=output)
            print(f'has_{platform}={json.dumps(bool(items))}', file=output)


def finalize(client, spec, directory, mode):
    from .uploader import package, upload

    commit = (directory / 'source-commit').read_text().strip()
    with TemporaryDirectory() as scratch:
        for target in spec['targets']:
            artifact = Path('signed') / f'app-release.{target}'
            upload(client, *package(spec, client.run_id, target, artifact, commit, Path(scratch), mode))
    client.report('finalize', 'succeeded')


def execute(args):
    ids = run_ids()
    if args.command == 'prepare':
        return prepare(ids)
    if args.command == 'report':
        failed = []
        for run_id in ids:
            try:
                Mercury(run_id, exchange).report(args.phase, args.status, args.message)
            except Exception as error:
                diagnostic(f'report {run_id}', error)
                failed.append(run_id)
        if failed:
            raise RuntimeError('callback failure')
        return
    from .spec import validate

    run_id = ids[0]
    directory = (Path('runs') / run_id).resolve()
    spec = validate(json.loads((directory / 'build-spec.json').read_bytes()), run_id)
    if args.command == 'build':
        from .builder import build
        return build(spec, directory)
    client = Mercury(run_id, exchange)
    if args.command == 'sign':
        from .signer import sign
        client.report('sign', 'running')
        return sign(client, spec)
    finalize(client, spec, directory, args.packaging_mode)


def main():
    parser = argparse.ArgumentParser(prog='python3 -m runall')
    commands = parser.add_subparsers(dest='command', required=True)
    for name in ('prepare', 'build', 'sign'):
        commands.add_parser(name)
    commands.add_parser('finalize').add_argument('--packaging-mode', choices=('raw', 'bundle'))
    report = commands.add_parser('report')
    report.add_argument('--phase', choices=('prepare', 'sign', 'finalize'), required=True)
    report.add_argument('--status', choices=('running', 'succeeded', 'failed', 'cancelled'), required=True)
    report.add_argument('--message', default='')
    args = parser.parse_args()
    try:
        execute(args)
    except Exception as error:
        diagnostic(args.command, error)
        return 1
    return 0
