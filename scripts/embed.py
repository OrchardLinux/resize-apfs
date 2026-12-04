"""An app inside the pinned Dopamine app (iOS 15 and later) or the pinned Amethyst app (iOS 12
and 13): one app for the route without DFU. Resize APFS here; the Orchard installer (tools
repository) uses this file from a checkout of this one.

Amethyst is handled as Dopamine is below, with one difference: its released executable is
stripped, so the payload brings the same executable built from Amethyst's source at the pinned
tag (`host/Amethyst`, scripts/build-amethyst.sh), which takes the official one's place. Its
interface is Access/AmethystInterface.h, its bridge Access/AmethystBridge.m.

The official Dopamine release (tools.py pins it by size and SHA-256) stays as it is, except:

- its executable gets one more library to load, the payload's one `*.dylib` in `Frameworks`
  (`ResizeAccess.dylib` here): the app's interface plus the few calls into Dopamine it makes
  (Access/DopamineInterface.h);
- Info.plist loses Dopamine's scene configuration, so Dopamine's own interface never appears,
  and takes the name, icon, launch screen and fonts of Resize APFS;
- the app's resources and what its helper needs (`*.payload`) are added.
  Dopamine's own files all stay, its image catalog too: its code draws from it;
- only with `--ssh` (ssh_resources): an SSH server for developers, `sshd` and `ssh-keygen`
  from the pinned OpenSSH packages (tools.SSH), and the user's public key. The app installs
  them on the device (Access/StorageAccess.swift); without them it removes the server again.

Nothing of Dopamine is rebuilt or removed. Everything here runs on the user's computer, on
Linux and macOS, before the app is signed with the user's Apple ID (sideload.py).
"""
import pathlib
import plistlib
import shutil
import struct
import zipfile

import tools
from image_format import require

LIBRARY = '@executable_path/Frameworks/ResizeAccess.dylib'


def library(payload):
    """The payload's one library: (its file, the path the executable loads it by)."""
    found = sorted(pathlib.Path(payload).glob('*.dylib'))
    require(len(found) == 1, 'The app payload does not hold exactly one library.')
    return found[0], '@executable_path/Frameworks/' + found[0].name
# What Access/AccessBridge.m calls in Dopamine, as Access/DopamineInterface.h declares it.
# A Dopamine release without one of these names is refused instead of failing on the device.
INTERFACE = ('DOJailbreaker', 'contiguousMappingWorkaroundNeeded', 'applyContiguousMappingWorkaround',
             'runWithError:didRemoveJailbreak:showLogs:', 'finalize',
             'DOEnvironmentManager', 'sharedManager', 'isJailbroken', 'runAsRoot:', 'runUnsandboxed:',
             'DOPreferenceManager', 'setPreferenceValue:forKey:')
# Dopamine's own setting that keeps its logo off the screen restart (Access/AccessBridge.m sets it).
SETTING = 'bootlogoEnabled'
# What Access/AmethystBridge.m looks up in Amethyst, as Access/AmethystInterface.h declares it:
# the exported functions and globals, then the names of the objects' properties and methods.
AMETHYST = 'com.staturnz.amethyst'
AMETHYST_SYMBOLS = ('run_jailbreak', 'jbserver_heartbeat', 'jbserver_post_jailbreak', 'run_jbutil', 'amethyst',
                    'mainController')
AMETHYST_NAMES = ('exploit', 'generator', 'installAlert', 'installSileo', 'installZebra', 'setSwitchValue:',
                  'isOpen', 'closeAlert', 'fade')
# The payload's folder with the host app's executable, where one replaces the official one.
HOST = 'host'
# Taken from the Resize APFS Info.plist; a key it lacks is removed.
INFO_KEYS = ('CFBundleDisplayName', 'CFBundleName', 'CFBundleShortVersionString', 'CFBundleVersion',
             'CFBundleIcons', 'CFBundleIcons~ipad', 'CFBundleIconFiles', 'UILaunchStoryboardName', 'UIAppFonts',
             'UIStatusBarStyle', 'UISupportedInterfaceOrientations', 'UISupportedInterfaceOrientations~ipad',
             'UISupportedInterfaceOrientations~iphone', 'NSPhotoLibraryUsageDescription')
SCENES = 'UIApplicationSceneManifest'

# In front of each SSH program in the bundle, like the helper's prefix: signing the app with an
# Apple ID then leaves the program's own signature and entitlements alone.
SSH_PREFIX = b'RESIZE-APFS-SSH\n'
# The bundle resource of each program, and of the public key; Access/StorageAccess.swift reads them.
SSH_PAYLOADS = {'sshd': 'ssh-sshd.payload', 'ssh-keygen': 'ssh-keygen.payload'}
SSH_KEYS = 'ssh-authorized_keys'
PUBLIC_KEYS = ('id_ed25519.pub', 'id_ecdsa.pub', 'id_rsa.pub')
# The libraries in /var/jb/usr/lib of Dopamine's bootstrap (bootstrap_*.tar.zst) that the SSH
# programs load; their @rpath is /var/jb/usr/lib. Everything else they load must be iOS's own.
BOOTSTRAP_LIBRARIES = ('@rpath/libiosexec.1.dylib', '@rpath/libcrypt.2.dylib', '@rpath/libpam.2.dylib',
                       '@rpath/libmd.0.dylib', '@rpath/libcrypto.3.dylib')

MH_MAGIC_64 = 0xfeedfacf
FAT_MAGIC = 0xcafebabe
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xc
LC_LOAD_WEAK_DYLIB = 0x80000018
HEADER = 32


def check_interface(executable):
    """Refuse a Dopamine executable that lacks something Resize APFS calls."""
    missing = [name for name in INTERFACE + (SETTING,) if name.encode() + b'\0' not in executable]
    require(not missing, 'This Dopamine release does not fit this Resize APFS: it has no ' + ', '.join(missing) + '.')


def check_amethyst(executable):
    """Refuse an Amethyst executable that lacks something Resize APFS calls: one stripped (as
    the official release's is) has none of the functions."""
    missing = [name for name in AMETHYST_SYMBOLS if b'_' + name.encode() + b'\0' not in executable]
    missing += [name for name in AMETHYST_NAMES if name.encode() + b'\0' not in executable]
    require(not missing, "This Amethyst executable does not fit this Resize APFS: it has no " + ', '.join(missing) +
            '. Use the one built from its source (scripts/build-amethyst.sh), not the official stripped one.')


def load_command(path):
    name = path.encode() + b'\0'
    name += b'\0' * (-(24 + len(name)) % 8)
    # name offset, timestamp, current version 1.0.0, compatibility version 1.0.0
    return struct.pack('<IIIIII', LC_LOAD_DYLIB, 24 + len(name), 24, 2, 0x10000, 0x10000) + name


def add_to_slice(data, path):
    """A 64-bit Mach-O with `path` added to the libraries it loads, in the unused space
    between its load commands and its first section. Its size and offsets stay the same."""
    magic, _, _, _, count, size, _, _ = struct.unpack_from('<IiiIIIII', data)
    require(magic == MH_MAGIC_64, 'The app\'s executable is not a 64-bit program.')
    first_section = len(data)
    offset = HEADER
    for _ in range(count):
        command, length = struct.unpack_from('<II', data, offset)
        require(length >= 8 and offset + length <= HEADER + size, 'The app\'s executable has damaged load commands.')
        if command == LC_LOAD_DYLIB:
            start = offset + struct.unpack_from('<I', data, offset + 8)[0]
            if data[start:offset + length].split(b'\0', 1)[0] == path.encode():
                return data
        if command == LC_SEGMENT_64:
            sections = struct.unpack_from('<I', data, offset + 64)[0]
            for index in range(sections):
                file_offset = struct.unpack_from('<I', data, offset + 72 + index * 80 + 48)[0]
                if file_offset:
                    first_section = min(first_section, file_offset)
        offset += length
    added = load_command(path)
    end = HEADER + size
    require(end + len(added) <= first_section and not any(data[end:end + len(added)]),
            'The app\'s executable has no room for another library.')
    return (data[:16] + struct.pack('<II', count + 1, size + len(added)) + data[24:end] + added +
            data[end + len(added):])


def add_library(data, path=LIBRARY):
    """`data` (a Mach-O executable, one or several architectures) loading `path` too."""
    if struct.unpack_from('>I', data)[0] != FAT_MAGIC:
        return add_to_slice(data, path)
    result = bytearray(data)
    for index in range(struct.unpack_from('>I', data, 4)[0]):
        offset, size = struct.unpack_from('>II', data, 8 + index * 20 + 8)
        result[offset:offset + size] = add_to_slice(data[offset:offset + size], path)
    return bytes(result)


def libraries(data):
    """The libraries a 64-bit Mach-O loads, from its load commands."""
    magic, _, _, _, count, size, _, _ = struct.unpack_from('<IiiIIIII', data)
    require(magic == MH_MAGIC_64, 'The SSH program is not a 64-bit program.')
    found, offset = [], HEADER
    for _ in range(count):
        command, length = struct.unpack_from('<II', data, offset)
        require(length >= 8 and offset + length <= HEADER + size, 'The SSH program has damaged load commands.')
        if command in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            start = offset + struct.unpack_from('<I', data, offset + 8)[0]
            found.append(data[start:offset + length].split(b'\0', 1)[0].decode())
        offset += length
    return found


def public_key(home=None):
    """The user's SSH public key, the first of ~/.ssh/id_ed25519.pub, id_ecdsa.pub and id_rsa.pub."""
    folder = pathlib.Path(home or pathlib.Path.home()) / '.ssh'
    for name in PUBLIC_KEYS:
        path = folder / name
        if path.is_file():
            key = path.read_text().strip()
            require(key.startswith(('ssh-', 'ecdsa-')) and '\n' not in key, f'{path} is not an SSH public key.')
            return key + '\n'
    raise ValueError('--ssh needs your SSH public key, and there is none in ' + str(folder) +
                     '. Make one with: ssh-keygen -t ed25519')


def ssh_resources(home=None, provide=tools.provide_ssh):
    """{bundle resource: content} for the opt-in SSH server: each program behind SSH_PREFIX,
    and the user's public key. A program that needs a library Dopamine's bootstrap lacks is
    refused here, not on the device."""
    resources = {SSH_KEYS: public_key(home).encode()}
    for name, data in provide().items():
        missing = [library for library in libraries(data)
                   if library not in BOOTSTRAP_LIBRARIES and not library.startswith(('/usr/lib/', '/System/'))]
        require(not missing, f'The SSH program {name} needs libraries Dopamine does not have: ' + ', '.join(missing))
        resources[SSH_PAYLOADS[name]] = SSH_PREFIX + data
    return resources


def unpack(ipa, folder):
    """The one app in `ipa`, unpacked under `folder`, and each archive member's mode."""
    folder = pathlib.Path(folder)
    with zipfile.ZipFile(ipa) as archive:
        for info in archive.infolist():
            require((folder / info.filename).resolve().is_relative_to(folder.resolve()), 'Unsafe path in the IPA.')
        archive.extractall(folder)
        modes = {info.filename: info.external_attr >> 16 for info in archive.infolist()}
    apps = list((folder / 'Payload').glob('*.app'))
    require(len(apps) == 1, 'The IPA does not hold exactly one app.')
    return apps[0], modes


def pack(folder, output, modes):
    folder = pathlib.Path(folder)
    with zipfile.ZipFile(output, 'w', zipfile.ZIP_DEFLATED) as archive:
        for path in sorted(folder.rglob('*')):
            name = path.relative_to(folder).as_posix() + ('/' if path.is_dir() else '')
            # Files dated before 1980 (a Nix store dates them 1970) get ZIP's earliest date.
            info = zipfile.ZipInfo.from_file(path, name, strict_timestamps=False)
            # Keep the original modes: executables must stay executable after signing.
            info.external_attr = (modes.get(name) or (0o755 if path.is_dir() else 0o644)) << 16
            if path.is_dir():
                archive.writestr(info, b'')
            else:
                info.compress_type = zipfile.ZIP_DEFLATED
                archive.writestr(info, path.read_bytes())
    return output


def merge(app, payload, ssh=None):
    """Put Resize APFS (`payload`: out/device/access, or out/device-ios12/access for Amethyst)
    into the unpacked Dopamine or Amethyst `app`, and the SSH server's files (`ssh`:
    ssh_resources) when given."""
    app, payload = pathlib.Path(app), pathlib.Path(payload)
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    ours = plistlib.loads((payload / 'Info.plist').read_bytes())
    executable = app / info['CFBundleExecutable']
    if info.get('CFBundleIdentifier') == AMETHYST:
        built = payload / HOST / info['CFBundleExecutable']
        require(built.is_file(), 'This payload has no Amethyst executable built from source (host/Amethyst): '
                                 'Amethyst needs the payload for iOS 12 and 13 (out/device-ios12/access).')
        require(not ssh, 'The SSH server is only for the Dopamine route.')
        data = built.read_bytes()
        check_amethyst(data)
    else:
        require(not (payload / HOST).exists(), 'This payload is for Amethyst (iOS 12 and 13), not Dopamine.')
        data = executable.read_bytes()
        check_interface(data)
    source, loaded = library(payload)
    executable.write_bytes(add_library(data, loaded))
    (app / 'Frameworks').mkdir(exist_ok=True)
    shutil.copyfile(source, app / 'Frameworks' / source.name)
    shutil.copytree(payload / 'Resources', app, dirs_exist_ok=True)
    # Dopamine keeps its launch screen in a language folder, which iOS would prefer to ours.
    launch = ours.get('UILaunchStoryboardName', '') + '.storyboardc'
    for theirs in app.glob('*.lproj/' + launch):
        shutil.rmtree(theirs)
        shutil.copytree(payload / 'Resources' / launch, theirs)
    info.pop(SCENES, None)
    for key in INFO_KEYS:
        if key in ours:
            info[key] = ours[key]
        else:
            info.pop(key, None)
    # An app's own settings (the Orchard installer's `OrchardSystem`).
    info.update({key: value for key, value in ours.items() if key.startswith('Orchard')})
    # The icon comes from the loose files: by name it would be the one in Dopamine's image catalog.
    for key in ('CFBundleIcons', 'CFBundleIcons~ipad'):
        info.get(key, {}).get('CFBundlePrimaryIcon', {}).pop('CFBundleIconName', None)
    (app / 'Info.plist').write_bytes(plistlib.dumps(info))
    for name, data in (ssh or {}).items():
        (app / name).write_bytes(data)


def prepared_ipa(ipa, work, payload, ssh=None, name='ResizeAPFS'):
    """`work`/`name`.ipa: the Dopamine `ipa` with the app in it, ready to be signed.
    `ssh`: the SSH server's files (ssh_resources), only when the user asked for it."""
    work = pathlib.Path(work)
    app, modes = unpack(ipa, work / 'unpacked')
    merge(app, payload, ssh)
    return pack(work / 'unpacked', work / (name + '.ipa'), modes)
