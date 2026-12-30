import base64
import os
import re
import subprocess
import tarfile
from pathlib import Path

from .uploader import digest

ORIGIN = 'https://github.com/prtmax/orion.git'


def git(root, *args, missing=False):
    env = dict(os.environ, GIT_TERMINAL_PROMPT='0')
    token = env.pop('COSMOS_BUILD_REPOSITORY_TOKEN', '')
    if token:
        basic = base64.b64encode(f'x-access-token:{token}'.encode()).decode()
        env.update(GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0='http.https://github.com/.extraheader',
                   GIT_CONFIG_VALUE_0='Authorization: Basic ' + basic)
    result = subprocess.run(['git', *args], cwd=root, env=env, stdout=subprocess.PIPE, text=True)
    if missing and result.returncode == 2:
        return ''
    result.check_returncode()
    return result.stdout.strip()


def resolve(root, ref, version):
    if ref == 'latest':
        tag = 'refs/tags/v' + version.removeprefix('v')
        git(root, 'check-ref-format', tag)
        ref = tag if git(root, 'ls-remote', '--exit-code', '--refs', 'origin', tag, missing=True) else 'main'
    if not re.fullmatch('[A-Za-z0-9_][A-Za-z0-9_./-]*', ref) or '..' in ref:
        raise ValueError('invalid Orion ref')
    if re.fullmatch('[a-fA-F0-9]{4,39}', ref):
        git(root, 'fetch', '--tags', 'origin', '+refs/heads/*:refs/remotes/origin/*')
        revision = ref
    else:
        git(root, 'fetch', '--depth=1', '--no-tags', 'origin', ref)
        revision = 'FETCH_HEAD'
    sha = git(root, 'rev-parse', '--verify', revision + '^{commit}')
    if not re.fullmatch('[a-f0-9]{40}', sha) or (re.fullmatch('[a-fA-F0-9]{4,40}', ref) and not sha.startswith(ref.lower())):
        raise ValueError('Orion revision mismatch')
    return sha


def locked_git_packages(lock):
    for package in re.split(r'^  \w+:\s*$', lock.read_text(), flags=re.M):
        if not re.search(r'''^    source: ["']?git["']?$''', package, re.M):
            continue
        fields = dict(re.findall(r'''^      (url|resolved-ref): ["']?([^\s"']+)["']?$''', package, re.M))
        yield fields['url'], fields['resolved-ref']


def mirrors(root):
    dependencies = {}
    for lock in root.rglob('pubspec.lock'):
        if lock.is_symlink() or '.git' in lock.parts:
            continue
        for url, sha in locked_git_packages(lock):
            match = re.fullmatch(r'https://github.com/prtmax/([\w.-]+)', url)
            if not match:
                continue
            name = match[1].removesuffix('.git')
            if not re.fullmatch('[a-f0-9]{40}', sha) or not re.fullmatch('[A-Za-z0-9_][A-Za-z0-9_.-]*', name):
                raise ValueError('invalid locked dependency')
            dependencies.setdefault(name, set()).add(sha)
    for name, revisions in dependencies.items():
        mirror = root / '.git/runall-mirrors' / (name + '.git')
        git(root, 'clone', '--mirror', f'https://github.com/prtmax/{name}.git', str(mirror.absolute()))
        for sha in revisions:
            if git(mirror, 'cat-file', '-t', sha) != 'commit':
                raise ValueError('missing locked revision')
            git(mirror, 'update-ref', f'refs/runall/locked/{sha}', sha)


def checkout(build, directory, cache):
    source = build['source']
    if source['repository'] not in ('prtmax/orion', ORIGIN, ORIGIN[:-4]):
        raise ValueError('unexpected source repository')
    ref = source.get('ref', '').strip() or source['commit']
    version = build['app']['versionName'] if ref == 'latest' else ''
    key = (ref, version)
    if key not in cache:
        root = directory / f'checkout-{len(cache)}'
        root.mkdir()
        git(root, 'init', '-q')
        git(root, 'remote', 'add', 'origin', ORIGIN)
        sha = resolve(root, ref, version)
        git(root, 'checkout', '--detach', sha)
        lock = root / 'pubspec.lock'
        if lock.is_symlink() or not lock.is_file():
            raise ValueError('missing Orion lockfile')
        lock_hash = digest(lock)
        archive = directory / 'sources' / (sha + '.tar')
        if not archive.exists():
            mirrors(root)
            with tarfile.open(archive, 'x') as output:
                output.add(root, arcname='workspace')
        cache[key] = sha, lock_hash
    sha, lock_hash = cache[key]
    if not source.get('ref') and source.get('lockDigest') and source['lockDigest'] != lock_hash:
        raise ValueError('Orion lock digest mismatch')
    return sha
