"""The pinned palera1n, checkra1n, Dopamine and Amethyst, downloaded once into the shared Orchard cache.

The cache is the graphical installer's (orchard): `~/Library/Caches/orchard` on macOS,
`$XDG_CACHE_HOME/orchard` or `~/.cache/orchard` elsewhere, or the one there under its old
name `orchard2` until a newer orchard has moved it. A release file is stored as
`files/sha256-<hash>`, exactly as the installer names it, so a file either one downloaded is
not downloaded again. Unpacked executables live under `tools/`. Every file is checked against
its pinned size and SHA-256 before it is used; nothing unverified is ever run.
"""
import hashlib
import io
import os
import pathlib
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

from image_format import require

PALERA1N_RELEASE = 'https://github.com/palera1n/palera1n/releases/download/v3.0.0-beta.4'
CHECKRA1N_RELEASE = 'https://assets.checkra.in/downloads'
DOPAMINE_RELEASE = 'https://github.com/opa334/Dopamine/releases/download/3.0.13'
AMETHYST_RELEASE = 'https://github.com/staturnzz/amethyst/releases/download/v1.1'
XTOOL_RELEASE = 'https://github.com/xtool-org/xtool/releases/download/2.0.0-beta.2'

# Kept identical to OrchardLinux/tools' crates/flow/src/assets.rs PALERA1N_PINS (v3.0.0-beta.4).
# (tool, os, arch) -> pin. `member` is the executable inside the package. `bundle` keeps the
# whole macOS app, because checkra1n loads a library from next to its executable.
PINS = {
    ('palera1n', 'macos', 'arm64'): dict(
        url=PALERA1N_RELEASE + '/palera1n-macos-universal.dmg', size=17_602_201,
        sha256='f61de50eea582c2647c55602c70251e8b20b867436a1a299a53a946f52bda296', package='dmg',
        member='palera1n.app/Contents/MacOS/palera1n',
        executable_sha256='b7e5d082e7bd5dbd03d47bc4ad7b1438a98d4cf4185c7f9599fa10df06f7020e'),
    ('palera1n', 'linux', 'arm64'): dict(
        url=PALERA1N_RELEASE + '/palera1n-linux-arm64.tar.gz', size=5_285_880,
        sha256='29f308fcfa5f2aa831b475fd9bba1318e4dc5de4ac4e2bc9516314b9232c56a0', package='tar.gz',
        member='bin/palera1n',
        executable_sha256='edf1f4a98865c4326d71b3ed975cd050076082c0da4787bce4ea535c7c8d9b2b'),
    ('palera1n', 'linux', 'x86_64'): dict(
        url=PALERA1N_RELEASE + '/palera1n-linux-x86_64.tar.gz', size=5_345_769,
        sha256='eb636e5f84c49804a4d34f6d2a7be22210aaaaefeaf6a463345644e60e26b084', package='tar.gz',
        member='bin/palera1n',
        executable_sha256='6aac0aee825cea96656d8d873944065a7b6ab89b5fa97582b8d0d5c23a14f1b9'),
    # checkra1n 0.12.4 beta, the last release (iOS 12.0-14.8.1). Its download URLs carry the
    # file's SHA-256. The macOS build is x86_64 only and runs under Rosetta on Apple silicon.
    ('checkra1n', 'macos', 'arm64'): dict(
        url=CHECKRA1N_RELEASE + '/macos/754bb6ec4747b2e700f01307315da8c9c32c8b5816d0fe1e91d1bdfc298fe07b/'
        'checkra1n%20beta%200.12.4.dmg', size=7_408_832,
        sha256='754bb6ec4747b2e700f01307315da8c9c32c8b5816d0fe1e91d1bdfc298fe07b', package='dmg',
        member='checkra1n.app/Contents/MacOS/checkra1n', bundle=True,
        executable_sha256='97aa3bdf24d54d071422e10b070502a2a36fc5b519cb5e728c512c1f2fda53b8'),
    ('checkra1n', 'linux', 'arm64'): dict(
        url=CHECKRA1N_RELEASE + '/linux/cli/arm64/43019a573ab1c866fe88edb1f2dd5bb38b0caf135533ee0d6e3ed720256b89d0/checkra1n',
        size=10_659_208, sha256='43019a573ab1c866fe88edb1f2dd5bb38b0caf135533ee0d6e3ed720256b89d0',
        package='executable', member=None, executable_sha256=None),
    ('checkra1n', 'linux', 'x86_64'): dict(
        url=CHECKRA1N_RELEASE + '/linux/cli/x86_64/dac9968939ea6e6bfbdedeb41d7e2579c4711dc2c5083f91dced66ca397dc51d/checkra1n',
        size=10_360_264, sha256='dac9968939ea6e6bfbdedeb41d7e2579c4711dc2c5083f91dced66ca397dc51d',
        package='executable', member=None, executable_sha256=None),
}
# Dopamine 3.0.13, for the route without DFU: Resize APFS is put into it (embed.py) and the
# result installed on the device, so one file serves every computer. It is ad-hoc signed: the
# user signs the app for sideloading (sideload.py). Changing this pin: docs/updating-dopamine.md.
DOPAMINE = dict(url=DOPAMINE_RELEASE + '/Dopamine.ipa', size=55_422_988,
                sha256='3664edd737cc672af5d9036d2d1513fb1d50784f0c0cfd49cc6e651b8c665e14', package='file',
                member=None, executable_sha256=None)
for _system in ('macos', 'linux'):
    for _arch in ('arm64', 'x86_64'):
        PINS[('dopamine', _system, _arch)] = DOPAMINE
# Amethyst 1.1, the route without DFU on iOS 12 and 13: the official release's files serve as
# they are, except its executable, which is stripped and so has no names to call. The release
# build compiles that executable from the same tag's source, unchanged and unstripped
# (build-amethyst.sh, AMETHYST_SOURCE), and embed.py puts it in place of the official one.
# Changing this pin: docs/updating-amethyst.md.
AMETHYST = dict(url=AMETHYST_RELEASE + '/Amethyst.ipa', size=115_881_245,
                sha256='65fad9542e3d73246d602b7ee259055928978650f4e93b8f93a513da8266f3b4', package='file',
                member=None, executable_sha256=None)
for _system in ('macos', 'linux'):
    for _arch in ('arm64', 'x86_64'):
        PINS[('amethyst', _system, _arch)] = AMETHYST
# The commit of Amethyst's v1.1 tag, whose source build-amethyst.sh compiles.
AMETHYST_SOURCE = dict(repository='https://github.com/staturnzz/amethyst.git',
                       commit='61ce86d7d3f00e5395f4d42bebda0e5dce04946a')
# xtool 2.0.0-beta.2 signs the app with the user's Apple ID and installs it (sideload.py).
# The beta, not 1.24.0: it has the anisette crash fix (#422) and the provisioning-profile
# conflict fix (#430) that re-signing every 7 days runs into; its Apple login already
# sends the anisette provider's user agent (as omarchy-apple-dev's fork tests).
PINS[('xtool', 'linux', 'arm64')] = dict(
    url=XTOOL_RELEASE + '/xtool-aarch64.AppImage', size=65_292_808,
    sha256='954da46b983f87596bf8500365b2b5458b27d5394f95c6ec579423bb690ec910', package='executable',
    member=None, executable_sha256=None)
PINS[('xtool', 'linux', 'x86_64')] = dict(
    url=XTOOL_RELEASE + '/xtool-x86_64.AppImage', size=67_795_448,
    sha256='512fce299d48b0c59e7bd32787a07ecd018d61a529ed17757b9019d709a667fd', package='executable',
    member=None, executable_sha256=None)
PINS[('xtool', 'macos', 'arm64')] = PINS[('xtool', 'macos', 'x86_64')] = dict(
    url=XTOOL_RELEASE + '/xtool.app.zip', size=46_999_993,
    sha256='93e780e4b4f96ba6d48b365bdfe9ae501f111f5dbb751a0d34b9e1317f5428db', package='zip',
    member='xtool.app/Contents/MacOS/xtool', bundle=True,
    executable_sha256='ebc400c1479accdd33da9f1905e11d0caaf400d0c087160ce916e4f243b06020')
PINS[('palera1n', 'macos', 'x86_64')] = PINS[('palera1n', 'macos', 'arm64')]
PINS[('checkra1n', 'macos', 'x86_64')] = PINS[('checkra1n', 'macos', 'arm64')]

# OpenSSH 9.7p1 from Procursus's rootless repository, for the opt-in SSH server of the route
# without DFU (launcher.py --ssh, embed.py). Two programs are taken from the packages; every
# library they load is already in Dopamine's bootstrap (embed.BOOTSTRAP_LIBRARIES).
# Procursus has no rootless libtommath or libtomcrypt, so its dropbear cannot be used.
PROCURSUS = 'https://apt.procurs.us/pool/main/iphoneos-arm64-rootless/1800'
SSH = {
    'sshd': dict(
        url=PROCURSUS + '/openssh/openssh-server_9.7p1-1_iphoneos-arm64.deb', size=381_430,
        sha256='98ee1f2ee0987bccb12a24f84010238920d2677c1c17141fb90b54a34934dd9c', package='deb',
        member='var/jb/usr/sbin/sshd',
        executable_sha256='763b27046d6720a4383c783be04f7106930c901d0257752ef069a5164e2af6f6'),
    'ssh-keygen': dict(
        url=PROCURSUS + '/openssh/openssh-client_9.7p1-1_iphoneos-arm64.deb', size=740_078,
        sha256='fe5431b7dcbd164854df6e6cd881c573499eaa685c40b99146bb4106e17f16bc', package='deb',
        member='var/jb/usr/bin/ssh-keygen',
        executable_sha256='59953f9ce6c92918c78200e72ba24308228cb1d58c083f5a7a4eda9ff8609608'),
}

OVERRIDES = {'palera1n': 'PALERA1N', 'checkra1n': 'CHECKRA1N', 'dopamine': 'DOPAMINE', 'amethyst': 'AMETHYST',
             'xtool': 'XTOOL'}


def host():
    system = 'macos' if sys.platform == 'darwin' else 'linux' if sys.platform.startswith('linux') else None
    arch = {'arm64': 'arm64', 'aarch64': 'arm64', 'x86_64': 'x86_64', 'amd64': 'x86_64'}.get(platform.machine().lower())
    require(system and arch, f'Unsupported computer: {sys.platform} {platform.machine()}. Use macOS or Linux on x86_64 or arm64.')
    return system, arch


def cache_root():
    if os.environ.get('ORCHARD_CACHE'):
        return pathlib.Path(os.environ['ORCHARD_CACHE'])
    home = pathlib.Path.home()
    if sys.platform == 'darwin':
        base = home / 'Library/Caches'
    else:
        xdg = os.environ.get('XDG_CACHE_HOME')
        base = pathlib.Path(xdg) if xdg and os.path.isabs(xdg) else home / '.cache'
    # An orchard from before the rename keeps its cache under the old name.
    if not (base / 'orchard').exists() and (base / 'orchard2').is_dir():
        return base / 'orchard2'
    return base / 'orchard'


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for block in iter(lambda: stream.read(1 << 20), b''):
            digest.update(block)
    return digest.hexdigest()


def package_path(pin, root=None, fetch=None):
    """The verified release file in the cache, downloaded first when missing or damaged."""
    files = (root or cache_root()) / 'files'
    files.mkdir(parents=True, exist_ok=True)
    path = files / ('sha256-' + pin['sha256'])
    if path.is_file() and path.stat().st_size == pin['size'] and sha256_file(path) == pin['sha256']:
        return path
    name = pin['url'].rsplit('/', 1)[-1].replace('%20', ' ')
    print(f'Downloading {name} ({pin["size"] / 1e6:.1f} MB)...', flush=True)
    temporary = files / f'.sha256-{pin["sha256"]}.{os.getpid()}'
    try:
        (fetch or download)(pin['url'], temporary, pin['size'])
        require(temporary.stat().st_size == pin['size'], f'{name}: the download has the wrong size.')
        require(sha256_file(temporary) == pin['sha256'], f'{name}: the download does not match its pinned checksum.')
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)
    return path


def download(url, destination, size):
    request = urllib.request.Request(url, headers={'User-Agent': 'resize-apfs'})
    with urllib.request.urlopen(request, timeout=60) as response, open(destination, 'wb') as out:
        received = 0
        while True:
            block = response.read(1 << 20)
            if not block:
                break
            received += len(block)
            require(received <= size, 'The download is larger than expected.')
            out.write(block)


def unpack(package, pin, destination):
    """Put the pinned executable (or app bundle) at `destination`."""
    work = pathlib.Path(tempfile.mkdtemp(prefix='.unpack-', dir=destination.parent))
    try:
        if pin['package'] == 'executable':
            target = work / 'tool'
            shutil.copyfile(package, target)
        elif pin['package'] == 'tar.gz':
            target = work / 'tool'
            with tarfile.open(package) as archive:
                member = archive.getmember(pin['member'])
                require(member.isfile(), 'The archive does not hold the expected executable.')
                with archive.extractfile(member) as source, open(target, 'wb') as out:
                    shutil.copyfileobj(source, out)
        elif pin['package'] == 'zip':
            # A notarized macOS app: ditto keeps its links, modes and signature intact.
            app = pin['member'].split('/', 1)[0]
            target = work / app
            subprocess.run(['ditto', '-x', '-k', str(package), str(work)], check=True, capture_output=True, timeout=300)
        else:
            app = pin['member'].split('/', 1)[0]
            target = work / (app if pin.get('bundle') else 'tool')
            mount = work / 'mount'
            mount.mkdir()
            subprocess.run(['hdiutil', 'attach', '-readonly', '-nobrowse', '-noverify', '-noautoopen',
                            '-mountpoint', str(mount), str(package)], check=True, capture_output=True, timeout=120)
            try:
                source = mount / (app if pin.get('bundle') else pin['member'])
                subprocess.run(['ditto', str(source), str(target)], check=True, capture_output=True, timeout=120)
            finally:
                subprocess.run(['hdiutil', 'detach', str(mount)], capture_output=True, timeout=60)
        executable = work / pin['member'] if pin.get('bundle') else target
        expected = pin['executable_sha256'] or pin['sha256']
        require(sha256_file(executable) == expected, 'The unpacked executable does not match its pinned checksum.')
        executable.chmod(0o755)
        os.replace(target, destination)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def provide(tool, root=None, fetch=None):
    """The path of the pinned tool's executable, ready to run; for Dopamine and Amethyst, the verified IPA.

    `PALERA1N` / `CHECKRA1N` / `DOPAMINE` / `AMETHYST` point to a developer's own build instead and skip the download.
    """
    override = os.environ.get(OVERRIDES[tool]) if tool in OVERRIDES else None
    if override:
        path = pathlib.Path(shutil.which(override) or override)
        require(path.is_file(), f'{OVERRIDES[tool]} does not point to a file: {override}')
        return path.resolve()
    pin = PINS.get((tool, *host()))
    require(pin is not None, f'{tool} has no release for this computer.')
    root = root or cache_root()
    if pin['package'] == 'file':
        return package_path(pin, root, fetch)
    tools = root / 'tools'
    tools.mkdir(parents=True, exist_ok=True)
    key = pin['sha256'][:16]  # orchard names its unpacked palera1n the same way
    if pin.get('bundle'):
        bundle = tools / f'{tool}-{key}.app'
        executable = bundle / pin['member'].split('/', 1)[1]
    else:
        bundle = executable = tools / f'{tool}-{key}'
    expected = pin['executable_sha256'] or pin['sha256']
    if executable.is_file() and sha256_file(executable) == expected:
        return executable
    if bundle.exists():
        shutil.rmtree(bundle) if bundle.is_dir() else bundle.unlink()
    unpack(package_path(pin, root, fetch), pin, bundle)
    return executable


def ar_members(data):
    """{name: content} of a Unix ar archive, the outer format of a Debian package."""
    require(data.startswith(b'!<arch>\n'), 'The package is not a Debian package.')
    members, offset = {}, 8
    while offset + 60 <= len(data):
        header = data[offset:offset + 60]
        require(header[58:60] == b'`\n', 'The Debian package is damaged.')
        name = header[:16].decode().strip().rstrip('/')
        size = int(header[48:58].decode().strip())
        members[name] = data[offset + 60:offset + 60 + size]
        offset += 60 + size + size % 2
    return members


def unzstd(data, run=subprocess.run):
    """Zstandard-compressed `data` decompressed: with Python 3.14's module, else the zstd program."""
    try:
        from compression import zstd
        return zstd.decompress(data)
    except ImportError:
        pass
    try:
        result = run(['zstd', '-dc'], input=data, capture_output=True, timeout=120)
    except FileNotFoundError:
        raise ValueError('Unpacking the SSH server needs the zstd program. Install zstd and try again.')
    require(result.returncode == 0, 'zstd could not unpack the package.')
    return result.stdout


def deb_member(package, member, run=subprocess.run):
    """The content of the file `member` (a path without leading ./) in the Debian `package`."""
    members = ar_members(pathlib.Path(package).read_bytes())
    names = [name for name in members if name.startswith('data.tar')]
    require(len(names) == 1, 'The Debian package has no data archive.')
    data = members[names[0]]
    if names[0].endswith('.zst'):
        data = unzstd(data, run)
    # tarfile itself reads uncompressed, gzip and xz archives.
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        for info in archive.getmembers():
            if info.name.removeprefix('./') == member and info.isfile():
                return archive.extractfile(info).read()
    raise ValueError(f'The package has no {member}.')


def provide_ssh(root=None, fetch=None, run=subprocess.run):
    """{program: content} of the pinned SSH programs, each checked against its pinned SHA-256."""
    programs = {}
    for name, pin in SSH.items():
        data = deb_member(package_path(pin, root, fetch), pin['member'], run)
        require(hashlib.sha256(data).hexdigest() == pin['executable_sha256'],
                f'The unpacked {name} does not match its pinned checksum.')
        programs[name] = data
    return programs
