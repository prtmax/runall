import hashlib
import os
import plistlib
import subprocess
import sys
import tarfile
from contextlib import redirect_stderr
from datetime import datetime
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

from runall import builder, cli, signer, swift


class IosTests(TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))

    def test_report_without_site_packages(self):
        subprocess.run([sys.executable, '-S', '-m', 'runall', 'report', '--help'], check=True)

    def test_diagnostics(self):
        self.enterContext(patch.dict(os.environ, BUILD_TOKEN='private-value'))
        stderr = self.enterContext(redirect_stderr(StringIO()))
        cli.diagnostic('sign', subprocess.CalledProcessError(1, ['security', '-P', 'hidden'],
                                                            stderr=b'import failed: private-value'))
        text = stderr.getvalue()
        assert 'import failed' in text and 'hidden' not in text and 'private-value' not in text

    def test_unsigned_settings(self):
        (self.root / 'ios').mkdir()
        podfile = self.root / 'ios/Podfile'
        podfile.write_text('    flutter_additional_ios_build_settings(target)\n')
        builder.patch_ios(self.root)
        for key in ('CODE_SIGNING_ALLOWED', 'CODE_SIGNING_REQUIRED', 'EXPANDED_CODE_SIGN_IDENTITY'):
            assert key in podfile.read_text()

    def test_framework_links(self):
        for target in ('Versions/A/Foo', '../../../outside', '/etc/hosts'):
            tmp_path = Path(self.enterContext(TemporaryDirectory()))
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
                with self.assertRaisesRegex(ValueError, 'link outside'):
                    signer.extract_runner(source, tmp_path / 'Payload')

    def test_swift_support(self):
        runner = self.root / 'Runner.app'
        runner.mkdir()
        (runner / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': 'Runner'}))
        (runner / 'Runner').touch()
        for version in ('swift-5.0', 'swift-6.0'):
            folder = self.root / 'lib' / version / 'iphoneos'
            folder.mkdir(parents=True)
            for name in ('libswiftCore.dylib', 'libswiftExtra.dylib'):
                (folder / name).write_bytes(b'universal')

        def run(tool, command, *args):
            assert tool == 'xcrun'
            if command == '--find':
                return str(self.root / 'bin/swiftc').encode()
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

        swift.prepare(run, runner, self.root)
        for folder in (runner / 'Frameworks', self.root / 'SwiftSupport/iphoneos'):
            for name in ('libswiftCore.dylib', 'libswiftExtra.dylib'):
                assert (folder / name).read_bytes() == b'arm64'

    def test_pkcs12_reexport(self):
        def run(*args, **kwargs):
            return subprocess.check_output(args, cwd=self.root, **kwargs)

        run('openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=fixture',
            '-keyout', 'key.pem', '-out', 'original.pem')
        run('openssl', 'pkcs12', '-export', '-in', 'original.pem', '-inkey', 'key.pem', '-out', 'cert.p12',
            '-passout', 'pass:fixture')
        signer.reexport_certificate(run, 'fixture')
        cert = run('openssl', 'pkcs12', '-in', 'import.p12', '-passin', 'pass:fixture', '-nokeys')
        assert (self.root / 'original.pem').read_bytes().strip() in cert

    def test_keychain_cleanup_on_signing_failure(self):
        app = dict(bundleId='demo', versionCode=1, versionName='1.0', displayName='Demo')
        runner = self.root / 'Runner.app'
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

        self.enterContext(patch.object(signer, 'extract_runner', lambda *args: runner))
        self.enterContext(patch.object(signer, 'reexport_certificate', lambda *args: None))
        self.enterContext(patch.object(swift, 'prepare', lambda *args: None))
        self.enterContext(patch.object(subprocess, 'check_output', command))
        with self.assertRaises(subprocess.CalledProcessError) as failure:
            signer.sign_ios(None, None, app, material, self.root, hashlib.sha256(b'cert').hexdigest())
        assert failure.exception.stderr == b'codesign failed: [redacted]'
        assert [args[-1] for args in commands if args[0] == 'codesign'] == [framework, extension, runner]
        keychain = self.root / 'signing.keychain-db'
        assert ('security', 'set-keychain-settings', '-lut', '600', keychain) in commands
        assert ('security', 'list-keychains', '-d', 'user', '-s', keychain, 'login keychain') in commands
        assert commands[-2:] == [('security', 'list-keychains', '-d', 'user', '-s', 'login keychain'),
                                 ('security', 'delete-keychain', keychain)]
