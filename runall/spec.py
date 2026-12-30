import hashlib
import json
import re
from urllib.parse import urlencode


def validate(spec, run_id):
    if spec['status'] != 'ready' or spec.get('buildRunId', run_id) != run_id:
        raise ValueError('invalid spec identity')
    targets = spec['targets']
    allowed = {'android': {'apk', 'aab'}, 'ios': {'ipa'}}[spec['platform']]
    if not targets or not set(targets) <= allowed or len(set(targets)) != len(targets):
        raise ValueError('invalid build targets')
    if spec.get('packagingMode', 'bundle') not in ('bundle', 'raw'):
        raise ValueError('invalid packaging mode')
    return spec


def stage_resources(client, spec, directory):
    expected = {}
    for item in spec['buildInput']['resources']:
        ref, digest = item['ref'], item['digest']
        if not re.fullmatch('[a-f0-9]{64}', digest) or expected.setdefault(ref, digest) != digest:
            raise ValueError('invalid frozen resource')
    directory.mkdir()
    rows = client.call('SPEC', 'packaging-resources') if expected else []
    if len(rows) != len(expected):
        raise ValueError('unexpected resource count')
    index = {}
    for row in rows:
        ref, size = row['ref'], row['size']
        digest = expected.pop(ref)
        if row['digest'] != digest or size < 0:
            raise ValueError('invalid resource descriptor')
        path = f'packaging-resources/{digest}?' + urlencode({'ref': ref})
        data = client.call('SPEC', path, size=size)
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError('invalid resource digest')
        index[ref] = digest
        (directory / digest).write_bytes(data)
    (directory / 'resources.json').write_text(json.dumps(index))
