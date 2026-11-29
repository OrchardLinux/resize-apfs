"""The opt-in SSH server of the route without DFU: pins, package unpacking and embedding."""
import gzip
import hashlib
import io
import lzma
import pathlib
import struct
import sys
import tarfile
import tempfile
import unittest
import zipfile
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import embed  # noqa: E402
import sideload  # noqa: E402
import tools  # noqa: E402
from access_fixtures import make_ipa, make_payload  # noqa: E402

KEY = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample someone@computer'


def program(loads=embed.BOOTSTRAP_LIBRARIES + ('/usr/lib/libSystem.B.dylib',)):
    """A 64-bit Mach-O that loads `loads`."""
    commands = b''.join(embed.load_command(path) for path in loads)
    return struct.pack('<IiiIIIII', embed.MH_MAGIC_64, 0x0100000c, 0, 2, len(loads), len(commands), 0, 0) + commands + b'code'


def data_tar(files):
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode='w') as archive:
        for name, content in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(content)
            archive.addfile(info, io.BytesIO(content))
    return stream.getvalue()


def deb(members):
    """A Debian package (an ar archive) of `members`: [(name, content)]."""
    out = b'!<arch>\n'
    for name, content in members:
        out += f'{name + "/":<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(content):<10}`\n'.encode() + content
        out += b'\n' if len(content) % 2 else b''
    return out


class DebTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.tar = data_tar({'./var/jb/usr/sbin/sshd': b'odd-sized sshd', './var/jb/etc/ssh/sshd_config': b'x'})

    def package(self, name, data):
        path = self.root / 'p.deb'
        path.write_bytes(deb([('debian-binary', b'2.0\n'), ('control.tar.gz', gzip.compress(data_tar({}))), (name, data)]))
        return path

    def test_the_file_is_found_in_every_compression(self):
        for name, data in (('data.tar', self.tar), ('data.tar.gz', gzip.compress(self.tar)),
                           ('data.tar.xz', lzma.compress(self.tar))):
            self.assertEqual(tools.deb_member(self.package(name, data), 'var/jb/usr/sbin/sshd'), b'odd-sized sshd', name)

    def test_zstandard_goes_through_the_zstd_program_without_pythons_module(self):
        calls = []

        def run(argv, input, **kwargs):
            calls.append(argv)
            self.assertEqual(input, b'zstd frame')
            return mock.Mock(returncode=0, stdout=self.tar)
        with mock.patch.dict(sys.modules, {'compression': None}):
            path = self.package('data.tar.zst', b'zstd frame')
            self.assertEqual(tools.deb_member(path, 'var/jb/usr/sbin/sshd', run), b'odd-sized sshd')
        self.assertEqual(calls, [['zstd', '-dc']])

    def test_without_zstd_the_user_is_told_what_to_install(self):
        def run(*args, **kwargs):
            raise FileNotFoundError('zstd')
        with mock.patch.dict(sys.modules, {'compression': None}):
            with self.assertRaisesRegex(ValueError, 'Install zstd'):
                tools.deb_member(self.package('data.tar.zst', b'zstd frame'), 'var/jb/usr/sbin/sshd', run)

    def test_a_missing_file_or_something_else_than_a_package_is_refused(self):
        with self.assertRaisesRegex(ValueError, 'has no var/jb/usr/bin/ssh'):
            tools.deb_member(self.package('data.tar', self.tar), 'var/jb/usr/bin/ssh')
        (self.root / 'zip.deb').write_bytes(b'PK\x03\x04')
        with self.assertRaisesRegex(ValueError, 'not a Debian package'):
            tools.deb_member(self.root / 'zip.deb', 'var/jb/usr/sbin/sshd')

    def test_provide_checks_each_unpacked_program(self):
        packages = {}
        pins = {}
        for name, member in (('sshd', 'var/jb/usr/sbin/sshd'), ('ssh-keygen', 'var/jb/usr/bin/ssh-keygen')):
            content = name.encode() + b' program'
            package = deb([('debian-binary', b'2.0\n'), ('data.tar.xz', lzma.compress(data_tar({'./' + member: content})))])
            url = 'https://example.invalid/' + name + '.deb'
            packages[url] = package
            pins[name] = dict(url=url, size=len(package), sha256=hashlib.sha256(package).hexdigest(), package='deb',
                              member=member, executable_sha256=hashlib.sha256(content).hexdigest())
        fetch = lambda url, destination, size: destination.write_bytes(packages[url])  # noqa: E731
        with mock.patch.dict(tools.SSH, pins), mock.patch('sys.stdout', io.StringIO()):
            self.assertEqual(tools.provide_ssh(self.root, fetch), {'sshd': b'sshd program', 'ssh-keygen': b'ssh-keygen program'})
            pins['sshd']['executable_sha256'] = '0' * 64
            with self.assertRaisesRegex(ValueError, 'sshd does not match'):
                tools.provide_ssh(self.root, fetch)


class PinTests(unittest.TestCase):
    def test_the_programs_come_from_procursus_rootless_openssh(self):
        self.assertEqual(set(tools.SSH), {'sshd', 'ssh-keygen'})
        self.assertEqual(set(tools.SSH), set(embed.SSH_PAYLOADS))
        for pin in tools.SSH.values():
            self.assertTrue(pin['url'].startswith('https://apt.procurs.us/pool/main/iphoneos-arm64-rootless/1800/openssh/'))
            self.assertEqual(pin['package'], 'deb')
            self.assertGreater(pin['size'], 0)
            for digest in (pin['sha256'], pin['executable_sha256']):
                self.assertRegex(digest, '^[0-9a-f]{64}$')
        self.assertEqual(tools.SSH['sshd']['size'], 381_430)
        self.assertEqual(tools.SSH['ssh-keygen']['size'], 740_078)


class EmbedTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.home = self.root / 'home'
        (self.home / '.ssh').mkdir(parents=True)
        self.payload = make_payload(self.root / 'payload')
        self.ipa = make_ipa(self.root / 'Dopamine.ipa')

    def resources(self, programs=None):
        programs = programs or {'sshd': program(), 'ssh-keygen': program()}
        return embed.ssh_resources(self.home, provide=lambda: programs)

    def test_with_ssh_the_programs_and_the_key_are_in_the_app(self):
        (self.home / '.ssh/id_ed25519.pub').write_text(KEY + '\n')
        ssh = self.resources()
        with zipfile.ZipFile(embed.prepared_ipa(self.ipa, self.root / 'work', self.payload, ssh)) as archive:
            app = 'Payload/Dopamine.app/'
            self.assertEqual(archive.read(app + 'ssh-sshd.payload'), b'RESIZE-APFS-SSH\n' + program())
            self.assertEqual(archive.read(app + 'ssh-keygen.payload'), b'RESIZE-APFS-SSH\n' + program())
            self.assertEqual(archive.read(app + 'ssh-authorized_keys'), (KEY + '\n').encode())

    def test_without_ssh_nothing_is_added(self):
        with zipfile.ZipFile(embed.prepared_ipa(self.ipa, self.root / 'work', self.payload)) as archive:
            self.assertFalse([name for name in archive.namelist() if 'ssh' in name])

    def test_ssh_is_refused_without_a_public_key(self):
        (self.home / '.ssh/id_ed25519').write_text('private')
        with self.assertRaisesRegex(ValueError, 'needs your SSH public key.*ssh-keygen -t ed25519'):
            self.resources(programs={'sshd': self.fail})

    def test_the_first_key_found_is_used(self):
        (self.home / '.ssh/id_rsa.pub').write_text('ssh-rsa AAAArsa\n')
        self.assertEqual(embed.public_key(self.home), 'ssh-rsa AAAArsa\n')
        (self.home / '.ssh/id_ecdsa.pub').write_text('ecdsa-sha2-nistp256 AAAAecdsa\n')
        self.assertEqual(embed.public_key(self.home), 'ecdsa-sha2-nistp256 AAAAecdsa\n')
        (self.home / '.ssh/id_ed25519.pub').write_text('not a key')
        with self.assertRaisesRegex(ValueError, 'not an SSH public key'):
            embed.public_key(self.home)

    def test_a_program_needing_a_library_dopamine_lacks_is_refused(self):
        (self.home / '.ssh/id_ed25519.pub').write_text(KEY)
        needy = program(('@rpath/libtomcrypt.1.dylib', '/usr/lib/libSystem.B.dylib'))
        with self.assertRaisesRegex(ValueError, 'sshd needs libraries Dopamine does not have: @rpath/libtomcrypt.1.dylib'):
            self.resources({'sshd': needy})

    def test_the_payloads_are_not_programs_to_a_signer(self):
        (self.home / '.ssh/id_ed25519.pub').write_text(KEY)
        for name in embed.SSH_PAYLOADS.values():
            self.assertNotIn(self.resources()[name][:4], {b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xca\xfe\xba\xbe'})

    def test_embed_and_app_agree_on_the_prefix_and_names(self):
        app = (ROOT / 'Access/StorageAccess.swift').read_text()
        self.assertIn(r'Data("RESIZE-APFS-SSH\n".utf8)', app)
        self.assertEqual(embed.SSH_PREFIX, b'RESIZE-APFS-SSH\n')
        for name in embed.SSH_PAYLOADS.values():
            self.assertIn(f'program("{name.removesuffix(".payload")}")', app)
        self.assertIn(f'forResource: "{embed.SSH_KEYS}"', app)

    def test_the_daemon_listens_only_on_the_device_itself_and_takes_keys_only(self):
        app = (ROOT / 'Access/StorageAccess.swift').read_text()
        # launchd holds the socket, only on 127.0.0.1, and starts sshd per connection.
        self.assertIn('"SockNodeName": "127.0.0.1", "SockServiceName": "22"', app)
        self.assertIn('"-i"', app)
        for option in ('PasswordAuthentication=no', 'KbdInteractiveAuthentication=no',
                       'PermitRootLogin=prohibit-password', 'UsePrivilegeSeparation=no'):
            self.assertIn(option, app)

    def test_the_key_goes_to_a_file_of_our_own_that_a_default_install_removes(self):
        app = (ROOT / 'Access/StorageAccess.swift').read_text()
        self.assertNotIn('/var/root/.ssh', app, "root's own authorized_keys is left alone")
        self.assertIn('static let sshFolder = "/var/jb/etc/ssh"', app)
        self.assertIn('static let sshKeys = sshFolder + "/resize-apfs_authorized_keys"', app)
        self.assertIn('"AuthorizedKeysFile=" + Self.sshKeys', app)
        self.assertIn('write(ssh.keys, to: Self.sshKeys, mode: 0o600)', app)
        self.assertIn('let installed = [Self.sshDaemon, Self.sshd, Self.sshKeygen, Self.sshKeys]', app)
        self.assertNotIn('sftp', app)

    def test_switching_ssh_on_signs_and_installs_again(self):
        (self.home / '.ssh/id_ed25519.pub').write_text(KEY)
        keys = []
        with mock.patch.object(sideload, 'still_signed', lambda key, *a, **k: keys.append(key)), \
                mock.patch.object(sideload, 'install_with_xtool', side_effect=ValueError('stop')), \
                mock.patch.object(sideload, 'describe', lambda udid, run: 'XR'):
            for ssh in (None, self.resources()):
                with self.assertRaisesRegex(ValueError, 'stop'):
                    sideload.install(self.ipa, 'UDID-1', ask=lambda text: None, root=self.root, payload=self.payload,
                                     team=False, ssh=ssh)
        self.assertEqual(len(keys), 2)
        self.assertNotEqual(keys[0], keys[1])


if __name__ == '__main__':
    unittest.main()
