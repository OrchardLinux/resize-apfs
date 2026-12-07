"""Resize APFS as a jailbreak package (.deb), for a device that is jailbroken already.

Cydia, Sileo, Zebra or Filza install it with the jailbreak's own root: the app,
its helper and the helper's launch daemon, which starts it with `--installed-app`
(Sources/ResizeHelper/main.swift). No other jailbreak is put on the device.

Two packages, from the two device payloads the release builds:
- iphoneos-arm: jailbreaks that install into the system itself (iOS 12 to 14:
  unc0ver, Chimera, Odyssey, checkra1n), from out/device-ios12.
- iphoneos-arm64: rootless jailbreaks under /var/jb (iOS 15 and later:
  Dopamine, palera1n), from out/device.

A .deb is an ar archive of debian-binary, control.tar.gz and data.tar.gz;
written here directly, so no dpkg is needed on the build machine.
"""
import gzip
import io
import json
import pathlib
import plistlib
import tarfile
import time

LABEL = 'org.orchardlinux.resize-apfs.package'
APP = 'Applications/ResizeAPFS.app'
HELPER = 'usr/libexec/resize-apfs/resize-helper'
DAEMON = 'Library/LaunchDaemons/' + LABEL + '.plist'
FLAVOURS = {
    # name: (payload folder, path prefix on the device, architecture, lowest iOS)
    'rootful': ('out/device-ios12', '', 'iphoneos-arm', '12.0'),
    'rootless': ('out/device', '/var/jb', 'iphoneos-arm64', '15.0'),
}


def daemon_plist(prefix):
    """The launch daemon: the helper as root, serving the installed app."""
    return plistlib.dumps({
        'Label': LABEL,
        'ProgramArguments': [prefix + '/' + HELPER, '--installed-app', prefix + '/' + APP + '/ResizeAPFS', '--allow-writes'],
        'RunAtLoad': True,
        'KeepAlive': True,
        'ThrottleInterval': 30,
        'UserName': 'root',
        'GroupName': 'wheel',
        'ProcessType': 'Interactive',
        'StandardOutPath': '/var/log/resize-apfs-helper.log',
        'StandardErrorPath': '/var/log/resize-apfs-helper.log',
        'JetsamProperties': {'JetsamPriority': 160, 'JetsamMemoryLimit': 256},
    }, fmt=plistlib.FMT_XML)


def control(version, architecture, lowest):
    return (f'Package: org.orchardlinux.resize-apfs\n'
            f'Name: Resize APFS\n'
            f'Version: {version}\n'
            f'Architecture: {architecture}\n'
            f'Section: Utilities\n'
            f'Depends: firmware (>= {lowest})\n'
            f'Maintainer: OrchardLinux\n'
            f'Author: OrchardLinux\n'
            f'Homepage: https://github.com/OrchardLinux/resize-apfs\n'
            f'Description: Makes room next to iOS by shrinking its storage.\n'
            f' Resize APFS shrinks the APFS container on an iPad or iPhone that is\n'
            f' jailbroken already, with that jailbreak\'s own access.\n')


def postinst(prefix):
    return f'''#!/bin/sh
# Shows the app on the Home Screen and starts its helper.
PATH="{prefix}/usr/bin:{prefix}/bin:/usr/bin:/bin:$PATH"
uicache -p "{prefix}/{APP}" >/dev/null 2>&1 || true
launchctl unload "{prefix}/{DAEMON}" >/dev/null 2>&1 || true
launchctl load -w "{prefix}/{DAEMON}" || true
exit 0
'''


def prerm(prefix):
    return f'''#!/bin/sh
# Stops the helper and takes the app off the Home Screen.
PATH="{prefix}/usr/bin:{prefix}/bin:/usr/bin:/bin:$PATH"
launchctl unload "{prefix}/{DAEMON}" >/dev/null 2>&1 || true
uicache -u "{prefix}/{APP}" >/dev/null 2>&1 || true
exit 0
'''


def _tar(entries):
    """A gzip tarball of (path, bytes or None for a folder, mode), owned by root."""
    raw = io.BytesIO()
    now = int(time.time())
    with tarfile.open(fileobj=raw, mode='w', format=tarfile.GNU_FORMAT) as tar:
        for path, data, mode in entries:
            info = tarfile.TarInfo('./' + path if path else '.')
            info.uid = info.gid = 0
            info.uname, info.gname = 'root', 'wheel'
            info.mtime = now
            info.mode = mode
            if data is None:
                info.type = tarfile.DIRTYPE
                tar.addfile(info)
            else:
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
    return gzip.compress(raw.getvalue(), mtime=0)


def _ar(members):
    out = bytearray(b'!<arch>\n')
    for name, data in members:
        out += f'{name:<16}{0:<12}{0:<6}{0:<6}{"100644":<8}{len(data):<10}`\n'.encode()
        out += data
        if len(data) % 2:
            out += b'\n'
    return bytes(out)


def build(root, flavour, version, output):
    """Writes the package for `flavour` from its payload under `root` to `output`."""
    folder, prefix, architecture, lowest = FLAVOURS[flavour]
    payload = pathlib.Path(root) / folder
    manifest = json.loads((payload / 'manifest.json').read_text())['files']
    files = {}  # device path (no leading /) -> (bytes, mode)
    base = prefix.strip('/')
    def place(path):
        return (base + '/' + path) if base else path
    for relative, entry in sorted(manifest.items()):
        # Only the app and its helper: the payloads also carry the routes' other parts.
        if relative.startswith('ResizeAPFS.app/'):
            target = place(APP + relative[len('ResizeAPFS.app'):])
        elif relative == 'resize-helper':
            target = place(HELPER)
        else:
            continue
        files[target] = ((payload / relative).read_bytes(), entry.get('mode', 0o644))
    if place(APP + '/ResizeAPFS') not in files or place(HELPER) not in files:
        raise SystemExit(f'{folder} lacks the app or the helper.')
    files[place(DAEMON)] = (daemon_plist(prefix), 0o644)
    folders = sorted({str(pathlib.PurePosixPath(p).parents[i]) for p in files
                      for i in range(len(pathlib.PurePosixPath(p).parents) - 1)})
    data = _tar([(d, None, 0o755) for d in folders] + [(p, b, m) for p, (b, m) in sorted(files.items())])
    control_tar = _tar([('control', control(version, architecture, lowest).encode(), 0o644),
                        ('postinst', postinst(prefix).encode(), 0o755),
                        ('prerm', prerm(prefix).encode(), 0o755)])
    deb = _ar([('debian-binary', b'2.0\n'), ('control.tar.gz', control_tar), ('data.tar.gz', data)])
    pathlib.Path(output).write_bytes(deb)
    return pathlib.Path(output)


def file_name(version, flavour):
    return f'resize-apfs_{version}_{FLAVOURS[flavour][2]}.deb'


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('version')
    parser.add_argument('--root', default=str(pathlib.Path(__file__).resolve().parents[1]))
    parser.add_argument('--output', default='out/releases')
    args = parser.parse_args()
    out = pathlib.Path(args.output)
    out.mkdir(parents=True, exist_ok=True)
    for flavour in FLAVOURS:
        print(build(args.root, flavour, args.version, out / file_name(args.version, flavour)))
