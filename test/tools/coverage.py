#!/usr/bin/env python3
"""Regression tests for fail-closed production-source coverage reporting."""
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools/coverage'))
from report import build_report, parse_lcov, parse_summary
from run import clean_env, execute
from unittest.mock import patch


class CoverageTest(unittest.TestCase):
    def fixture(self, root):
        (root / 'src').mkdir()
        (root / 'src/C.sol').write_text('contract C {\nfunction f() external {}\n}\n')
        (root / 'src/I.sol').write_text('interface I {}\n')
        scope = {'schemaVersion': 1, 'sourceRoot': 'src', 'nonExecutableSources': {
            'src/I.sol': {'sha256': hashlib.sha256((root/'src/I.sol').read_bytes()).hexdigest(), 'reason': 'Interface.'}}}
        log = '| src/C.sol | 100.00% (1/1) | 50.00% (1/2) | 50.00% (1/2) | 100.00% (1/1) |\n'
        lcov = 'TN:\nSF:src/C.sol\nDA:2,5\nFN:2,C.f\nFNDA:5,C.f\nBRDA:2,0,0,5\nBRDA:2,0,1,-\nLF:1\nLH:1\nFNF:1\nFNH:1\nBRF:2\nBRH:1\nend_of_record\n'
        return scope, log, lcov

    def test_counts_include_uncovered_statements_and_branch_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); scope, log, lcov = self.fixture(root)
            report = build_report(root, scope, log, lcov)
            self.assertFalse(report['fullCoverage'])
            self.assertEqual(report['totals']['statements'], {'covered': 1, 'total': 2})
            self.assertEqual(report['files'][0]['uncoveredBranches'], [{'line': 2, 'block': '0', 'branch': '1'}])
            self.assertEqual(report['files'][1]['status'], 'no-executable-items')

    def test_new_unmeasured_source_cannot_silently_disappear(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); args = self.fixture(root)
            (root/'src/New.sol').write_text('contract New { function f() public {} }')
            with self.assertRaisesRegex(ValueError, 'missing executable coverage'):
                build_report(root, *args)

    def test_declaration_allowlist_cannot_hide_new_behavior(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); args = self.fixture(root)
            (root/'src/I.sol').write_text('contract I { function f() public {} }')
            with self.assertRaisesRegex(ValueError, 'declaration-only source changed'):
                build_report(root, *args)

    def test_lcov_and_summary_must_agree(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); scope, log, lcov = self.fixture(root)
            with self.assertRaisesRegex(ValueError, 'count mismatch'):
                build_report(root, scope, log, lcov.replace('LH:1', 'LH:0'))

    def test_tool_declared_and_item_hit_discrepancy_is_visible(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); scope, log, lcov = self.fixture(root)
            report = build_report(root, scope, log, lcov.replace('DA:2,5', 'DA:2,0'))
            self.assertEqual(len(report['lcovItemDiscrepancies']), 1)
            self.assertFalse(report['fullCoverage'])

    def test_missing_or_duplicate_summary_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'no production'):
            parse_summary('Ran 0 tests')
        row = '| src/C.sol | 100.00% (1/1) | 100.00% (1/1) | 100.00% (1/1) | 100.00% (1/1) |\n'
        with self.assertRaisesRegex(ValueError, 'duplicate summary'):
            parse_summary(row + row)

    def test_truncated_or_ambiguous_lcov_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'unterminated'):
            parse_lcov('SF:src/C.sol\nDA:2,1\n')
        with self.assertRaisesRegex(ValueError, 'duplicate LCOV'):
            parse_lcov('SF:src/C.sol\nend_of_record\n' * 2)

    def test_source_map_warnings_remain_visible(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); scope, log, lcov = self.fixture(root)
            report = build_report(root, scope, 'could not find anchor\n' + log, lcov)
            self.assertEqual(report['sourceMapWarningCount'], 1)

    def test_failed_preflight_invalidates_stale_success(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); (root/'deployments/coverage').mkdir(parents=True)
            latest = root/'deployments/coverage/latest.json'
            latest.write_text('{"status":"measured","fullCoverage":true}')
            (root/'.env').write_text('')
            self.assertEqual(execute(root), 1)
            result = json.loads(latest.read_text())
            self.assertEqual(result['status'], 'failed')
            self.assertFalse(result['fullCoverage'])

    def test_environment_cannot_override_test_selection_or_enable_rpc(self):
        with patch.dict('os.environ', {'FOUNDRY_MATCH_TEST': 'Nothing', 'FORGE_ALLOW_FAILURE': 'true',
                                     'ETH_RPC_URL': 'https://invalid.example', 'ADAPTER_FORK': '1', 'SWAP_FORK': '1'}):
            env = clean_env()
            self.assertNotIn('FOUNDRY_MATCH_TEST', env)
            self.assertNotIn('FORGE_ALLOW_FAILURE', env)
            self.assertNotIn('ETH_RPC_URL', env)
            self.assertEqual(env['ADAPTER_FORK'], '0')
            self.assertEqual(env['SWAP_FORK'], '0')

    def test_full_gate_rejects_measured_gaps_and_source_drift(self):
        for drift in (False, True):
            with self.subTest(sourceDrift=drift), tempfile.TemporaryDirectory() as directory:
                root = Path(directory); scope, log, lcov = self.fixture(root)
                for name in ('test/acceptance', 'script', 'lib', 'tools/coverage'):
                    (root/name).mkdir(parents=True)
                for name in ('foundry.toml', 'foundry.lock', 'remappings.txt'):
                    (root/name).write_text('')
                scope.update(omittedTestFiles={}, forkTestPattern='test/**/Mantle*Fork*.t.sol')
                (root/'test/acceptance/coverage-scope.json').write_text(json.dumps(scope))
                def launch(args, cwd, env, stdout, stderr):
                    self.assertIn('--offline', args)
                    self.assertIn('--ir-minimum', args)
                    stdout.write(log + '\n1 tests passed, 0 failed, 0 skipped\n')
                    (cwd/'lcov.info').write_text(lcov)
                    if drift:
                        (root/'src/C.sol').write_text((root/'src/C.sol').read_text() + '// changed\n')
                    process = unittest.mock.Mock()
                    process.wait.return_value = process.poll.return_value = 0
                    return process
                with patch('run.subprocess.check_output', return_value='forge fixture'), patch('run.subprocess.Popen', side_effect=launch):
                    self.assertEqual(execute(root, require_full=True), 1)
                latest = json.loads((root/'deployments/coverage/latest.json').read_text())
                self.assertEqual(latest['status'], 'failed' if drift else 'below-target')
                self.assertFalse(latest['fullCoverage'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
