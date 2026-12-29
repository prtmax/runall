import json
import os
import re
import shutil
import subprocess
import tarfile
from pathlib import Path

from .uploader import digest


def build(spec, directory):
    commit = (directory / 'source-commit').read_text().strip()
    if not re.fullmatch('[a-f0-9]{40}', commit):
        raise ValueError('invalid source commit')
    with tarfile.open(Path('sources') / (commit + '.tar')) as archive:
        archive.extractall(filter='data')
    root = Path('workspace').resolve()
    if subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip() != commit:
        raise ValueError('unexpected source checkout')
    app = root / 'apps/rigel'
    frozen = spec['buildInput']
    settings = frozen['app']
    version = json.loads((root / '.fvmrc').read_bytes())['flutter']
    if not re.fullmatch(r'\d+\.\d+\.\d+', version):
        raise ValueError('invalid Flutter version')
    sdk = Path.home() / 'fvm/versions' / version
    if not sdk.exists():
        subprocess.run(['git', 'clone', '--depth=1', '--branch', version,
                        'https://github.com/flutter/flutter.git', sdk], check=True)
    env = dict(os.environ, PATH=f"{sdk}/bin:{os.environ['PATH']}",
               APP_DISPLAY_NAME=settings['displayName'], ANDROID_APPLICATION_ID=settings.get('applicationId', ''),
               IOS_BUNDLE_ID=settings.get('bundleId', ''))
    config = [('protocol.file.allow', 'always')]
    for mirror in (root / '.git/runall-mirrors').glob('*.git'):
        for name in (mirror.name, mirror.stem):
            config.append((f'url.{mirror.as_uri()}.insteadOf', f'https://github.com/prtmax/{name}'))
    env['GIT_CONFIG_COUNT'] = str(len(config))
    for index, (key, value) in enumerate(config):
        env[f'GIT_CONFIG_KEY_{index}'] = key
        env[f'GIT_CONFIG_VALUE_{index}'] = value

    def run(*args, cwd=app):
        subprocess.run(args, cwd=cwd, check=True, env=env)

    run('flutter', '--version')
    tools = root / 'tools/rigel_build'
    run('dart', 'pub', 'get', '--enforce-lockfile', cwd=tools)
    generated = app / '.runall/native-build'
    resources = directory / 'resources/resources.json'
    mapping = json.loads(resources.read_bytes())
    for row in frozen['resources']:
        name = mapping[row['ref']]
        if not re.fullmatch('[a-f0-9]{64}', name) or name != row['digest'] or digest(resources.parent / name) != name:
            raise ValueError('changed resource')
    run('dart', 'run', tools / 'bin/assemble.dart', directory / 'build-spec.json', generated, resources, cwd=tools)
    shutil.copytree(generated / 'overlay', app, dirs_exist_ok=True)
    run('flutter', 'pub', 'get')
    args = ['--release', '--build-name', settings['versionName'], '--build-number', str(settings['versionCode']),
            '--dart-define-from-file', generated / 'dart-defines.json']
    output = Path('unsigned')
    output.mkdir()
    for target in spec['targets']:
        if target == 'ipa':
            run('flutter', 'build', 'ios', '--no-codesign', *args)
            with tarfile.open(output / 'Runner.app.tar', 'x') as archive:
                archive.add(app / 'build/ios/iphoneos/Runner.app', arcname='Runner.app')
        else:
            run('flutter', 'build', 'apk' if target == 'apk' else 'appbundle',
                '--target-platform', 'android-arm,android-arm64', *args)
            parent = 'flutter-apk' if target == 'apk' else 'bundle/release'
            shutil.copyfile(app / 'build/app/outputs' / parent / f'app-release.{target}', output / f'app-release.{target}')
