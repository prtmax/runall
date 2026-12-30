import hashlib
import plistlib
import subprocess
import sys
import tarfile
from datetime import datetime
from zipfile import ZipFile

import pytest

from runall import builder, cli, signer, swift


def test_report_without_site_packages():
    subprocess.run([sys.executable, '-S', '-m', 'runall', 'report', '--help'], check=True)


def test_diagnostics(monkeypatch, capsys):
    monkeypatch.setenv('BUILD_TOKEN', 'private-value')
    cli.diagnostic('sign', subprocess.CalledProcessError(1, ['security', '-P', 'hidden'],
                                                        stderr=b'import failed: private-value'))
    text = capsys.readouterr().err
    assert 'import failed' in text and 'hidden' not in text and 'private-value' not in text


def test_unsigned_settings(tmp_path):
    project = tmp_path / 'ios/Runner.xcodeproj/project.pbxproj'
    project.parent.mkdir(parents=True)
    project.write_text('  CODE_SIGN_ENTITLEMENTS = X;\nPRODUCT_BUNDLE_IDENTIFIER = $(IOS_BUNDLE_ID);')
    podfile = tmp_path / 'ios/Podfile'
    podfile.write_text('    flutter_additional_ios_build_settings(target)\n')
    builder.patch_ios(tmp_path)
    assert project.read_text() == 'PRODUCT_BUNDLE_IDENTIFIER = "$(IOS_BUNDLE_ID)";'
    for key in ('CODE_SIGNING_ALLOWED', 'CODE_SIGNING_REQUIRED', 'EXPANDED_CODE_SIGN_IDENTITY'):
        assert key in podfile.read_text()


def test_colorocket(tmp_path, monkeypatch):
    monkeypatch.setenv('HOME', str(tmp_path))
    lock = tmp_path / 'pubspec.lock'
    lock.write_text('packages:\n  colorocket:\n    version: "2.3.0"')
    fixture = tmp_path / 'fixture.zip'
    with ZipFile(fixture, 'w') as archive:
        archive.writestr('Colorocket.xcframework/ios-arm64/libcolorocket-ios-arm64.a', b'library')
    checksum = '0' * 64

    def download(args, check):
        path = args[-1]
        if path.name == 'SHA256SUMS':
            path.write_text(f'{checksum}  Colorocket.xcframework.zip\n')
        else:
            path.write_bytes(fixture.read_bytes())

    monkeypatch.setattr(subprocess, 'run', download)
    with pytest.raises(ValueError, match='checksum'):
        builder.prime_colorocket_ios_cache(tmp_path, tmp_path)
    checksum = builder.digest(fixture)
    builder.prime_colorocket_ios_cache(tmp_path, tmp_path)
    cache = tmp_path / 'Library/Caches/colorocket/v2.3.0/moxcms/ios-ios-arm64'
    assert (cache / 'libcolorocket.a').read_bytes() == b'library'
    assert (cache / '.complete').read_text().endswith('\nlibcolorocket.a\n')
    monkeypatch.setattr(subprocess, 'run', None)
    builder.prime_colorocket_ios_cache(tmp_path, tmp_path)
    lock.write_text('packages:\n  colorocket:\n    version: "2.3.1"')
    builder.prime_colorocket_ios_cache(tmp_path, tmp_path)


@pytest.mark.parametrize('target', ['Versions/A/Foo', '../../../outside', '/etc/hosts'])
def test_framework_links(tmp_path, target):
    app = tmp_path / 'Runner.app'
    framework = app / 'Frameworks/Foo.framework'
    (framework / 'Versions/A').mkdir(parents=True)
    (framework / 'Versions/A/Foo').write_bytes(b'binary')
    (framework / 'Foo').symlink_to(target)
    source = tmp_path / 'app.tar'
    with tarfile.open(source, 'w') as archive:
        archive.add(app, arcname='Runner.app')
    if target.startswith('Versions'):
        runner = signer.extract_runner(source, tmp_path / 'Payload')
        assert (runner / 'Frameworks/Foo.framework/Foo').is_symlink()
    else:
        with pytest.raises(ValueError, match='link outside'):
            signer.extract_runner(source, tmp_path / 'Payload')


def test_swift_support(tmp_path):
    runner = tmp_path / 'Runner.app'
    runner.mkdir()
    (runner / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': 'Runner'}))
    (runner / 'Runner').touch()
    for version in ('swift-5.0', 'swift-6.0'):
        folder = tmp_path / 'lib' / version / 'iphoneos'
        folder.mkdir(parents=True)
        for name in ('libswiftCore.dylib', 'libswiftExtra.dylib'):
            (folder / name).write_bytes(b'universal')

    def run(tool, command, *args):
        assert tool == 'xcrun'
        if command == '--find':
            return str(tmp_path / 'bin/swiftc').encode()
        if command == 'otool':
            return {'Runner': b'\t@rpath/libswiftCore.dylib (version)\n',
                    'libswiftCore.dylib': b'\t@rpath/libswiftExtra.dylib (version)\n'}.get(args[-1].name, b'')
        assert command == 'lipo'
        if args[0] == '-archs':
            if 'swift-5.0' in args[1].parts:
                return b'x86_64'
            return b'arm64 arm64e' if 'swift-6.0' in args[1].parts else b'arm64'
        assert args[1:4] == ('-thin', 'arm64', '-output')
        args[-1].write_bytes(b'arm64')

    swift.prepare(run, runner, tmp_path)
    for folder in (runner / 'Frameworks', tmp_path / 'SwiftSupport/iphoneos'):
        for name in ('libswiftCore.dylib', 'libswiftExtra.dylib'):
            assert (folder / name).read_bytes() == b'arm64'


def test_pkcs12_reexport(tmp_path):
    def run(*args, **kwargs):
        return subprocess.check_output(args, cwd=tmp_path, **kwargs)

    run('openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=fixture',
        '-keyout', 'key.pem', '-out', 'original.pem')
    run('openssl', 'pkcs12', '-export', '-in', 'original.pem', '-inkey', 'key.pem', '-out', 'cert.p12',
        '-passout', 'pass:fixture')
    signer.reexport_certificate(run, 'fixture')
    cert = run('openssl', 'pkcs12', '-in', 'import.p12', '-passin', 'pass:fixture', '-nokeys')
    assert (tmp_path / 'original.pem').read_bytes().strip() in cert


def test_keychain_cleanup_on_signing_failure(tmp_path, monkeypatch):
    app = dict(bundleId='demo', versionCode=1, versionName='1.0', displayName='Demo')
    runner = tmp_path / 'Runner.app'
    extension = runner / 'PlugIns/Widget.appex'
    framework = extension / 'Frameworks/Widget.framework'
    framework.mkdir(parents=True)
    (runner / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='demo', CFBundleVersion='1',
        CFBundleShortVersionString='1.0', CFBundleDisplayName='Demo')))
    profile = dict(TeamIdentifier=['team'], ExpirationDate=datetime(2099, 1, 1), DeveloperCertificates=[b'cert'],
                   Entitlements={'application-identifier': 'team.demo', 'com.apple.developer.team-identifier': 'team'})
    material = dict(teamId='team', provisioningProfileBase64='', certificateP12Base64='', certificatePassword='fixture')
    commands = []

    def command(args, **kwargs):
        commands.append(args)
        if args[1] == 'cms':
            return plistlib.dumps(profile)
        if args[1] == 'list-keychains':
            return b'"login keychain"'
        if args[1] == 'find-identity':
            return hashlib.sha1(b'cert', usedforsecurity=False).hexdigest().upper().encode()
        if args[1] == 'delete-keychain':
            raise RuntimeError('cleanup failed')
        if args[-1] == runner:
            raise subprocess.CalledProcessError(1, args, stderr=b'codesign failed: fixture')

    monkeypatch.setattr(signer, 'extract_runner', lambda *args: runner)
    monkeypatch.setattr(signer, 'reexport_certificate', lambda *args: None)
    monkeypatch.setattr(swift, 'prepare', lambda *args: None)
    monkeypatch.setattr(subprocess, 'check_output', command)
    with pytest.raises(subprocess.CalledProcessError) as failure:
        signer.sign_ios(None, None, app, material, tmp_path, hashlib.sha256(b'cert').hexdigest())
    assert failure.value.stderr == b'codesign failed: [redacted]'
    assert [args[-1] for args in commands if args[0] == 'codesign'] == [framework, extension, runner]
    keychain = tmp_path / 'signing.keychain-db'
    assert ('security', 'set-keychain-settings', '-lut', '600', keychain) in commands
    assert ('security', 'list-keychains', '-d', 'user', '-s', keychain, 'login keychain') in commands
    assert commands[-2:] == [('security', 'list-keychains', '-d', 'user', '-s', 'login keychain'),
                             ('security', 'delete-keychain', keychain)]
