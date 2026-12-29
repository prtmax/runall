import hashlib
import json
import re
from pathlib import Path
from urllib.parse import urlencode, urlsplit

import jsonschema
import rfc8785

SCHEMAS = Path(__file__).parent / 'schema'
FACTS = ('schemaVersion', 'tenantId', 'appId', 'configRevision', 'catalogId',
         'platform', 'targets', 'buildInput', 'inputDigest', 'artifactPrefix')


def canonical_digest(value):
    return hashlib.sha256(rfc8785.dumps(value)).hexdigest()


def validate_offline(build):
    schema = json.loads((SCHEMAS / 'native-contracts.schema.json').read_bytes())
    jsonschema.Draft202012Validator({'$defs': schema['$defs'], '$ref': '#/$defs/NativeBuildInputV4'}).validate(build)
    runtime = build['environment']['runtimeBaseUrl']
    uri = urlsplit(runtime)
    if (uri.scheme not in ('http', 'https') or not uri.hostname or uri.username is not None
            or uri.fragment or uri.query or re.search(r'[\s\\]|%(?![\da-fA-F]{2})', runtime)):
        raise ValueError('invalid runtime URL')
    scope = dict(appId=build['appId'], tenantId=build['tenantId'], runtimeBaseUri=runtime,
                 environment=build['environment']['name'])
    schemas = json.loads((SCHEMAS / 'offline-payloads.schema.json').read_bytes())
    datasets = [('platform.app-shell', 128 << 10), ('device.printer-catalog', 4 << 20)]
    for seed, (name, limit) in zip(build['offlineDatasets'], datasets, strict=True):
        payload = seed['payloadJson'].encode()
        identity = dict(datasetId=name, scope=scope, envelopeVersion=1, schemaVersion=1,
                        sha256=hashlib.sha256(payload).hexdigest())
        if (len(payload) > limit or any(seed[key] != value for key, value in identity.items())
                or seed['revision'] != canonical_digest(identity)):
            raise ValueError('offline dataset mismatch')
        decoded = json.loads(payload)
        if name == 'platform.app-shell':
            jsonschema.Draft202012Validator(dict(schemas, **{'$ref': '#/components/schemas/RuntimeShell'})).validate(decoded)
        else:
            validator = jsonschema.Draft202012Validator(dict(schemas, **{'$ref': '#/components/schemas/RuntimePrinterModel'}))
            for model in decoded['models']:
                validator.validate(model)


def validate(spec, run_id):
    build = spec['buildInput']
    version = spec['schemaVersion']
    if (spec['status'] != 'ready' or spec.get('buildRunId', run_id) != run_id
            or not re.fullmatch(r'cosmos\.native-build\.v[1-4]', version)
            or any(spec[key] != build[key] for key in ('schemaVersion', 'tenantId', 'appId'))
            or spec['catalogId'] != build['source']['catalogId']):
        raise ValueError('invalid spec identity')
    targets = spec['targets']
    allowed = {'android': {'apk', 'aab'}, 'ios': {'ipa'}}[spec['platform']]
    if not targets or not set(targets) <= allowed or len(set(targets)) != len(targets):
        raise ValueError('invalid build targets')
    facts = {key: spec[key] for key in FACTS}
    mode = spec.get('packagingMode', 'bundle')
    if mode == 'raw':
        facts['packagingMode'] = mode
    elif mode != 'bundle':
        raise ValueError('invalid packaging mode')
    if canonical_digest(build) != spec['inputDigest'] or canonical_digest(facts) != spec['specDigest']:
        raise ValueError('frozen digest mismatch')
    if version.endswith('v1'):
        if 'appearance' in build:
            raise ValueError('unexpected appearance')
    else:
        appearance = build['appearance']
        styles = appearance['styles']
        keys = {item['styleKey'] for item in styles}
        if (appearance['version'] != 'app-appearance.v1' or len(keys) != len(styles)
                or not all(keys) or appearance['defaultStyleKey'] not in keys):
            raise ValueError('invalid appearance')
        for item in styles:
            if not item['features'] or item['defaultThemeRef'] not in {theme['themeRef'] for theme in item['themes']}:
                raise ValueError('missing default theme')
    if version.endswith('v3') and not isinstance(build['homeSeed'], dict):
        raise ValueError('missing home seed')
    if version.endswith('v4'):
        validate_offline(build)
    return spec


def stage_resources(client, spec, directory):
    expected = {}
    for item in spec['buildInput']['resources']:
        ref, digest = item['ref'], item['digest']
        if not re.fullmatch('[a-f0-9]{64}', digest) or expected.setdefault(ref, digest) != digest:
            raise ValueError('invalid frozen resource')
    directory.mkdir()
    rows = client.call('SPEC', 'packaging-resources') if expected else []
    if len(rows) != len(expected) or len(rows) > 512:
        raise ValueError('unexpected resource count')
    remaining = 36 << 20
    index = {}
    for row in rows:
        ref, size = row['ref'], row['size']
        digest = expected.pop(ref)
        if (row['digest'] != digest or not 0 < size <= remaining or row['contentType'] not in
                ('image/png', 'image/svg+xml', 'image/webp', 'application/zip')):
            raise ValueError('invalid resource descriptor')
        remaining -= size
        path = f'packaging-resources/{digest}?' + urlencode({'ref': ref})
        data = client.call('SPEC', path, size=size)
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError('invalid resource digest')
        index[ref] = digest
        (directory / digest).write_bytes(data)
    (directory / 'resources.json').write_text(json.dumps(index))
