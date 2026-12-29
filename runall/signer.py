import base64
import hashlib
import json
import os
import plistlib
import re
import secrets
import subprocess
import tarfile
from datetime import datetime, timezone
from pathlib import Path
from tempfile import TemporaryDirectory

from .android import sign_android
from .uploader import digest


def sign_ios(source, output, app, material, directory, expected):
    def run(*args):
        return subprocess.check_output(args, cwd=directory, stderr=subprocess.PIPE)

    payload = directory / 'Payload'
    payload.mkdir()
    with tarfile.open(source) as archive:
        for item in archive:
            if not (item.isfile() or item.isdir()) or Path(item.name).parts[0] != 'Runner.app':
                raise ValueError('unexpected IPA archive member')
            archive.extract(item, payload, filter='data')
    runner = payload / 'Runner.app'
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
    cert = next(value for value in profile['DeveloperCertificates'] if hashlib.sha256(value).hexdigest() == expected)
    identity = hashlib.sha1(cert, usedforsecurity=False).hexdigest().upper()
    (directory / 'entitlements.plist').write_bytes(plistlib.dumps(entitlements))
    (directory / 'cert.p12').write_bytes(base64.b64decode(material['certificateP12Base64'], validate=True))
    keychain = directory / 'signing.keychain-db'
    password = secrets.token_hex(24)
    run('security', 'create-keychain', '-p', password, keychain)
    try:
        run('security', 'unlock-keychain', '-p', password, keychain)
        run('security', 'import', 'cert.p12', '-k', keychain, '-P', material['certificatePassword'], '-T', '/usr/bin/codesign')
        run('security', 'set-key-partition-list', '-S', 'apple-tool:,apple:,codesign:', '-s', '-k', password, keychain)
        if identity not in run('security', 'find-identity', '-v', '-p', 'codesigning', keychain).decode():
            raise ValueError('certificate not imported')
        frameworks = runner / 'Frameworks'
        frameworks.mkdir(exist_ok=True)
        executable = info['CFBundleExecutable']
        if not re.fullmatch('[a-zA-Z0-9_.-]+', executable) or '..' in executable:
            raise ValueError('invalid executable')
        run('xcrun', 'swift-stdlib-tool', '--copy', '--platform', 'iphoneos', '--scan-executable', runner / executable,
            '--scan-folder', frameworks, '--destination', frameworks, '--unsigned-destination', 'SwiftSupport/iphoneos')
        sign = ['codesign', '--force', '--sign', identity, '--keychain', keychain, '--timestamp=none']
        for entry in sorted(frameworks.rglob('*'), key=lambda item: len(item.parts), reverse=True):
            if entry.suffix in ('.framework', '.dylib'):
                run(*sign, entry)
        run(*sign, '--entitlements', 'entitlements.plist', runner)
        run('codesign', '--verify', '--deep', '--strict', runner)
        run('codesign', '-d', '--extract-certificates', runner)
        support = ['SwiftSupport'] if (directory / 'SwiftSupport').exists() else []
        run('zip', '-qry', output.absolute(), 'Payload', *support)
        return digest(directory / 'codesign0')
    finally:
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
