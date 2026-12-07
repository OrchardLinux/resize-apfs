import gzip
import hashlib
import io
import json
import pathlib
import plistlib
import sys
import tarfile
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import jailbreak_package  # noqa: E402


def read_ar(data):
    assert data.startswith(b'!<arch>\n')
    members, at = {}, 8
    while at < len(data):
        header = data[at:at + 60]
        name = header[:16].decode().strip().rstrip('/')
        size = int(header[48:58].decode().strip())
        members[name] = data[at + 60:at + 60 + size]
        at += 60 + size + (size % 2)
    return members


def read_tar(data):
    with tarfile.open(fileobj=io.BytesIO(gzip.decompress(data))) as tar:
        return {m.name: (m, tar.extractfile(m).read() if m.isfile() else None) for m in tar.getmembers()}


class JailbreakPackageTests(unittest.TestCase):
    def payload(self, root, folder):
        files = {
            'ResizeAPFS.app/ResizeAPFS': (b'app', 0o755),
            'ResizeAPFS.app/Info.plist': (b'plist', 0o644),
            'resize-helper': (b'helper', 0o755),
            'access/Resources/resize-helper.payload': (b'other route', 0o644),
        }
        base = root / folder
        manifest = {}
        for relative, (data, mode) in files.items():
            (base / relative).parent.mkdir(parents=True, exist_ok=True)
            (base / relative).write_bytes(data)
            manifest[relative] = {'sha256': hashlib.sha256(data).hexdigest(), 'bytes': len(data), 'mode': mode}
        (base / 'manifest.json').write_text(json.dumps({'files': manifest}))

    def build(self, flavour):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            self.payload(root, jailbreak_package.FLAVOURS[flavour][0])
            out = root / jailbreak_package.file_name('0.6.0', flavour)
            jailbreak_package.build(root, flavour, '0.6.0', out)
            return out.name, read_ar(out.read_bytes())

    def test_rootful_package_installs_into_the_system(self):
        name, members = self.build('rootful')
        self.assertEqual(name, 'resize-apfs_0.6.0_iphoneos-arm.deb')
        self.assertEqual(list(members), ['debian-binary', 'control.tar.gz', 'data.tar.gz'])
        self.assertEqual(members['debian-binary'], b'2.0\n')
        data = read_tar(members['data.tar.gz'])
        app = data['./Applications/ResizeAPFS.app/ResizeAPFS']
        self.assertEqual((app[1], app[0].mode, app[0].uid, app[0].gid), (b'app', 0o755, 0, 0))
        self.assertEqual(data['./usr/libexec/resize-apfs/resize-helper'][1], b'helper')
        self.assertEqual(data['./usr/libexec/resize-apfs/resize-helper'][0].mode, 0o755)
        # Only the app and its helper: nothing of the other routes.
        self.assertFalse([n for n in data if 'access' in n or 'payload' in n])
        daemon = plistlib.loads(data['./Library/LaunchDaemons/org.orchardlinux.resize-apfs.package.plist'][1])
        self.assertEqual(daemon['ProgramArguments'], ['/usr/libexec/resize-apfs/resize-helper', '--installed-app',
                                                      '/Applications/ResizeAPFS.app/ResizeAPFS', '--allow-writes'])
        self.assertEqual(daemon['UserName'], 'root')
        control = read_tar(members['control.tar.gz'])
        fields = control['./control'][1].decode()
        self.assertIn('Architecture: iphoneos-arm\n', fields)
        self.assertIn('Depends: firmware (>= 12.0)\n', fields)
        self.assertIn('Version: 0.6.0\n', fields)
        self.assertEqual(control['./postinst'][0].mode, 0o755)
        self.assertIn('launchctl load -w "/Library/LaunchDaemons/org.orchardlinux.resize-apfs.package.plist"',
                      control['./postinst'][1].decode())
        self.assertIn('uicache -u "/Applications/ResizeAPFS.app"', control['./prerm'][1].decode())

    def test_rootless_package_installs_under_var_jb(self):
        name, members = self.build('rootless')
        self.assertEqual(name, 'resize-apfs_0.6.0_iphoneos-arm64.deb')
        data = read_tar(members['data.tar.gz'])
        self.assertIn('./var/jb/Applications/ResizeAPFS.app/ResizeAPFS', data)
        self.assertFalse([n for n in data if n.startswith('./Applications') or n.startswith('./usr')])
        daemon = plistlib.loads(data['./var/jb/Library/LaunchDaemons/org.orchardlinux.resize-apfs.package.plist'][1])
        self.assertEqual(daemon['ProgramArguments'][:3], ['/var/jb/usr/libexec/resize-apfs/resize-helper', '--installed-app',
                                                          '/var/jb/Applications/ResizeAPFS.app/ResizeAPFS'])
        fields = read_tar(members['control.tar.gz'])['./control'][1].decode()
        self.assertIn('Architecture: iphoneos-arm64\n', fields)
        self.assertIn('Depends: firmware (>= 15.0)\n', fields)

    def test_a_payload_without_the_helper_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            base = root / 'out/device'
            base.mkdir(parents=True)
            (base / 'manifest.json').write_text(json.dumps({'files': {}}))
            with self.assertRaises(SystemExit):
                jailbreak_package.build(root, 'rootless', '0.6.0', root / 'x.deb')


if __name__ == '__main__':
    unittest.main()
