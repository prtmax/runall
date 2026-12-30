import hashlib
import plistlib
import re
import shutil
import subprocess
from pathlib import Path
from zipfile import ZipFile

from .uploader import digest


def binary(bundle):
    executable = plistlib.loads((bundle / 'Info.plist').read_bytes())['CFBundleExecutable']
    if not re.fullmatch(r'[a-zA-Z0-9_.-]+', executable) or not (bundle / executable).is_file():
        raise ValueError(f'invalid executable in {bundle.name}')
    return bundle / executable


def stage(run, root, reference, destination):
    name = destination.name
    if not re.fullmatch(r'libswift[A-Za-z0-9_.-]*\.dylib', name) or destination.is_symlink():
        raise ValueError('invalid Swift library')
    arches = run('xcrun', 'lipo', '-archs', reference).decode().split()
    if not arches:
        raise ValueError('missing binary architectures')
    failure = None
    for folder in dict.fromkeys([root / 'swift-5.0', root / 'swift', *sorted(root.glob('swift-*'))]):
        runtime = folder / 'iphoneos' / name
        if not runtime.is_file() or not runtime.stat().st_size:
            continue
        try:
            available = run('xcrun', 'lipo', '-archs', runtime).decode().split()
            if not set(arches).issubset(available):
                continue
            if set(arches) == set(available):
                shutil.copyfile(runtime, destination)
            else:
                flag = '-thin' if len(arches) == 1 else '-extract'
                options = [arg for arch in arches for arg in (flag, arch)]
                run('xcrun', 'lipo', runtime, *options, '-output', destination)
            if destination.stat().st_size:
                return
        except subprocess.CalledProcessError as error:
            destination.unlink(missing_ok=True)
            failure = error
    if failure:
        raise failure
    raise ValueError(f'no matching iphoneos slices for {name}: {arches}')


def prepare(run, runner, directory):
    frameworks = runner / 'Frameworks'
    if frameworks.is_symlink():
        raise ValueError('invalid Frameworks symlink')
    frameworks.mkdir(exist_ok=True)
    root = Path(run('xcrun', '--find', 'swiftc').decode().strip()).parent.parent / 'lib'
    main = binary(runner)
    pending = [main]
    for entry in runner.rglob('*'):
        if entry.is_symlink():
            continue
        if entry.suffix in ('.framework', '.appex', '.app') and entry.is_dir():
            pending.append(binary(entry))
        elif entry.suffix == '.dylib' and entry.is_file():
            pending.append(entry)
    while pending:
        linked = run('xcrun', 'otool', '-L', *pending).decode()
        pending = []
        for name in re.findall(r'(?m)^\s*@rpath/(libswift\S*\.dylib)\s', linked):
            if '/' in name:
                raise ValueError('invalid Swift library path')
            library = frameworks / name
            if not library.exists():
                stage(run, root, main, library)
                pending.append(library)
    for library in frameworks.glob('libswift*.dylib'):
        if library.is_symlink() or not library.is_file():
            raise ValueError('invalid Swift library')
        support = directory / 'SwiftSupport/iphoneos'
        support.mkdir(parents=True, exist_ok=True)
        stage(run, root, library, support / library.name)


def verify(output, directory):
    with ZipFile(output) as archive:
        for library in (directory / 'SwiftSupport/iphoneos').glob('*.dylib'):
            with archive.open(library.relative_to(directory).as_posix()) as stream:
                if hashlib.file_digest(stream, 'sha256').hexdigest() != digest(library):
                    raise ValueError(f'invalid SwiftSupport entry: {library.name}')
