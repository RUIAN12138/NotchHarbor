"""Exercise the installer's process and lock checks without touching installed apps."""
import ast
import os
from pathlib import Path
import unittest
from unittest.mock import Mock, call

SOURCE = Path(__file__).with_name('install-local.py')
TREE = ast.parse(SOURCE.read_text(encoding='utf-8'))
NAMES = {'running_pids', 'stop_installed', 'locked_session', 'launch_check'}
HELPERS = ast.Module(body=[f for f in TREE.body if isinstance(f, ast.FunctionDef) and f.name in NAMES],
                     type_ignores=[])
APP = Path('/Applications/Notch Harbor.app')
EXE = 'NotchHarbor'


class InstallerChecks(unittest.TestCase):
    def setUp(self):
        self.os = Mock(fsencode=os.fsencode)
        self.subprocess = Mock()
        self.scope = {'os': self.os, 'time': Mock(), 'subprocess': self.subprocess}
        exec(compile(HELPERS, str(SOURCE), 'exec'), self.scope)

    def stop(self, samples):
        self.scope['running_pids'] = Mock(side_effect=samples)
        self.scope['stop_installed'](APP, EXE)

    def test_matches_only_target_process(self):
        self.subprocess.check_output.return_value = (
            b' 1 /Applications/Notch Harbor.app/Contents/MacOS/NotchHarbor --background-login\n'
            b' 2 /Applications/Notch Harbor.app/Contents/MacOS/NotchHarborWidget\n'
            b' 3 /tmp/Notch Harbor.app/Contents/MacOS/NotchHarbor\n'
            b' 4 /Applications/Notch Harbor.app/Contents/MacOS/NotchHarbor\n'
        )
        self.assertEqual(self.scope['running_pids'](APP, EXE), [1, 4])

    def test_normal_exit_and_relaunch(self):
        self.stop([[11], [11], [11], [22]])
        self.os.kill.assert_called_once_with(11, 15)

    def test_racing_exit(self):
        self.os.kill.side_effect = ProcessLookupError
        self.stop([[11], [11], []])
        self.os.kill.assert_called_once_with(11, 15)

    def test_grace_period_then_only_original_process(self):
        self.stop([[11]] * 22 + [[11, 22], [22]])
        self.assertEqual(self.scope['time'].sleep.call_count, 20)
        self.assertEqual(self.os.kill.call_args_list, [call(11, 15), call(11, 9)])

    def test_refuses_stuck_process(self):
        with self.assertRaises(RuntimeError):
            self.stop([[11]] * 34)

    def test_window_validation_only_deferred_when_requested_and_locked(self):
        for state, opted_in, quiet in [('locked', False, True), ('locked', True, False),
                                       ('unlocked', True, True), ('unknown', True, True)]:
            self.subprocess.check_output.return_value = state + '\n'
            result = self.scope['launch_check']('checker', APP, opted_in)
            self.assertEqual('--quiet-launch' in result, quiet)


if __name__ == '__main__':
    unittest.main()
