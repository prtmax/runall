import hashlib
import json
import os
import re
import zipfile
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import Mock, patch
from urllib.error import HTTPError

from runall import auth, cli, mercury_client, source, spec, uploader


class ExecutorTests(TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ))
        self.root = Path(self.enterContext(TemporaryDirectory()))

    def test_exchange(self):
        os.environ['ACTIONS_ID_TOKEN_REQUEST_URL'] = 'https://issuer/job?x=1'
        os.environ['ACTIONS_ID_TOKEN_REQUEST_TOKEN'] = 'request'
        os.environ['COSMOS_BUILD_AUTH_EXCHANGE_URL'] = 'https://mercury/exchange'
        request = Mock(side_effect=[{'value': 'assertion'}, {'accessToken': 'credential'}])
        self.enterContext(patch.object(auth, 'request', request))
        assert auth.exchange('900') == 'credential'
        assert request.call_args_list[0].args[0].endswith('&audience=cosmos-build')
        request.assert_called_with('https://mercury/exchange', body={'runId': '900', 'githubOidcToken': 'assertion'})
        del os.environ['ACTIONS_ID_TOKEN_REQUEST_TOKEN']
        with self.assertRaises(KeyError):
            auth.exchange('900')

    def test_routes_follow_authenticated_mercury(self):
        for endpoint, path in [('SPEC', 'spec'), ('CALLBACK', 'events'), ('SIGN_MATERIAL', 'android-signing'),
                               ('ARTIFACT_UPLOAD', 'artifact-uploads/multipart')]:
            base = 'https://production.example/api/v1/runtime/internal'
            os.environ['COSMOS_BUILD_AUTH_EXCHANGE_URL'] = base + '/build-auth/exchange/'
            os.environ[f'COSMOS_BUILD_{endpoint}_URL'] = 'https://staging.example/internal/build-runs'
            request = Mock()
            self.enterContext(patch.object(mercury_client, 'request', request))
            client = mercury_client.Mercury('900', Mock(return_value='credential'))
            client.call(endpoint, path)
            request.assert_called_once_with(f'{base}/build-runs/900/{path}', token='credential', body=None, size=None)

    def test_failed_callback_and_refresh(self):
        os.environ.pop('COSMOS_BUILD_AUTH_EXCHANGE_URL', None)
        for key, value in {'GITHUB_REPOSITORY': 'prtmax/runall', 'GITHUB_RUN_ID': '123',
                           'GITHUB_RUN_ATTEMPT': '2', 'COSMOS_BUILD_CALLBACK_URL': 'https://mercury/internal'}.items():
            os.environ[key] = value
        request = Mock(side_effect=[HTTPError('', 401, '', {}, None), {}])
        self.enterContext(patch.object(mercury_client, 'request', request))
        client = mercury_client.Mercury('900', Mock(side_effect=['old', 'fresh']))
        client.report('finalize', 'failed', 'upstream failed')
        assert request.call_args.args == ('https://mercury/internal/build-runs/900/events',)
        assert request.call_args.kwargs['token'] == 'fresh'
        body = request.call_args.kwargs['body']
        assert (body['status'], body['errorMessage'], body['runAttempt']) == ('failed', 'upstream failed', 2)

    def test_resolve(self):
        for ref, remote, expected in [('latest', 'tag', 'refs/tags/v1.2.3'), ('latest', '', 'main'),
                                      ('feature/one', '', 'feature/one'), ('refs/tags/v1', '', 'refs/tags/v1'),
                                      ('a'*40, '', 'a'*40), ('aaaa', '', 'aaaa')]:
            def git(root, *args, **kwargs):
                if args[0] == 'ls-remote':
                    return remote
                if args[0] == 'rev-parse':
                    return 'a' * 40
            commands = Mock(side_effect=git)
            self.enterContext(patch.object(source, 'git', commands))
            assert source.resolve('.', ref, '1.2.3') == 'a' * 40
            assert any(expected in call.args or expected + '^{commit}' in call.args for call in commands.call_args_list)

    def test_locked_git_packages(self):
        lock = self.root / 'pubspec.lock'
        sha = 'a' * 40
        lock.write_text(f'''packages:
  hosted:
    description:
      url: "https://pub.dev"
    source: hosted
  private_repo:
    description:
      resolved-ref: "{sha}"
      url: "https://github.com/prtmax/demo.git"
    source: git
  external:
    description:
      url: https://github.com/other/demo
      resolved-ref: {sha}
    source: git
''')
        with patch.object(source, 'git', return_value='commit') as git:
            source.mirrors(self.root)
            assert git.call_count == 3
            assert git.call_args.args[-1] == sha
            lock.write_text(lock.read_text().replace(sha, 'bad'))
            with self.assertRaises(ValueError):
                source.mirrors(self.root)

    def test_resources(self):
        data = b'font'
        digest = hashlib.sha256(data).hexdigest()
        resource = dict(ref='font', digest=digest)
        frozen = dict(buildInput=dict(resources=[resource]))
        rows = [dict(resource, size=len(data), contentType='font/woff2')]
        client = Mock()
        client.call.side_effect = [rows, data, rows, b'fake']
        spec.stage_resources(client, frozen, self.root / 'resources')
        assert (self.root / 'resources' / digest).read_bytes() == data
        with self.assertRaises(ValueError):
            spec.stage_resources(client, frozen, self.root / 'tampered')

    def test_frozen_specs(self):
        frozen = json.loads(Path(__file__).with_name('android-apk-spec.json').read_bytes())
        spec.validate(frozen, '900')
        spec.validate(dict(frozen, packagingMode='raw'), '900')
        for invalid in [dict(packagingMode='bad'), dict(buildRunId='901'), dict(targets=['ipa']),
                        dict(targets=['apk', 'apk']), dict(status='pending')]:
            with self.assertRaises(ValueError):
                spec.validate(dict(frozen, **invalid), '900')

    def test_package(self):
        for target in ('apk', 'aab', 'ipa'):
            artifact = self.root / ('app.' + target)
            artifact.write_bytes(b'signed package')
            signed = dict(buildRunId='900', target=target, versionCode=2, versionName='1.0', packageName='app.demo',
                          createdAt='2026-02-01T00:00:00Z', byteSize=artifact.stat().st_size, sha256=uploader.digest(artifact),
                          certSha256='a'*64)
            Path(f'{artifact}.sign.json').write_text(json.dumps(signed))
            frozen = dict(platform='ios' if target == 'ipa' else 'android', targets=[target], appCode='Demo')
            args = (frozen, '900', target, artifact, 'b'*40, self.root)
            bundle, meta = uploader.package(*args)
            assert meta['fileName'] == f'demo-1.0.{target}.zip'
            with zipfile.ZipFile(bundle) as archive:
                manifest = json.loads(archive.read('manifest.yml'))
                assert manifest['sourceCommit'] == 'b'*40
                assert archive.read(manifest['artifacts'][0]['path']) == artifact.read_bytes()
            frozen['packagingMode'] = 'raw'
            frozen['buildInput'] = {'app': {'appCode': frozen.pop('appCode')}}
            raw, meta = uploader.package(*args)
            assert meta['fileName'] == f'demo-1.0.{target}'
            assert raw == artifact and meta['sha256'] == signed['sha256']
            artifact.write_bytes(b'tampered')
            with self.assertRaises(ValueError):
                uploader.package(*args)

    def test_multipart(self):
        for reject in (True, False):
            artifact = self.root / 'package.zip'
            artifact.write_bytes(b'1234567')
            metadata = dict(target='apk', byteSize=7)
            self.enterContext(patch.object(uploader, 'PART_SIZE', 3))
            completed = []
            aborted = []

            def post(endpoint, path, body):
                if path.endswith('/multipart'):
                    return dict(metadata, status='authorized', uploadId='one', partSize=3, partCount=3)
                if path.endswith('/parts'):
                    number = body['partNumber']
                    return dict(partNumber=number, byteSize=3 if number < 3 else 1, url=str(number), headers={})
                if path.endswith('/complete'):
                    completed.append(body)
                    if reject:
                        raise HTTPError('', 422, '', {}, None)
                if path.endswith('/abort'):
                    aborted.append(body)
            client = Mock()
            client.call.side_effect = post
            self.enterContext(patch.object(uploader, 'request', lambda url, upload, headers: url * 32))
            if reject:
                with self.assertRaises(HTTPError):
                    uploader.upload(client, artifact, metadata)
            else:
                uploader.upload(client, artifact, metadata)
            assert completed == [dict(uploadId='one', parts=[dict(partNumber=num, etag=str(num)*32) for num in (1, 2, 3)])]
            assert aborted == ([{'uploadId': 'one'}] if reject else [])

    def test_chunk(self):
        os.environ['BUILD_RUN_ID'] = '1'
        for invalid in ['2,1', '1,1', '1,../a', '1,0']:
            os.environ['BUILD_RUN_IDS'] = invalid
            with self.assertRaises(ValueError):
                cli.run_ids()

    def test_external_actions_use_major_tags(self):
        for file in Path('.github').rglob('*.yml'):
            for action in re.findall(r'\buses:\s*([^\s#]+)', file.read_text()):
                if not action.startswith(('./', 'prtmax/runall/')):
                    assert re.fullmatch(r'[^@]+@v[1-9]\d*', action), (file, action)

    def test_presigned_headers(self):
        for content_type in (None, 'application/octet-stream'):
            handler = mercury_client.PresignedHTTPS()
            mercury_client.build_opener(handler)
            headers = {'Content-Type': content_type} if content_type else {}
            request = mercury_client.Request('https://storage.example/file', data=b'file', method='PUT', headers=headers)
            assert handler.https_request(request).get_header('Content-type') == content_type

    def test_workflows(self):
        for file in Path('.github/workflows').glob('*.yml'):
            text = file.read_text()
            assert all(term not in text for term in ('scripts/', 'setup-node', 'setup-dart', 'cosmos_executor'))
            if file.name not in ('android-build.yml', 'cosmos-build-prod.yml'):
                continue
            jobs = re.split(r'^  ([\w-]+):$', text.split('\njobs:\n')[1], flags=re.M)
            jobs = dict(zip(jobs[1::2], jobs[2::2]))
            assert len(jobs) == 7
            for name, job in jobs.items():
                if name.startswith('build-'):
                    assert '    permissions:\n      contents: read\n    steps:' in job
                    assert 'id-token:' not in job
                    assert 'run: python3 -m runall build' in job
                else:
                    assert f'uses: prtmax/runall/.github/workflows/reusable-{name}.yml@main' in job
            assert 'macos_runner: ${{ inputs.macos_runner' in jobs['sign-ios']
