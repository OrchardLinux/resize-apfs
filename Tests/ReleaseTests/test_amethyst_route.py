import io
import pathlib
import plistlib
import re
import sys
import tempfile
import unittest
import zipfile
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import amethyst_route  # noqa: E402
import embed  # noqa: E402
import launcher  # noqa: E402
import sideload  # noqa: E402
import tools  # noqa: E402
from access_fixtures import amethyst_executable, make_amethyst_ipa, make_amethyst_payload, make_ipa, make_payload  # noqa: E402
from test_embed import libraries  # noqa: E402


class EmbedTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.ipa = make_amethyst_ipa(self.root / 'Amethyst.ipa')
        self.payload = make_amethyst_payload(self.root / 'payload')

    def prepared(self):
        return zipfile.ZipFile(embed.prepared_ipa(self.ipa, self.root / 'work', self.payload))

    def test_the_executable_built_from_source_takes_the_official_ones_place(self):
        with self.prepared() as archive:
            app = 'Payload/Amethyst.app/'
            executable = archive.read(app + 'Amethyst')
            self.assertIn(b'_run_jailbreak\0', executable)
            self.assertEqual(libraries(executable), [embed.LIBRARY])
            self.assertEqual(archive.getinfo(app + 'Amethyst').external_attr >> 16 & 0o777, 0o755)
            info = plistlib.loads(archive.read(app + 'Info.plist'))
            self.assertEqual(info['CFBundleDisplayName'], 'Resize APFS')
            self.assertEqual(info['CFBundleIdentifier'], embed.AMETHYST, 'the signer sets the identifier')
            # Everything else of Amethyst is the official release's.
            self.assertEqual(archive.read(app + 'basebins.tar'), b'basebins')
            self.assertEqual(archive.read(app + 'bootstrap-1600.tar.lzfse'), b'bootstrap')
            self.assertEqual(archive.read(app + 'Frameworks/ResizeAccess.dylib'), b'\xcf\xfa\xed\xfe library')
            self.assertEqual(archive.read(app + 'Base.lproj/LaunchScreen.storyboardc/Info.plist'), b'ours')
            self.assertNotIn(app + embed.HOST + '/Amethyst', archive.namelist())

    def test_the_swift_runtime_lands_next_to_the_library(self):
        # Amethyst brings no Swift runtime: iOS 12.0 and 12.1 load the payload's.
        (self.payload / 'Resources/Frameworks').mkdir(parents=True)
        (self.payload / 'Resources/Frameworks/libswiftCore.dylib').write_bytes(b'runtime')
        with self.prepared() as archive:
            app = 'Payload/Amethyst.app/Frameworks/'
            self.assertEqual(archive.read(app + 'libswiftCore.dylib'), b'runtime')
            self.assertEqual(archive.read(app + 'ResizeAccess.dylib'), b'\xcf\xfa\xed\xfe library')

    def test_the_official_stripped_executable_is_refused(self):
        with self.assertRaisesRegex(ValueError, 'run_jailbreak.*built from its source'):
            embed.check_amethyst(amethyst_executable(stripped=True))
        embed.check_amethyst(amethyst_executable())

    def test_a_payload_without_the_built_executable_is_refused(self):
        payload = make_payload(self.root / 'dopamine-payload')
        with self.assertRaisesRegex(ValueError, 'out/device-ios12/access'):
            embed.prepared_ipa(self.ipa, self.root / 'work', payload)

    def test_dopamine_does_not_take_the_amethyst_payload(self):
        dopamine = make_ipa(self.root / 'Dopamine.ipa')
        with self.assertRaisesRegex(ValueError, 'for Amethyst'):
            embed.prepared_ipa(dopamine, self.root / 'work', self.payload)

    def test_the_ssh_server_is_only_for_dopamine(self):
        with self.assertRaisesRegex(ValueError, 'SSH'):
            embed.prepared_ipa(self.ipa, self.root / 'work', self.payload, ssh={'ssh-authorized_keys': b'key'})

    def test_the_checked_names_are_the_ones_the_bridge_looks_up(self):
        bridge = (ROOT / 'Access/AmethystBridge.m').read_text()
        looked_up = set(re.findall(r'amethyst(?:Symbol|Object)\("(\w+)"\)', bridge))
        self.assertEqual(looked_up, set(embed.AMETHYST_SYMBOLS))
        for name in embed.AMETHYST_NAMES:
            self.assertIn(name, bridge + (ROOT / 'Access/AmethystInterface.h').read_text())

    def test_the_build_checks_the_same_exports(self):
        script = (ROOT / 'scripts/build-amethyst.sh').read_text()
        line = re.search(r'for name in ([\w ]+); do', script).group(1).split()
        self.assertEqual(sorted(line), sorted(embed.AMETHYST_SYMBOLS))


class FakeSigner:
    def __init__(self, available):
        self.is_available, self.calls = available, []

    def available(self):
        return self.is_available

    def install(self, ipa, udid, ask, payload=None, host=None):
        self.calls.append((ipa, udid, payload, host))


class RunTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.ipa = make_amethyst_ipa(self.root / 'Amethyst.ipa')
        self.payload = make_amethyst_payload(self.root / 'payload')

    def run_route(self, signer, devices, asked):
        out = io.StringIO()
        with mock.patch('sys.stdout', out):
            amethyst_route.run(self.ipa, ask=asked.append, signer=signer, devices=devices,
                               work=self.root / 'work', payload=self.payload)
        return out.getvalue()

    def test_the_app_is_signed_for_the_connected_device_without_developer_mode(self):
        asked, signer = [], FakeSigner(True)
        said = self.run_route(signer, lambda: [(3, 'UDID-1')], asked)
        self.assertEqual(asked, [], 'iOS 12 and 13 have no Developer Mode')
        self.assertEqual(signer.calls, [(self.ipa, 'UDID-1', self.payload, 'amethyst')])
        self.assertIn('the device restarts once', said)

    def test_where_nothing_can_sign_the_prepared_app_is_left_for_the_user(self):
        asked = []
        self.run_route(FakeSigner(False), lambda: self.fail('no device needed'), asked)
        self.assertEqual(len(asked), 1)
        with zipfile.ZipFile(self.root / 'work/ResizeAPFS.ipa') as archive:
            self.assertIn('Payload/Amethyst.app/Frameworks/ResizeAccess.dylib', archive.namelist())

    def test_the_user_never_reads_the_word_jailbreak(self):
        asked = []
        said = self.run_route(FakeSigner(False), None, asked)
        for text in asked + [said]:
            self.assertNotIn('jailbreak', text.lower())
            self.assertNotIn('Amethyst', text)


class SigningTests(unittest.TestCase):
    def test_xtool_signs_under_amethysts_identifier_never_xcode(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            ipa = make_amethyst_ipa(root / 'Amethyst.ipa')
            payload = make_amethyst_payload(root / 'payload')
            calls = []
            def run(argv, **kwargs):
                calls.append([str(a) for a in argv])
                return mock.Mock(returncode=0, stdout='Logged in.', stderr='')
            with mock.patch('sys.stdout', io.StringIO()), mock.patch.object(sideload, 'describe', lambda udid, run: 'iPad'), \
                    mock.patch.object(sideload, 'xcode_team', lambda *a: self.fail('Xcode cannot sign for iOS 12')), \
                    mock.patch.object(sideload, 'installed', lambda *a: None):
                sideload.install(ipa, 'UDID-1', ask=lambda text: None, run=run, root=root, payload=payload,
                                 provide=lambda tool: 'xtool', host='amethyst')
                self.assertEqual(calls[-1][:5], ['xtool', 'install', '--usb', '--udid', 'UDID-1'])
                self.assertTrue(sideload.record_path('UDID-1', root, 'amethyst').is_file())
                self.assertFalse(sideload.record_path('UDID-1', root).exists(), 'the Dopamine record stays apart')


class ChoiceAndPinTests(unittest.TestCase):
    def test_the_answer_and_the_option_pick_amethyst(self):
        with mock.patch('builtins.input', return_value='4'), mock.patch('sys.stdout', io.StringIO()):
            self.assertEqual(launcher.route(None), 'amethyst')
        with mock.patch('builtins.input', side_effect=AssertionError('asked')):
            self.assertEqual(launcher.route(None, amethyst=True), 'amethyst')
            self.assertEqual(launcher.route(12, amethyst=True), 'amethyst')

    def test_other_versions_and_both_options_are_refused(self):
        for given in (11, 14, 15):
            with self.assertRaises(ValueError):
                launcher.route(given, amethyst=True)
        with self.assertRaises(ValueError):
            launcher.route(None, dopamine=True, amethyst=True)

    def test_the_release_ipa_and_its_source_are_pinned(self):
        for system in ('macos', 'linux'):
            for arch in ('arm64', 'x86_64'):
                pin = tools.PINS[('amethyst', system, arch)]
                self.assertEqual(pin['url'], 'https://github.com/staturnzz/amethyst/releases/download/v1.1/Amethyst.ipa')
                self.assertEqual(pin['size'], 115_881_245)
        self.assertRegex(tools.AMETHYST_SOURCE['commit'], r'^[0-9a-f]{40}$')

    def test_the_release_carries_the_route(self):
        self.assertIn("'amethyst_route.py'", (ROOT / 'scripts/package_release.py').read_text())


if __name__ == '__main__':
    unittest.main()
