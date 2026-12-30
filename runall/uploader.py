import hashlib
import json
import re
import zipfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
from pathlib import Path
from urllib.error import HTTPError

from .mercury_client import request

PART_SIZE = 16 << 20


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def package(spec, run_id, target, artifact, commit, directory, override=None):
    mode = override or spec.get('packagingMode', 'bundle')
    receipt = Path(f'{artifact}.sign.json')
    if (artifact.is_symlink() or receipt.is_symlink() or not artifact.is_file()
            or not receipt.is_file() or target not in spec['targets']
            or target not in ('apk', 'aab', 'ipa') or artifact.suffix != '.' + target):
        raise ValueError('invalid signed artifact')
    signed = json.loads(receipt.read_bytes())
    size = artifact.stat().st_size
    sha = digest(artifact)
    if (not size or signed['buildRunId'] != run_id or signed['target'] != target
            or signed['byteSize'] != size or signed['sha256'] != sha
            or not re.fullmatch('[0-9a-f]{64}', signed['certSha256'])
            or not re.fullmatch('[0-9a-f]{40}', commit)):
        raise ValueError('signed artifact receipt mismatch')
    code = spec.get('appCode') or spec.get('buildInput', {}).get('app', {}).get('appCode') or spec.get('appKey') or 'app'
    name = re.sub('[^a-zA-Z0-9._-]+', '-', f"{code.lower()}-{signed['versionName']}")
    name = re.sub(r'\.+', '.', name)[:247].strip('._-')
    if not name:
        raise ValueError('invalid package name')
    name += '.' + target
    mime = 'application/vnd.android.package-archive' if target == 'apk' else 'application/octet-stream'
    metadata = dict(target=target, fileName=name, contentType=mime, byteSize=size, sha256=sha)
    if mode == 'raw':
        return artifact, metadata
    if mode != 'bundle':
        raise ValueError('unknown packaging mode')
    manifest = dict(schemaVersion=1, platform=spec['platform'], packageName=signed['packageName'],
                    versionName=signed['versionName'], buildNumber=str(signed['versionCode']),
                    buildRunId=run_id, createdAt=signed['createdAt'], sourceCommit=commit,
                    artifacts=[dict(metadata, path=name, signing={'certSha256': signed['certSha256']})])
    bundle = directory / (name + '.zip')
    with zipfile.ZipFile(bundle, 'x') as archive:
        archive.writestr('manifest.yml', json.dumps(manifest))
        archive.write(artifact, name)
    return bundle, dict(metadata, fileName=bundle.name, contentType='application/zip',
                        byteSize=bundle.stat().st_size, sha256=digest(bundle))


def upload(client, path, metadata):
    size = metadata['byteSize']
    multipart = size >= PART_SIZE * 2
    base = 'artifact-uploads'
    target = metadata['target']

    def post(route, body):
        return client.call('ARTIFACT_UPLOAD', base + route, body)

    grant = post('/multipart' if multipart else '', metadata)
    if any(grant[key] != value for key, value in metadata.items()):
        raise ValueError('grant mismatch')
    if grant['status'] in ('verifying', 'verified', 'downloadable'):
        return
    if grant['status'] != 'authorized':
        raise ValueError('upload rejected')
    if not multipart:
        request(grant['url'], upload=path.read_bytes(), headers=grant['headers'])
        post(f'/{target}/complete', dict(metadata, status='authorized', objectKey=grant['objectKey']))
        return
    route = f'/{target}/multipart/'
    session = {'uploadId': grant['uploadId']}

    def part(number):
        offset = (number - 1) * PART_SIZE
        with path.open('rb') as stream:
            stream.seek(offset)
            data = stream.read(PART_SIZE)
        for attempt in range(3):
            signed = post(route + 'parts', dict(session, partNumber=number))
            if signed['partNumber'] != number or signed['byteSize'] != len(data):
                raise ValueError('part grant mismatch')
            try:
                etag = request(signed['url'], upload=data, headers=signed['headers'])
                break
            except HTTPError as error:
                if error.code != 403 or attempt == 2:
                    raise
        if not re.fullmatch(r'("?)[0-9A-Fa-f]{32}\1', etag):
            raise ValueError('invalid part ETag')
        return dict(partNumber=number, etag=etag)

    try:
        count = grant['partCount']
        if grant['partSize'] != PART_SIZE or count != (size + PART_SIZE - 1) // PART_SIZE or count > 32:
            raise ValueError('invalid multipart grant')
        with ThreadPoolExecutor(max_workers=3) as pool:
            parts = list(pool.map(part, range(1, count + 1)))
        post(route + 'complete', dict(session, parts=parts))
    except Exception:
        with suppress(Exception):
            post(route + 'abort', session)
        raise
