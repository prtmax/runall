import base64
import hashlib
import json
import os
import plistlib
import re
import secrets
import shlex
import subprocess
import tarfile
from contextlib import suppress
from datetime import datetime, timezone
from pathlib import Path
from tempfile import TemporaryDirectory

from . import swift
from .android import sign_android
from .uploader import digest


def extract_runner(source, payload):
    payload.mkdir()
    runner = payload / 'Runner.app'
    with tarfile.open(source) as archive:
        for item in archive:
            path = Path(item.name)
            if (not (item.isfile() or item.isdir() or item.issym()) or path.parts[:1] != ('Runner.app',)
                    or '..' in path.parts or (len(path.parts) == 1 and not item.isdir())):
                raise ValueError('unexpected IPA archive member')
            if item.issym():
                target = (payload / path.parent / item.linkname).resolve()
                if Path(item.linkname).is_absolute() or not target.is_relative_to(runner.resolve()):
                    raise ValueError('link outside Runner.app')
            archive.extract(item, payload, filter='data')
    for entry in runner.rglob('*'):
        if entry.is_symlink() and not entry.resolve(strict=True).is_relative_to(runner.resolve()):
            raise ValueError('link outside Runner.app')
    return runner


def reexport_certificate(run, passphrase):
    env = dict(os.environ, RUNALL_P12_PASS=passphrase)
    read = ['openssl', 'pkcs12', '-in', 'cert.p12', '-passin', 'env:RUNALL_P12_PASS']
    try:
        run(*read, '-nokeys', '-out', 'cert.pem', env=env)
    except subprocess.CalledProcessError:
        read.append('-legacy')
        run(*read, '-nokeys', '-out', 'cert.pem', env=env)
    pem = run(*read, '-nocerts', '-nodes', env=env)
    run('openssl', 'pkcs12', '-export', '-in', 'cert.pem', '-inkey', '/dev/stdin',
        '-keypbe', 'PBE-SHA1-3DES', '-certpbe', 'PBE-SHA1-3DES',
        '-macalg', 'sha1', '-passout', 'env:RUNALL_P12_PASS', '-out', 'import.p12', input=pem, env=env)


def sign_ios(source, output, app, material, directory, expected):
    password = secrets.token_hex(24)

    def run(*args, **kwargs):
        try:
            return subprocess.check_output(args, cwd=directory, stderr=subprocess.PIPE, **kwargs)
        except subprocess.CalledProcessError as error:
            for value in (password, material['certificatePassword']):
                if value:
                    error.stderr = (error.stderr or b'').replace(value.encode(), b'[redacted]')
            raise

    runner = extract_runner(source, directory / 'Payload')
    info = plistlib.loads((runner / 'Info.plist').read_bytes())
    if (info['CFBundleIdentifier'] != app['bundleId'] or info['CFBundleVersion'] != str(app['versionCode'])
            or info['CFBundleShortVersionString'] != app['versionName'] or info['CFBundleDisplayName'] != app['displayName']):
        raise ValueError('iOS app identity mismatch')
    profile_file = runner / 'embedded.mobileprovision'
    profile_file.write_bytes(base64.b64decode(material['provisioningProfileBase64'], validate=True))
    profile = plistlib.loads(run('security', 'cms', '-D', '-i', profile_file))
    entitlements = profile['Entitlements']
    team = material['teamId']
    if (not team or team not in profile['TeamIdentifier'] or profile['ExpirationDate'] <= datetime.now(timezone.utc).replace(tzinfo=None)
            or entitlements['application-identifier'] != team + '.' + app['bundleId']
            or entitlements['com.apple.developer.team-identifier'] != team or entitlements.get('get-task-allow')):
        raise ValueError('invalid provisioning profile')
    cert = next((value for value in profile['DeveloperCertificates'] if hashlib.sha256(value).hexdigest() == expected), None)
    if not cert:
        raise ValueError('signing certificate missing from provisioning profile')
    identity = hashlib.sha1(cert, usedforsecurity=False).hexdigest().upper()
    (directory / 'entitlements.plist').write_bytes(plistlib.dumps(entitlements))
    (directory / 'cert.p12').write_bytes(base64.b64decode(material['certificateP12Base64'], validate=True))
    keychain = directory / 'signing.keychain-db'
    swift.prepare(run, runner, directory)
    reexport_certificate(run, material['certificatePassword'])
    previous = shlex.split(run('security', 'list-keychains', '-d', 'user').decode())
    run('security', 'create-keychain', '-p', password, keychain)
    try:
        run('security', 'list-keychains', '-d', 'user', '-s', keychain, *previous)
        run('security', 'set-keychain-settings', '-lut', '600', keychain)
        run('security', 'unlock-keychain', '-p', password, keychain)
        run('security', 'import', 'import.p12', '-f', 'pkcs12', '-k', keychain, '-P', material['certificatePassword'],
            '-T', '/usr/bin/codesign')
        run('security', 'set-key-partition-list', '-S', 'apple-tool:,apple:,codesign:', '-s', '-k', password, keychain)
        if identity not in run('security', 'find-identity', '-v', '-p', 'codesigning', keychain).decode():
            raise ValueError('certificate not imported')
        sign = ['codesign', '--force', '--sign', identity, '--keychain', keychain, '--timestamp=none']
        for entry in sorted(runner.rglob('*'), key=lambda item: len(item.parts), reverse=True):
            if not entry.is_symlink() and entry.suffix in ('.framework', '.dylib', '.appex', '.app'):
                run(*sign, entry)
        run(*sign, '--entitlements', 'entitlements.plist', runner)
        run('codesign', '--verify', '--deep', '--strict', runner)
        run('codesign', '-d', '--extract-certificates', runner)
        support = ['SwiftSupport'] if (directory / 'SwiftSupport').exists() else []
        run('zip', '-qry', output.absolute(), 'Payload', *support)
        swift.verify(output, directory)
        return digest(directory / 'codesign0')
    finally:
        with suppress(Exception):
            run('security', 'list-keychains', '-d', 'user', '-s', *previous)
        with suppress(Exception):
            run('security', 'delete-keychain', keychain)


def sign(client, spec):
    app = spec['buildInput']['app']
    platform = spec['platform']
    material = client.call('SIGN_MATERIAL', platform + '-signing')
    expected = material['certificateSha256'].removeprefix('sha256:').replace(':', '').lower()
    if not re.fullmatch('[0-9a-f]{64}', expected):
        raise ValueError('invalid signing certificate')
    Path('signed').mkdir()
    with TemporaryDirectory() as temporary:
        directory = Path(temporary)
        for target in spec['targets']:
            output = Path('signed') / f'app-release.{target}'
            source = Path('unsigned') / ('Runner.app.tar' if target == 'ipa' else output.name)
            if source.is_symlink() or not source.is_file():
                raise ValueError('missing unsigned output')
            if target == 'ipa':
                actual = sign_ios(source, output, app, material, directory, expected)
            else:
                keystore = directory / 'signing.jks'
                keystore.write_bytes(base64.b64decode(material['keystoreBase64'], validate=True))
                actual = sign_android(source, output, app, material, directory, keystore)
            if actual != expected:
                raise ValueError('certificate mismatch')
            receipt = dict(target=target, packageName=app['bundleId' if target == 'ipa' else 'applicationId'],
                           versionName=app['versionName'], versionCode=app['versionCode'], certSha256=actual,
                           byteSize=output.stat().st_size, sha256=digest(output))
            client.call('CALLBACK', 'sign-results', receipt)
            receipt.update(buildRunId=client.run_id, createdAt=datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))
            Path(f'{output}.sign.json').write_text(json.dumps(receipt))
