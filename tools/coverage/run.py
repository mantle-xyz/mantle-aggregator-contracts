#!/usr/bin/env python3
"""Measure all owned production sources in an isolated local contract-test run."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import uuid

from report import build_report, markdown, require

ROOT = Path(__file__).resolve().parents[2]


def clean_env():
    env = {k: v for k, v in os.environ.items() if not (
        k.upper().startswith(('FOUNDRY_', 'DAPP_', 'FORGE_', 'ETH_', 'CAST_', 'ANVIL_', 'BROADCAST_', 'DEPLOY_', 'AWS_'))
        or k.upper().endswith(('_PRIVATE_KEY', '_PRIVATE_KEYS'))
        or k in ('BASH_ENV', 'ENV', 'NETWORK', 'PROFILE', 'GAS_FORK_BLOCK'))}
    env.update(ADAPTER_FORK='0', SWAP_FORK='0', RUN_EXTERNAL_WALLET_TEST='0', NO_COLOR='1')
    return env


def fingerprints(root):
    files = []
    for directory in ('src', 'test', 'script', 'lib'):
        files.extend((root / directory).rglob('*.sol'))
    files += list((root / 'tools/coverage').glob('*.py'))
    files += [root / n for n in ('foundry.toml', 'foundry.lock', 'remappings.txt', 'test/acceptance/coverage-scope.json')]
    return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(files)}


def execute(root=ROOT, require_full=False):
    root = Path(root)
    run_id = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + uuid.uuid4().hex[:8]
    output = root / 'deployments/coverage' / run_id
    output.mkdir(parents=True)
    report = {'schemaVersion': 1, 'runId': run_id, 'status': 'running', 'fullCoverage': False,
              'scope': 'All src/**/*.sol; local contract tests, explicitly inventoried test omissions; no RPC.',
              'startedAt': datetime.now(timezone.utc).isoformat()}
    def save():
        (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        (output / 'report.md').write_text(markdown(report))
        (output.parent / 'latest.json').write_text(json.dumps({'runId': run_id, 'status': report['status'],
            'report': str(output / 'report.json'), 'fullCoverage': report['fullCoverage']}, indent=2) + '\n')
    save()
    proc = None
    def interrupted(signum, frame):
        raise InterruptedError('coverage interrupted by signal ' + str(signum))
    handlers = {s: signal.signal(s, interrupted) for s in (signal.SIGINT, signal.SIGTERM)}
    try:
        require(not (root / '.env').exists() and not (root / '.env').is_symlink(), 'project .env is not allowed')
        scope = json.loads((root / 'test/acceptance/coverage-scope.json').read_text())
        require(scope.get('schemaVersion') == 1 and scope.get('sourceRoot') == 'src', 'invalid coverage scope')
        source_hashes = fingerprints(root)
        report['sourceHashes'] = source_hashes
        env = clean_env()
        report['forgeVersion'] = subprocess.check_output(['forge', '--version'], env=env, text=True).strip()
        with tempfile.TemporaryDirectory(prefix='mantle-source-coverage-') as directory:
            work = Path(directory)
            for name in ('src', 'test', 'script'):
                shutil.copytree(root / name, work / name, ignore=shutil.ignore_patterns('__pycache__'))
            for name in ('foundry.toml', 'foundry.lock', 'remappings.txt'):
                shutil.copyfile(root / name, work / name)
            (work / 'lib').symlink_to(root / 'lib', target_is_directory=True)
            (work / 'deployments').mkdir()
            for name in scope['omittedTestFiles']:
                require(name.startswith('test/') and '..' not in Path(name).parts and name.endswith('.t.sol'),
                        'only exact test files may be omitted')
                require((work / name).is_file(), 'stale omitted-test entry: ' + name)
                (work / name).unlink()
            # Do not copy old reports, caches, operator profiles or deployment artifacts.
            # Production src is copied unchanged; only the explicitly listed test files are omitted.
            fork_files = sorted(str(p.relative_to(root)) for p in (root / 'test').rglob('Mantle*Fork*.t.sol'))
            report['omittedTests'] = dict(scope['omittedTestFiles'])
            report['omittedTests'].update({
                p: 'RPC fork acceptance runs separately under task '
                + ('CheckSepoliaFork.' if p == 'test/adapter/MantleSepoliaPropAmmFork.t.sol' else 'CheckFork.')
                for p in fork_files
            })
            report['includedTestFiles'] = sorted(str(p.relative_to(work)) for p in (work / 'test').rglob('*.t.sol')
                                                if str(p.relative_to(work)) not in fork_files)
            args = ['forge', 'coverage', '--offline', '--ir-minimum', '--threads', '1', '--color', 'never',
                    '--fuzz-seed', '0x1', '--no-match-path', scope['forkTestPattern'], '--skip', 'script',
                    '--exclude-tests', '--lcov-version', '1', '--report', 'summary', '--report', 'lcov']
            report['command'] = args
            save()
            print('Measuring production-source coverage: ' + run_id, flush=True)
            with (output / 'forge.log').open('w') as log:
                proc = subprocess.Popen(args, cwd=work, env=env, stdout=log, stderr=subprocess.STDOUT)
                try:
                    code = proc.wait()
                finally:
                    if proc.poll() is None:
                        proc.terminate()
                        try:
                            proc.wait(timeout=10)
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait()
            report['forgeExitCode'] = code
            if (work / 'lcov.info').exists():
                shutil.copyfile(work / 'lcov.info', output / 'lcov.info')
            require(code == 0, 'coverage tests or compilation failed; inspect forge.log')
            log = (output / 'forge.log').read_text()
            endings = re.findall(r'(\d+) tests passed, (\d+) failed, (\d+) skipped', log)
            require(len(endings) == 1, 'missing or ambiguous final test result')
            passed, failed, skipped = map(int, endings[0])
            require(passed > 0 and failed == 0 and skipped == 0, 'coverage requires nonempty, passing, unskipped tests')
            report['tests'] = {'passed': passed, 'failed': failed, 'skipped': skipped}
            report.update(build_report(root, scope, log, (output / 'lcov.info').read_text()))
            require(source_hashes == fingerprints(root), 'source inventory changed during coverage')
            report['status'] = 'below-target' if require_full and not report['fullCoverage'] else 'measured'
    except Exception as error:
        report.update(status='interrupted' if isinstance(error, InterruptedError) else 'failed',
                      fullCoverage=False, error=type(error).__name__ + ': ' + str(error))
    finally:
        for sig, previous in handlers.items():
            signal.signal(sig, previous)
        report['finishedAt'] = datetime.now(timezone.utc).isoformat()
        save()
        print('Report: ' + str(output / 'report.md'), flush=True)
    return 0 if report['status'] == 'measured' else 1


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-full', action='store_true', help='Exit nonzero unless every measured metric is 100%%.')
    args = parser.parse_args()
    raise SystemExit(execute(require_full=args.require_full))
