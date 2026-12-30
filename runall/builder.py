import fcntl
import json
import os
import re
import shutil
import subprocess
import tarfile
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import yaml

from .uploader import digest


def flutter_sdk(version):
    sdk = Path.home() / 'fvm/versions' / version
    sdk.parent.mkdir(parents=True, exist_ok=True)
    with (sdk.parent / f'.{version}.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not (sdk / 'bin/flutter').is_file():
            with TemporaryDirectory(dir=sdk.parent) as scratch:
                clone = Path(scratch) / 'sdk'
                subprocess.run(['git', 'clone', '--depth=1', '--branch', version,
                                'https://github.com/flutter/flutter.git', clone], check=True)
                if not (clone / 'bin/flutter').is_file():
                    raise ValueError('missing Flutter executable')
                clone.rename(sdk)
    return sdk


def patch_ios(app):
    project = app / 'ios/Runner.xcodeproj/project.pbxproj'
    text = re.sub(r'(?m)^[ \t]*CODE_SIGN_ENTITLEMENTS\s*=.*\n?', '', project.read_text())
    project.write_text(re.sub(r'(PRODUCT_BUNDLE_IDENTIFIER\s*=\s*)\$\(IOS_BUNDLE_ID\);',
                              r'\1"$(IOS_BUNDLE_ID)";', text))
    podfile = app / 'ios/Podfile'
    hook = 'flutter_additional_ios_build_settings(target)'
    settings = '''
    target.build_configurations.each do |config|
      config.build_settings["CODE_SIGNING_ALLOWED"] = "NO"
      config.build_settings["CODE_SIGNING_REQUIRED"] = "NO"
      config.build_settings["EXPANDED_CODE_SIGN_IDENTITY"] = ""
    end'''
    text = podfile.read_text()
    if hook not in text:
        raise ValueError('missing Flutter Podfile hook')
    if settings not in text:
        podfile.write_text(text.replace(hook, hook + settings))


def prime_colorocket_ios_cache(app, root):
    lock = app / 'pubspec.lock'
    if not lock.is_file():
        lock = root / 'pubspec.lock'
    package = yaml.safe_load(lock.read_bytes())['packages'].get('colorocket')
    if not package:
        return
    version = package['version']
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version) or tuple(map(int, version.split('.'))) > (2, 3, 0):
        return
    cache = Path.home() / f'Library/Caches/colorocket/v{version}/moxcms/ios-ios-arm64'
    library = cache / 'libcolorocket.a'
    marker = cache / '.complete'
    if library.is_file() and marker.is_file() and marker.read_text() == f'{digest(library)}\n{library.name}\n':
        return
    cache.mkdir(parents=True, exist_ok=True)
    base = f'https://github.com/prtmax/colorocket/releases/download/v{version}'
    with TemporaryDirectory(dir=cache) as scratch:
        archive = Path(scratch) / 'Colorocket.xcframework.zip'
        sums = Path(scratch) / 'SHA256SUMS'
        for path in (sums, archive):
            subprocess.run(['curl', '-fsSL', '--retry', '3', f'{base}/{path.name}', '-o', path], check=True)
        if not re.search(rf'(?im)^{digest(archive)}[ \t]+\*?Colorocket\.xcframework\.zip$', sums.read_text()):
            raise ValueError('colorocket archive checksum mismatch')
        staged = Path(scratch) / library.name
        with ZipFile(archive) as bundle:
            staged.write_bytes(bundle.read('Colorocket.xcframework/ios-arm64/libcolorocket-ios-arm64.a'))
        if not staged.stat().st_size:
            raise ValueError('empty colorocket library')
        staged.replace(library)
        marker.write_text(f'{digest(library)}\n{library.name}\n')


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
    if 'ipa' in spec['targets']:
        for command in (['xcodebuild', '-version'], ['xcrun', '--sdk', 'iphoneos', '--show-sdk-version']):
            result = subprocess.check_output(command, text=True).strip()
            match = re.match(r'(?:Xcode )?(\d+)\.', result)
            if not match or int(match[1]) < 27:
                raise ValueError(f'Xcode 27 and iOS SDK 27 or later required, found {result}')
    sdk = flutter_sdk(version)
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
    if 'ipa' in spec['targets']:
        patch_ios(app)
    run('flutter', 'pub', 'get')
    args = ['--release', '--build-name', settings['versionName'], '--build-number', str(settings['versionCode']),
            '--dart-define-from-file', generated / 'dart-defines.json']
    output = Path('unsigned')
    output.mkdir()
    for target in spec['targets']:
        if target == 'ipa':
            prime_colorocket_ios_cache(app, root)
            run('flutter', 'build', 'ios', '--no-codesign', *args)
            with tarfile.open(output / 'Runner.app.tar', 'x') as archive:
                archive.add(app / 'build/ios/iphoneos/Runner.app', arcname='Runner.app')
        else:
            run('flutter', 'build', 'apk' if target == 'apk' else 'appbundle',
                '--target-platform', 'android-arm,android-arm64', *args)
            parent = 'flutter-apk' if target == 'apk' else 'bundle/release'
            shutil.copyfile(app / 'build/app/outputs' / parent / f'app-release.{target}', output / f'app-release.{target}')
