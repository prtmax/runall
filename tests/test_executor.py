import json
import re
import zipfile
from pathlib import Path
from unittest.mock import Mock
from urllib.error import HTTPError

import pytest
import yaml

from runall import auth, cli, mercury_client, source, spec, uploader


def fixture(name):
    return json.loads(Path(__file__).with_name(name).read_bytes())


def test_exchange(monkeypatch):
    monkeypatch.setenv('ACTIONS_ID_TOKEN_REQUEST_URL', 'https://issuer/job?x=1')
    monkeypatch.setenv('ACTIONS_ID_TOKEN_REQUEST_TOKEN', 'request')
    monkeypatch.setenv('COSMOS_BUILD_AUTH_EXCHANGE_URL', 'https://mercury/exchange')
    request = Mock(side_effect=[{'value': 'assertion'}, {'accessToken': 'credential'}])
    monkeypatch.setattr(auth, 'request', request)
    assert auth.exchange('900') == 'credential'
    assert request.call_args_list[0].args[0].endswith('&audience=cosmos-build')
    request.assert_called_with('https://mercury/exchange', body={'runId': '900', 'githubOidcToken': 'assertion'})
    monkeypatch.delenv('ACTIONS_ID_TOKEN_REQUEST_TOKEN')
    with pytest.raises(KeyError):
        auth.exchange('900')


@pytest.mark.parametrize('endpoint,path', [('SPEC', 'spec'), ('CALLBACK', 'events'),
    ('SIGN_MATERIAL', 'android-signing'), ('ARTIFACT_UPLOAD', 'artifact-uploads/multipart')])
def test_routes_follow_authenticated_mercury(monkeypatch, endpoint, path):
    base = 'https://production.example/api/v1/runtime/internal'
    monkeypatch.setenv('COSMOS_BUILD_AUTH_EXCHANGE_URL', base + '/build-auth/exchange/')
    monkeypatch.setenv(f'COSMOS_BUILD_{endpoint}_URL', 'https://staging.example/internal/build-runs')
    request = Mock()
    monkeypatch.setattr(mercury_client, 'request', request)
    client = mercury_client.Mercury('900', Mock(return_value='credential'))
    client.call(endpoint, path)
    request.assert_called_once_with(f'{base}/build-runs/900/{path}', token='credential', body=None, size=None)


def test_failed_callback_and_refresh(monkeypatch):
    monkeypatch.delenv('COSMOS_BUILD_AUTH_EXCHANGE_URL', raising=False)
    for key, value in {'GITHUB_REPOSITORY': 'prtmax/runall', 'GITHUB_RUN_ID': '123',
                       'GITHUB_RUN_ATTEMPT': '2', 'COSMOS_BUILD_CALLBACK_URL': 'https://mercury/internal'}.items():
        monkeypatch.setenv(key, value)
    request = Mock(side_effect=[HTTPError('', 401, '', {}, None), {}])
    monkeypatch.setattr(mercury_client, 'request', request)
    client = mercury_client.Mercury('900', Mock(side_effect=['old', 'fresh']))
    client.report('finalize', 'failed', 'upstream failed')
    assert request.call_args.args == ('https://mercury/internal/build-runs/900/events',)
    assert request.call_args.kwargs['token'] == 'fresh'
    body = request.call_args.kwargs['body']
    assert (body['status'], body['errorMessage'], body['runAttempt']) == ('failed', 'upstream failed', 2)


@pytest.mark.parametrize('ref,remote,expected', [('latest', 'tag', 'refs/tags/v1.2.3'), ('latest', '', 'main'),
    ('feature/one', '', 'feature/one'), ('refs/tags/v1', '', 'refs/tags/v1'), ('a'*40, '', 'a'*40), ('aaaa', '', 'aaaa')])
def test_resolve(monkeypatch, ref, remote, expected):
    def git(root, *args, **kwargs):
        if args[0] == 'ls-remote':
            return remote
        if args[0] == 'rev-parse':
            return 'a' * 40
    commands = Mock(side_effect=git)
    monkeypatch.setattr(source, 'git', commands)
    assert source.resolve('.', ref, '1.2.3') == 'a' * 40
    assert any(expected in call.args or expected + '^{commit}' in call.args for call in commands.call_args_list)


def test_frozen_specs():
    assert spec.validate(fixture('build-v4.json'), '1')['schemaVersion'].endswith('v4')
    frozen = fixture('android-apk-spec.json')
    frozen['inputDigest'] = spec.canonical_digest(frozen['buildInput'])
    assert frozen['inputDigest'] == '1b15a84b1ae4a7743da99ac4e63b1fc548591e5a31eac5e568fb947fa5568b75'
    facts = {key: frozen[key] for key in spec.FACTS}
    frozen['specDigest'] = spec.canonical_digest(facts)
    spec.validate(frozen, '900')
    frozen['packagingMode'] = 'raw'
    with pytest.raises(ValueError):
        spec.validate(frozen, '900')
    frozen['specDigest'] = spec.canonical_digest(dict(facts, packagingMode='raw'))
    spec.validate(frozen, '900')


@pytest.mark.parametrize('target', ['apk', 'aab', 'ipa'])
def test_package(tmp_path, target):
    artifact = tmp_path / ('app.' + target)
    artifact.write_bytes(b'signed package')
    signed = dict(buildRunId='900', target=target, versionCode=2, versionName='1.0', packageName='app.demo',
                  createdAt='2026-02-01T00:00:00Z', byteSize=artifact.stat().st_size, sha256=uploader.digest(artifact),
                  certSha256='a'*64)
    Path(f'{artifact}.sign.json').write_text(json.dumps(signed))
    frozen = dict(platform='ios' if target == 'ipa' else 'android', targets=[target], appCode='Demo')
    args = (frozen, '900', target, artifact, 'b'*40, tmp_path)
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
    with pytest.raises(ValueError):
        uploader.package(*args)


@pytest.mark.parametrize('reject', [True, False])
def test_multipart(tmp_path, monkeypatch, reject):
    artifact = tmp_path / 'package.zip'
    artifact.write_bytes(b'1234567')
    metadata = dict(target='apk', byteSize=7)
    monkeypatch.setattr(uploader, 'PART_SIZE', 3)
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
    monkeypatch.setattr(uploader, 'request', lambda url, upload, headers: url * 32)
    if reject:
        with pytest.raises(HTTPError):
            uploader.upload(client, artifact, metadata)
    else:
        uploader.upload(client, artifact, metadata)
    assert completed == [dict(uploadId='one', parts=[dict(partNumber=num, etag=str(num)*32) for num in (1, 2, 3)])]
    assert aborted == ([{'uploadId': 'one'}] if reject else [])


def test_chunk(monkeypatch):
    monkeypatch.setenv('BUILD_RUN_ID', '1')
    for invalid in ['2,1', '1,1', '1,../a', '1,0']:
        monkeypatch.setenv('BUILD_RUN_IDS', invalid)
        with pytest.raises(ValueError):
            cli.run_ids()


def test_external_actions_use_major_tags():
    for file in Path('.github').rglob('*.yml'):
        for action in re.findall(r'\buses:\s*([^\s#]+)', file.read_text()):
            if not action.startswith(('./', 'prtmax/runall/')):
                assert re.fullmatch(r'[^@]+@v[1-9]\d*', action), (file, action)


@pytest.mark.parametrize('content_type', [None, 'application/octet-stream'])
def test_presigned_headers(content_type):
    handler = mercury_client.PresignedHTTPS()
    mercury_client.build_opener(handler)
    headers = {'Content-Type': content_type} if content_type else {}
    request = mercury_client.Request('https://storage.example/file', data=b'file', method='PUT', headers=headers)
    assert handler.https_request(request).get_header('Content-type') == content_type


def test_workflows():
    for file in Path('.github/workflows').glob('*.yml'):
        text = file.read_text()
        assert all(term not in text for term in ('scripts/', 'setup-node', 'setup-dart', 'cosmos_executor'))
        jobs = yaml.safe_load(text)['jobs']
        if 'build-android' in jobs:
            assert len(jobs) == 7
            for name, job in jobs.items():
                if name.startswith('build-'):
                    assert job['permissions'] == {'contents': 'read'}
                    assert any(step.get('run') == 'python3 -m runall build' for step in job['steps'])
                else:
                    assert job['uses'].endswith('@main')
