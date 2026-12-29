import os
import re
import subprocess
import zipfile
from collections import defaultdict
from pathlib import Path


def fields(data):
    position = 0

    def varint():
        nonlocal position
        value = 0
        for shift in range(0, 64, 7):
            byte = data[position]
            position += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value
        raise ValueError('invalid manifest integer')

    result = defaultdict(list)
    while position < len(data):
        number, kind = divmod(varint(), 8)
        if not number or kind not in (0, 1, 2, 5):
            raise ValueError('invalid manifest field')
        if kind == 0:
            result[number].append(varint())
        else:
            length = varint() if kind == 2 else {1: 8, 5: 4}[kind]
            if position + length > len(data):
                raise ValueError('truncated manifest')
            result[number].append(data[position:position + length])
            position += length
    return result


def bundle_identity(path):
    with zipfile.ZipFile(path) as archive:
        entry = archive.getinfo('base/manifest/AndroidManifest.xml')
        if entry.file_size > 8 << 20:
            raise ValueError('oversized Android manifest')
        root = fields(fields(archive.read(entry))[1][0])
    if root[3] != [b'manifest']:
        raise ValueError('invalid AAB manifest')
    attributes = {}
    for raw in root[4]:
        attr = fields(raw)
        name = attr[2][0].decode()
        if name not in ('package', 'versionName', 'versionCode'):
            continue
        if name in attributes:
            raise ValueError('duplicate manifest attribute')
        value = attr.get(3, [b''])[0].decode()
        if not value:
            item = fields(attr[6][0])
            if item[7]:
                primitive = fields(item[7][0])
                value = str((primitive[6] or primitive[7])[0])
            else:
                value = fields((item[2] or item[3])[0])[1][0].decode()
        attributes[name] = value
    return attributes['package'], attributes['versionName'], attributes['versionCode']


def sign_android(source, output, app, material, directory, keystore):
    env = dict(os.environ, STORE_PASS=material['keystorePassword'],
               KEY_PASS=material.get('keyPassword') or material['keystorePassword'], LC_ALL='C')
    tools = Path(env.get('ANDROID_HOME') or env.get('ANDROID_SDK_ROOT', '')) / 'build-tools'
    if tools.is_absolute() and tools.is_dir():
        versions = sorted(path for path in tools.iterdir() if (path / 'apksigner').exists())
        if versions:
            env['PATH'] = f"{versions[-1]}:{env['PATH']}"

    def run(*args):
        return subprocess.check_output(args, text=True, env=env)

    alias = material['keyAlias']
    apk = source.suffix == '.apk'
    if apk:
        badging = run('aapt', 'dump', 'badging', source)
        identity = re.search(r"^package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'", badging, re.M)
        actual = identity.group(1, 3, 2) if identity else None
        aligned = directory / 'aligned.apk'
        run('zipalign', '-f', '-p', '4', source, aligned)
        command = ['apksigner', 'sign', '--ks', keystore, '--ks-pass', 'env:STORE_PASS',
                   '--key-pass', 'env:KEY_PASS', '--ks-key-alias', alias, '--out', output, aligned]
    else:
        actual = bundle_identity(source)
        command = ['jarsigner', '-keystore', keystore, '-storepass:env', 'STORE_PASS',
                   '-keypass:env', 'KEY_PASS', '-signedjar', output, source, alias]
    if actual != (app['applicationId'], app['versionName'], str(app['versionCode'])):
        raise ValueError('Android package identity mismatch')
    try:
        run(*command)
    except subprocess.CalledProcessError:
        if env['KEY_PASS'] == env['STORE_PASS']:
            raise
        env['KEY_PASS'] = env['STORE_PASS']
        run(*command)
    if apk:
        certificates = run('apksigner', 'verify', '--print-certs', output)
        match = re.search(r'certificate SHA-256 digest:\s*([a-fA-F0-9]+)', certificates)
    else:
        run('jarsigner', '-verify', output)
        certificates = run('keytool', '-printcert', '-jarfile', output)
        match = re.search(r'SHA256:\s*([A-Fa-f0-9:]+)', certificates)
    if not match:
        raise ValueError('missing Android certificate')
    return match[1].replace(':', '').lower()
