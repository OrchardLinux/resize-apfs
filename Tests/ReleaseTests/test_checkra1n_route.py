import hashlib
import io
import os
import pathlib
import plistlib
import shlex
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))

import boot_run  # noqa: E402
import checkra1n_route  # noqa: E402
import launcher  # noqa: E402
import tools  # noqa: E402
import usbmux  # noqa: E402


def answering(prompts):
    """An `ask` that records each prompt and types done."""
    return lambda prompt: prompts.append(prompt) or 'done'


def pin_for(data, package='executable'):
    return dict(url='https://example.invalid/tool', size=len(data), sha256=hashlib.sha256(data).hexdigest(),
                package=package, member=None, executable_sha256=None)


class ToolTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temporary.name)
        self.addCleanup(self.temporary.cleanup)

    def test_a_verified_download_lands_under_the_installers_name(self):
        data = b'#!/bin/sh\necho tool\n'
        pin = pin_for(data)
        path = tools.package_path(pin, self.root, fetch=lambda url, dest, size: dest.write_bytes(data))
        self.assertEqual(path, self.root / 'files' / ('sha256-' + pin['sha256']))
        # Cached: a second call fetches nothing.
        self.assertEqual(tools.package_path(pin, self.root, fetch=lambda *a: self.fail('fetched again')), path)

    def test_a_download_with_the_wrong_checksum_is_refused_and_not_kept(self):
        pin = pin_for(b'expected')
        with self.assertRaisesRegex(ValueError, 'checksum'):
            tools.package_path(pin, self.root, fetch=lambda url, dest, size: dest.write_bytes(b'tampered'))
        self.assertEqual(list((self.root / 'files').iterdir()), [])

    def test_provide_unpacks_a_runnable_executable(self):
        data = b'#!/bin/sh\necho ok\n'
        pin = pin_for(data)
        with mock.patch.dict(tools.PINS, {('checkra1n', *tools.host()): pin}), mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop('CHECKRA1N', None)
            path = tools.provide('checkra1n', self.root, fetch=lambda url, dest, size: dest.write_bytes(data))
        self.assertEqual(subprocess.run([path], capture_output=True, text=True).stdout, 'ok\n')

    def test_the_developer_override_skips_the_download(self):
        own = self.root / 'my-checkra1n'
        own.write_text('#!/bin/sh\n')
        own.chmod(0o755)
        with mock.patch.dict(os.environ, {'CHECKRA1N': str(own)}):
            self.assertEqual(tools.provide('checkra1n', self.root, fetch=lambda *a: self.fail('downloaded')), own.resolve())

    def test_a_palera1n_in_path_is_never_used(self):
        data = b'#!/bin/sh\necho pinned\n'
        installed = self.root / 'bin'
        installed.mkdir()
        (installed / 'palera1n').write_text('#!/bin/sh\necho installed\n')
        (installed / 'palera1n').chmod(0o755)
        fetched = []
        with mock.patch.dict(tools.PINS, {('palera1n', *tools.host()): pin_for(data)}), \
                mock.patch.dict(os.environ, {'PATH': str(installed) + os.pathsep + os.environ['PATH']}):
            os.environ.pop('PALERA1N', None)
            path = tools.provide('palera1n', self.root / 'cache',
                                 fetch=lambda url, dest, size: (fetched.append(url), dest.write_bytes(data)))
        self.assertEqual(len(fetched), 1)
        self.assertTrue(path.is_relative_to(self.root / 'cache'))

    def test_palera1n_pins_match_the_graphical_installer(self):
        candidates = [p / 'tools/crates/flow/src/assets.rs' for p in ROOT.parents]
        assets = next((c for c in candidates if c.is_file()), None)
        if assets is None:
            self.skipTest('OrchardLinux/tools is not checked out next to resize-apfs')
        text = assets.read_text()
        for key, pin in tools.PINS.items():
            if key[0] == 'palera1n':
                self.assertIn(pin['sha256'], text)


class CacheRootTests(unittest.TestCase):
    def root_in(self, base, platform='linux'):
        environ = {'XDG_CACHE_HOME': str(base)}
        with mock.patch.dict(os.environ, environ), mock.patch.object(tools.sys, 'platform', platform):
            os.environ.pop('ORCHARD_CACHE', None)
            return tools.cache_root()

    def test_the_cache_is_orchards_and_an_old_one_is_used_until_it_moves(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = pathlib.Path(temporary)
            self.assertEqual(self.root_in(base), base / 'orchard')
            (base / 'orchard2').mkdir()
            self.assertEqual(self.root_in(base), base / 'orchard2')
            (base / 'orchard').mkdir()
            self.assertEqual(self.root_in(base), base / 'orchard')

    def test_on_macos_the_cache_is_under_library_caches(self):
        with tempfile.TemporaryDirectory() as temporary, mock.patch.object(pathlib.Path, 'home', return_value=pathlib.Path(temporary)):
            self.assertEqual(self.root_in(pathlib.Path(temporary), 'darwin'), pathlib.Path(temporary) / 'Library/Caches/orchard')


class VersionChoiceTests(unittest.TestCase):
    def test_the_answer_picks_the_route(self):
        for answer, chosen in (('1', 'palera1n'), ('2', 'checkra1n'), ('3', 'dopamine')):
            with mock.patch('builtins.input', return_value=answer), mock.patch('sys.stdout', io.StringIO()):
                self.assertEqual(launcher.route(None), chosen)

    def test_the_options_skip_the_question(self):
        with mock.patch('builtins.input', side_effect=AssertionError('asked')):
            self.assertEqual(launcher.route(14), 'checkra1n')
            self.assertEqual(launcher.route(17), 'palera1n')
            self.assertEqual(launcher.route(None, dopamine=True), 'dopamine')
            self.assertEqual(launcher.route(18, dopamine=True), 'dopamine')

    def test_older_than_12_and_other_answers_are_refused(self):
        with self.assertRaises(ValueError):
            launcher.route(11)
        with self.assertRaises(ValueError):
            launcher.route(14, dopamine=True)
        with mock.patch('builtins.input', return_value='5'), mock.patch('sys.stdout', io.StringIO()), self.assertRaises(ValueError):
            launcher.route(None)


class BootRunTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.log = pathlib.Path(self.temporary.name) / 'tool.log'

    def run_tool(self, script, **kwargs):
        with mock.patch('sys.stdout', io.StringIO()) as out:
            try:
                return boot_run.run(['sh', '-c', script], self.log, **kwargs)
            finally:
                self.out = out.getvalue()

    def test_the_tools_output_goes_to_the_log_and_the_hint_to_the_terminal(self):
        self.run_tool('echo ":: Palera1n banner"; echo "Booting..."')
        self.assertIn('Booting...', self.log.read_text())
        self.assertNotIn('banner', self.out)
        self.assertIn('reconnect the cable at the device', self.out)

    def test_a_failure_shows_the_end_of_the_log(self):
        with self.assertRaisesRegex(ValueError, '(?s)did not boot.*Timed out waiting for download mode.*tool.log'):
            self.run_tool('echo noise; echo "Timed out waiting for download mode"; exit 1')

    def test_a_tool_that_never_finishes_is_stopped_with_its_children(self):
        with self.assertRaisesRegex(ValueError, 'No device booted'):
            self.run_tool('sleep 30 & wait', timeout=1)

    def test_a_tool_that_keeps_waiting_stops_once_the_booted_device_answers(self):
        # checkra1n --cli boots the device, then waits for the next DFU device.
        up, child = self.log.with_name('up'), self.log.with_name('child')
        started = time.monotonic()
        with mock.patch.object(boot_run, 'POLL', 0.05):
            outcome = self.run_tool(f'sleep 30 & echo $! > {child}; echo " - [*]: All Done"; touch {up}; wait',
                                    booted=up.exists)
        self.assertEqual(outcome, 'booted')
        self.assertLess(time.monotonic() - started, 10)
        self.assertIn('All Done', self.log.read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(int(child.read_text()), 0)

    def test_the_stopped_tool_is_asked_to_exit_before_it_is_killed(self):
        up = self.log.with_name('up')
        with mock.patch.object(boot_run, 'POLL', 0.05):
            self.run_tool(f'trap "echo terminated; exit 0" TERM; touch {up}; while :; do sleep 0.1; done', booted=up.exists)
        self.assertIn('terminated', self.log.read_text())

    def test_its_done_line_without_a_booted_device_is_not_a_boot(self):
        with mock.patch.object(boot_run, 'POLL', 0.05), self.assertRaisesRegex(ValueError, 'No device booted'):
            self.run_tool('echo " - [*]: All Done"; sleep 30 & wait', timeout=1, booted=lambda: False)

    def test_a_failure_before_the_device_answers_is_still_a_failure(self):
        with self.assertRaisesRegex(ValueError, '(?s)did not boot.*Exploit failed'):
            self.run_tool('echo "Exploit failed"; exit 1', booted=lambda: False)

    def test_a_tool_that_exits_after_booting_says_so(self):
        self.assertEqual(self.run_tool('echo booted', booted=lambda: False), 'exited')


class OverlayReuseTests(unittest.TestCase):
    def test_an_overlay_from_another_palera1n_is_not_reused(self):
        with tempfile.TemporaryDirectory() as directory:
            overlay = pathlib.Path(directory) / 'release-x.dmg'
            overlay.write_bytes(b'image')
            overlay.with_suffix('.json').write_text('{"palera1n": {"installedBinarySHA256": "old"}}')
            self.assertFalse(launcher.made_by(overlay, {'installedBinarySHA256': 'pinned'}))
            self.assertTrue(launcher.made_by(overlay, {'installedBinarySHA256': 'old'}))
            overlay.with_suffix('.json').unlink()
            self.assertFalse(launcher.made_by(overlay, {'installedBinarySHA256': 'old'}))


class FakeUsbmuxd(threading.Thread):
    """Answers ListDevices and Connect like usbmuxd, then echoes the tunnel back."""

    def __init__(self, path, refuse=False):
        super().__init__(daemon=True)
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(path)
        self.server.listen(4)
        self.refuse = refuse
        self.connects = []

    def reply(self, conn, message, tag):
        body = plistlib.dumps(message)
        conn.sendall(struct.pack('<IIII', 16 + len(body), 1, 8, tag) + body)

    def run(self):
        while True:
            conn, _ = self.server.accept()
            length, _, _, tag = struct.unpack('<IIII', conn.recv(16))
            body = b''
            while len(body) < length - 16:
                body += conn.recv(length - 16 - len(body))
            message = plistlib.loads(body)
            if message['MessageType'] == 'ListDevices':
                self.reply(conn, {'DeviceList': [{'DeviceID': 7, 'Properties': {'SerialNumber': 'abc', 'ConnectionType': 'USB'}}]}, tag)
                conn.close()
            else:
                self.connects.append((message['DeviceID'], socket.ntohs(message['PortNumber'])))
                self.reply(conn, {'MessageType': 'Result', 'Number': 3 if self.refuse else 0}, tag)
                if not self.refuse:
                    conn.sendall(conn.recv(100))
                conn.close()


class UsbmuxTests(unittest.TestCase):
    def serve(self, refuse=False):
        directory = tempfile.mkdtemp(dir='/tmp')
        self.addCleanup(lambda: (os.path.exists(path) and os.unlink(path), os.rmdir(directory)))
        path = os.path.join(directory, 'mux')
        server = FakeUsbmuxd(path, refuse)
        server.start()
        patcher = mock.patch.object(usbmux, 'SOCKET', path)
        patcher.start()
        self.addCleanup(patcher.stop)
        return server

    def test_lists_the_device_and_tunnels_to_its_port(self):
        server = self.serve()
        self.assertEqual(usbmux.devices(), [(7, 'abc')])
        sock = usbmux.connect(44)
        sock.sendall(b'SSH-2.0-test')
        self.assertEqual(sock.recv(100), b'SSH-2.0-test')
        sock.close()
        self.assertEqual(server.connects, [(7, 44)])

    def test_a_refused_port_is_reported(self):
        self.serve(refuse=True)
        with self.assertRaisesRegex(usbmux.UsbmuxError, 'refused'):
            usbmux.connect(44)

    def test_the_boot_counts_once_the_ssh_server_greets(self):
        def serving(greeting):
            def connect(port, udid):
                self.assertEqual(port, 44)
                ours, theirs = socket.socketpair()
                theirs.sendall(greeting)
                theirs.close()
                return ours
            return connect
        self.assertIsNone(checkra1n_route.ssh_problem(connect=serving(b'SSH-2.0-dropbear\r\n')))
        self.assertEqual(checkra1n_route.ssh_problem(connect=serving(b'')), 'no SSH greeting')

    def test_only_a_refused_port_on_a_listed_device_means_it_restarted(self):
        def refusing(port, udid):
            raise usbmux.Refused('refused')
        def unlisted(port, udid):
            raise usbmux.UsbmuxError('No iOS device is connected over USB.')
        self.assertTrue(checkra1n_route.checkra1n_gone(connect=refusing))
        self.assertFalse(checkra1n_route.checkra1n_gone(connect=unlisted), 'restarting or unplugged: not yet')
        self.assertFalse(checkra1n_route.checkra1n_gone(connect=lambda port, udid: socket.socketpair()[0]), 'locked but listening')

    def test_the_prompt_ends_when_the_device_restarts(self):
        output, polls = io.StringIO(), []
        def nothing_typed(read, write, error, timeout):
            polls.append(timeout)
            return [], [], []
        with mock.patch('sys.stdout', output), self.assertRaises(checkra1n_route.Restarted):
            checkra1n_route.ask_or_restart('type done: ', gone=lambda: len(polls) >= 3, wait=nothing_typed, stdin=io.StringIO())
        self.assertEqual(len(polls), 3)
        self.assertTrue(output.getvalue().startswith('type done: '))
        typed = io.StringIO('done\n')
        with mock.patch('sys.stdout', io.StringIO()):
            answer = checkra1n_route.ask_or_restart('type done: ', gone=lambda: True, wait=lambda r, w, e, t: (r, [], []), stdin=typed)
        self.assertEqual(answer, 'done', 'what is typed wins over the check')

    def test_a_device_without_the_ssh_server_has_not_booted(self):
        self.serve(refuse=True)
        self.assertIn('refused', checkra1n_route.ssh_problem())
        self.assertFalse(checkra1n_route.ssh_answers())

    def test_a_missing_service_is_explained(self):
        with mock.patch.object(usbmux, 'SOCKET', '/nonexistent/usbmuxd'), self.assertRaisesRegex(usbmux.UsbmuxError, 'usbmuxd'):
            usbmux.devices()


class Recorder:
    def __init__(self, failing=()):
        self.commands, self.inputs, self.failing = [], [], failing

    def __call__(self, argv, **kwargs):
        script = argv[-1]
        self.commands.append(script)
        self.inputs.append(kwargs.get('input'))
        code = 1 if any(f in script for f in self.failing) else 0
        return subprocess.CompletedProcess(argv, code, b'', b'denied' if code else b'')


class SessionTests(unittest.TestCase):
    def setUp(self):
        # No real device is asked whether it restarted.
        patcher = mock.patch.object(checkra1n_route, 'checkra1n_gone', return_value=False)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.work = pathlib.Path(self.temporary.name)
        app = self.work / 'payload/ResizeAPFS.app'
        (app / 'Base.lproj').mkdir(parents=True)
        (app / 'ResizeAPFS').write_bytes(b'binary')
        (app / 'ResizeAPFS').chmod(0o755)
        (app / 'Info.plist').write_bytes(b'plist')
        (app / 'Base.lproj/Main.strings').write_bytes(b'strings')
        (self.work / 'payload/resize-helper').write_bytes(b'helper')
        self.app, self.helper = checkra1n_route.payload(self.work / 'payload')

    def test_install_copies_every_file_with_its_mode_then_registers(self):
        recorder = Recorder()
        session = checkra1n_route.Session(self.work, run=recorder)
        checkra1n_route.install(session, self.app, self.helper)
        joined = '\n'.join(recorder.commands)
        self.assertIn('mkdir -p /private/var/ResizeAPFS && chmod 755 /private/var/ResizeAPFS', joined)
        self.assertIn('cat > /private/var/ResizeAPFS/resize-helper && chmod 755', joined)
        self.assertIn('cat > /private/var/ResizeAPFS/ResizeAPFS.app/ResizeAPFS && chmod 755', joined)
        self.assertIn('cat > /private/var/ResizeAPFS/ResizeAPFS.app/Info.plist && chmod 644', joined)
        self.assertIn('/private/var/ResizeAPFS/ResizeAPFS.app/Base.lproj', joined)
        self.assertIn(b'helper', recorder.inputs)
        self.assertEqual(recorder.commands[-1], '/private/var/ResizeAPFS/resize-helper --register-app /private/var/ResizeAPFS/ResizeAPFS.app')

    def test_install_writes_only_to_the_data_partition(self):
        """A stock checkra1n boot mounts the system partition read-only: no step may need it writable."""
        recorder = Recorder()
        checkra1n_route.install(checkra1n_route.Session(self.work, run=recorder), self.app, self.helper)
        for command in recorder.commands:
            for word in shlex.split(command.replace(';', ' ').replace('&&', ' ')):
                if word.startswith('/'):
                    self.assertTrue(word.startswith('/private/var/ResizeAPFS'), command)
        self.assertNotIn('/Applications', '\n'.join(recorder.commands))

    def test_an_executable_without_its_execute_bit_is_still_installed_executable(self):
        (self.app / 'ResizeAPFS').write_bytes(b'\xcf\xfa\xed\xfe' + b'\0' * 12)
        (self.app / 'ResizeAPFS').chmod(0o644)
        recorder = Recorder()
        checkra1n_route.install(checkra1n_route.Session(self.work, run=recorder), self.app, self.helper)
        self.assertIn('cat > /private/var/ResizeAPFS/ResizeAPFS.app/ResizeAPFS && chmod 755', '\n'.join(recorder.commands))

    def test_a_failing_step_names_itself(self):
        session = checkra1n_route.Session(self.work, run=Recorder(failing=('--register-app',)))
        with self.assertRaisesRegex(ValueError, 'Adding the app to the home screen failed on the device: denied'):
            checkra1n_route.install(session, self.app, self.helper)

    def test_cleanup_stops_the_helper_unregisters_and_deletes(self):
        recorder = Recorder()
        session = checkra1n_route.Session(self.work, run=recorder)
        checkra1n_route.finish(session)
        self.assertIn('kill "$pid"', recorder.commands[0])
        self.assertIn('kill -9', recorder.commands[0], 'a helper that ignores the request is still stopped')
        self.assertEqual(recorder.commands[-1], '/private/var/ResizeAPFS/resize-helper --unregister-app '
                         '/private/var/ResizeAPFS/ResizeAPFS.app; rm -rf /private/var/ResizeAPFS')

    def coded(self, codes):
        """A runner answering each command with the first code whose key is in it (else 0)."""
        commands = []
        def run(argv, **kwargs):
            commands.append(argv[-1])
            code = next((c for key, c in codes if key in argv[-1]), 0)
            return subprocess.CompletedProcess(argv, code, b'', b'')
        return run, commands

    def test_only_a_clear_answer_from_the_helper_counts_as_not_busy(self):
        for code, expected in [(0, True), (1, False), (255, None), (127, None)]:
            run, _ = self.coded([('--operation-active', code)])
            self.assertIs(checkra1n_route.busy(checkra1n_route.Session(self.work, run=run)), expected, code)

    def test_finish_stops_nothing_while_a_resize_runs_or_the_device_is_silent(self):
        for code, expected in [(3, 'busy'), (255, 'unanswered')]:
            run, commands = self.coded([('kill', code)])
            self.assertEqual(checkra1n_route.finish(checkra1n_route.Session(self.work, run=run)), expected)
            self.assertNotIn('--unregister-app', '\n'.join(commands), 'the app stays while the helper may run')
        run, commands = self.coded([])
        self.assertEqual(checkra1n_route.finish(checkra1n_route.Session(self.work, run=run)), 'removed')
        # The device script asks the helper again before stopping it.
        self.assertTrue(commands[0].startswith('if /private/var/ResizeAPFS/resize-helper --operation-active; then exit 3; fi;'))

    def silent_then(self, answers):
        """A session whose --operation-active check gives `answers` in turn (then 1)."""
        answers = iter(answers)
        run, commands = self.coded([])
        def runner(argv, **kwargs):
            script = argv[-1]
            if script.endswith('--operation-active'):
                commands.append(script)
                code = next(answers, 1)
                if code == 'timeout':
                    raise subprocess.TimeoutExpired(argv, kwargs.get('timeout'))
                return subprocess.CompletedProcess(argv, code, b'', b'')
            return run(argv, **kwargs)
        return checkra1n_route.Session(self.work, run=runner), commands

    def test_a_silent_device_is_asked_again_until_it_answers(self):
        session, commands = self.silent_then([255, 'timeout', 1])
        prompts, output, sleeps = [], io.StringIO(), []
        with mock.patch('sys.stdout', output):
            checkra1n_route.leave(session, ask=answering(prompts), sleep=sleeps.append)
        self.assertEqual(len(prompts), 1, 'one answer')
        self.assertEqual(output.getvalue().count('Waiting for the device to answer. Unlock it if it is locked.'), 1)
        self.assertEqual(len(sleeps), 2)
        self.assertEqual(sum('--unregister-app /private/var/ResizeAPFS/ResizeAPFS.app; rm -rf' in c for c in commands), 1)

    def test_a_running_resize_found_after_silence_asks_for_enter_again(self):
        session, commands = self.silent_then([255, 0, 1])
        prompts, output = [], io.StringIO()
        with mock.patch('sys.stdout', output):
            checkra1n_route.leave(session, ask=answering(prompts), sleep=lambda s: None)
        self.assertEqual(len(prompts), 2)
        self.assertIn('A resize is still running. Wait until the app shows it has finished.', output.getvalue())

    def test_only_typing_done_removes_the_app(self):
        session, commands = self.silent_then([1])
        answers = iter(['', 'y', 'Done '])
        prompts, output = [], io.StringIO()
        with mock.patch('sys.stdout', output):
            checkra1n_route.leave(session, ask=lambda p: prompts.append(p) or next(answers), sleep=lambda s: None)
        self.assertEqual(len(prompts), 3)
        self.assertEqual(output.getvalue().count('Resize APFS stays on the device.'), 2)
        self.assertEqual(sum('--unregister-app' in c for c in commands), 1, 'removed once, after "done"')

    def test_ctrl_c_while_waiting_removes_nothing(self):
        session, commands = self.silent_then([255] * 10)
        def interrupt(seconds):
            raise KeyboardInterrupt
        with mock.patch('sys.stdout', io.StringIO()), self.assertRaises(KeyboardInterrupt):
            checkra1n_route.leave(session, ask=lambda p: 'done', sleep=interrupt)
        self.assertFalse(any('kill' in c or '--unregister-app' in c for c in commands))

    def test_a_failed_connection_during_removal_is_retried(self):
        run, commands = self.coded([('--unregister-app /private/var/ResizeAPFS/ResizeAPFS.app; rm -rf', 255)])
        self.assertEqual(checkra1n_route.finish(checkra1n_route.Session(self.work, run=run)), 'unanswered')

    def test_the_whole_session_says_removed_once(self):
        session, commands = self.silent_then([255, 255, 1])
        prompts, output = [], io.StringIO()
        with mock.patch.object(checkra1n_route, 'payload', return_value=(self.app, self.helper)), \
                mock.patch.object(checkra1n_route.boot_run, 'run', return_value='booted'), \
                mock.patch.object(checkra1n_route, 'Session', return_value=session), \
                mock.patch.object(checkra1n_route, 'checkra1n_command', return_value=['checkra1n']), \
                mock.patch.object(checkra1n_route.time, 'sleep'), \
                mock.patch.object(session, 'open'), mock.patch('sys.stdout', output):
            checkra1n_route.run('checkra1n', ask=answering(prompts))
        self.assertEqual(len(prompts), 1)
        self.assertEqual(output.getvalue().count('Waiting for the device to answer.'), 1)
        self.assertEqual(output.getvalue().count('Removed.'), 1)

    def test_a_restart_after_the_rename_starts_checkra1n_again(self):
        rounds, output = [], io.StringIO()
        def session_round(executable, app, helper, ask):
            rounds.append(executable)
            if len(rounds) == 1:
                raise checkra1n_route.Restarted
        with mock.patch.object(checkra1n_route, 'payload', return_value=(self.app, self.helper)), \
                mock.patch.object(checkra1n_route, 'session_round', side_effect=session_round), mock.patch('sys.stdout', output):
            checkra1n_route.run('checkra1n', ask=answering([]))
        self.assertEqual(rounds, ['checkra1n', 'checkra1n'])
        self.assertEqual(output.getvalue().count('The device restarted, as the app said it would.'), 1)

    def test_a_silent_device_that_restarted_after_done_starts_over(self):
        session, commands = self.silent_then([255] * 5)
        with mock.patch('sys.stdout', io.StringIO()), self.assertRaises(checkra1n_route.Restarted):
            checkra1n_route.leave(session, ask=lambda p: 'done', sleep=lambda s: None, gone=lambda: True)
        self.assertFalse(any('kill' in c or '--unregister-app' in c for c in commands), 'nothing to clean up on a restarted device')

    def test_leftovers_are_removed_from_the_session_folder_and_the_old_location(self):
        recorder = Recorder()
        checkra1n_route.remove_leftovers(checkra1n_route.Session(self.work, run=recorder))
        script = recorder.commands[-1]
        # The old location's own helper unregisters its app; then the current session folder.
        self.assertIn('if [ -x /var/root/ResizeAPFS/session/resize-helper ] && [ -d /Applications/ResizeAPFS.app ]; '
                      'then /var/root/ResizeAPFS/session/resize-helper --unregister-app /Applications/ResizeAPFS.app; fi; '
                      'rm -rf /Applications/ResizeAPFS.app /var/root/ResizeAPFS/session', script)
        self.assertIn('if [ -x /private/var/ResizeAPFS/resize-helper ] && [ -d /private/var/ResizeAPFS/ResizeAPFS.app ]; '
                      'then /private/var/ResizeAPFS/resize-helper --unregister-app /private/var/ResizeAPFS/ResizeAPFS.app; fi; '
                      'rm -rf /private/var/ResizeAPFS/ResizeAPFS.app /private/var/ResizeAPFS', script)
        self.assertLess(script.index('/Applications/ResizeAPFS.app'), script.index('/private/var/ResizeAPFS/resize-helper'))

    def test_the_helper_serves_the_app_in_the_session_folder_detached_from_ssh(self):
        recorder = Recorder()
        checkra1n_route.start_helper(checkra1n_route.Session(self.work, run=recorder))
        script = recorder.commands[-1]
        self.assertIn('/private/var/ResizeAPFS/resize-helper --session --allow-writes --ui-path /private/var/ResizeAPFS/ResizeAPFS.app/ResizeAPFS', script)
        # A dropped SSH connection must not end the helper (Berkay, #10).
        self.assertLess(script.index("trap '' HUP"), script.index('resize-helper'))
        self.assertIn('</dev/null >/private/var/ResizeAPFS/helper.log 2>&1 & echo $! > /private/var/ResizeAPFS/helper.pid', script)

    def test_the_session_never_saves_a_host_key_or_offers_our_keys(self):
        session = checkra1n_route.Session(self.work, run=Recorder())
        self.assertIn('UserKnownHostsFile=/dev/null', session.base)
        self.assertIn('PubkeyAuthentication=no', session.base)
        self.assertTrue(any(a.startswith('ProxyCommand=') and 'usbmux.py' in a and ' 44' in a for a in session.base))

    def test_a_release_without_the_ios12_app_says_so(self):
        with self.assertRaisesRegex(ValueError, 'no iOS 12-14 app'):
            checkra1n_route.payload(self.work / 'missing')

    def test_a_second_device_is_reported_at_once(self):
        polls = []
        def problem_source(port, udid):
            polls.append(port)
            raise usbmux.MultipleDevices('More than one iOS device is connected. Connect only the device to resize.')
        with mock.patch.object(usbmux, 'connect', side_effect=problem_source), mock.patch('sys.stdout', io.StringIO()):
            with self.assertRaisesRegex(ValueError, 'More than one iOS device'):
                checkra1n_route.wait_for_ssh(timeout=300, sleep=lambda s: None, now=lambda: 0)
            with self.assertRaisesRegex(ValueError, 'More than one iOS device'):
                checkra1n_route.ssh_answers()
        self.assertEqual(len(polls), 2, 'one poll each, no waiting')

    def test_waiting_gives_up_with_advice(self):
        clock = iter(range(0, 1000, 100))
        with mock.patch.object(usbmux, 'connect', side_effect=usbmux.UsbmuxError('No iOS device is connected over USB.')), \
                mock.patch('sys.stdout', io.StringIO()):
            with self.assertRaisesRegex(ValueError, 'did not come up'):
                checkra1n_route.wait_for_ssh(timeout=300, sleep=lambda s: None, now=lambda: next(clock))


if __name__ == '__main__':
    unittest.main()
