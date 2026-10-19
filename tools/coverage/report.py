#!/usr/bin/env python3
"""Strictly inventory production-source coverage without hiding missing sources."""
import hashlib
import re
from pathlib import Path

METRICS = ('lines', 'statements', 'branches', 'functions')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def parse_summary(log):
    rows = {}
    for line in log.splitlines():
        cells = [s.strip() for s in line.split('|')]
        if len(cells) < 7 or not cells[1].startswith('src/'):
            continue
        name = cells[1]
        require(name not in rows, 'duplicate summary source: ' + name)
        counts = [re.fullmatch(r'(?:[\d.]+%|N/A)\s*\((\d+)/(\d+)\)', s) for s in cells[2:6]]
        require(all(counts), 'invalid coverage summary row: ' + name)
        rows[name] = {k: {'covered': int(m[1]), 'total': int(m[2])} for k, m in zip(METRICS, counts)}
        require(all(0 <= m['covered'] <= m['total'] for m in rows[name].values()), 'invalid coverage counts')
    require(rows, 'no production-source coverage summary')
    return rows


def parse_lcov(raw):
    result, current = {}, None
    for line in raw.splitlines():
        if line.startswith('SF:'):
            name = line[3:]
            require(current is None, 'unterminated LCOV record')
            current = {'name': name, 'lines': {}, 'branches': {}, 'functionLines': {}, 'functions': {}, 'declared': {}}
        elif line == 'end_of_record':
            require(current is not None, 'unexpected LCOV record terminator')
            name = current.pop('name')
            require(name not in result, 'duplicate LCOV source: ' + name)
            result[name], current = current, None
        elif current is not None:
            if line[:3] in ('LF:', 'LH:', 'FNF', 'FNH', 'BRF', 'BRH'):
                key, value = line.split(':', 1)
                current['declared'][key] = int(value)
            elif line.startswith('DA:'):
                number, hits, *_ = line[3:].split(',')
                current['lines'][int(number)] = int(hits)
            elif line.startswith('BRDA:'):
                number, block, branch, hits = line[5:].split(',')
                current['branches'][(int(number), block, branch)] = 0 if hits == '-' else int(hits)
            elif line.startswith('FN:'):
                number, name = line[3:].split(',', 1)
                require(name not in current['functionLines'], 'ambiguous LCOV function: ' + name)
                current['functionLines'][name] = int(number)
            elif line.startswith('FNDA:'):
                hits, name = line[5:].split(',', 1)
                current['functions'][name] = int(hits)
    require(current is None, 'unterminated LCOV record')
    return result


def build_report(root, scope, log, lcov):
    root = Path(root)
    require(scope.get('schemaVersion') == 1 and scope.get('sourceRoot') == 'src', 'invalid coverage scope')
    rows, details = parse_summary(log), parse_lcov(lcov)
    sources = {str(p.relative_to(root)): p for p in (root / 'src').rglob('*.sol')}
    require(sources and set(rows) <= set(sources), 'unknown or empty production source inventory')
    declarations = scope['nonExecutableSources']
    require(set(declarations) <= set(sources), 'stale declaration-only source inventory')
    files, discrepancies = [], []
    for name, path in sorted(sources.items()):
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if name in declarations:
            require(digest == declarations[name]['sha256'], 'declaration-only source changed; review its scope: ' + name)
        metrics = rows.get(name)
        if metrics is None or all(m['total'] == 0 for m in metrics.values()):
            require(name in declarations, 'production source missing executable coverage: ' + name)
            files.append({'path': name, 'sha256': digest, 'status': 'no-executable-items', 'reason': declarations[name]['reason']})
            continue
        require(name not in declarations, 'declaration-only source unexpectedly has executable items: ' + name)
        require(name in details, 'missing LCOV source: ' + name)
        d = details[name]
        for metric in ('lines', 'branches', 'functions'):
            found, hit = {'lines': ('LF', 'LH'), 'branches': ('BRF', 'BRH'), 'functions': ('FNF', 'FNH')}[metric]
            require(found in d['declared'] and hit in d['declared'], 'missing LCOV totals: ' + name)
            declared = {'covered': d['declared'][hit], 'total': d['declared'][found]}
            require(declared == metrics[metric], 'LCOV/summary count mismatch: ' + name + ':' + metric)
            observed = {'covered': sum(n > 0 for n in d[metric].values()), 'total': len(d[metric])}
            require(observed['total'] == declared['total'], 'LCOV item inventory mismatch: ' + name + ':' + metric)
            if observed != declared:
                # Foundry minimum-IR can declare LH differently from positive DA records.
                # Keep both numbers, use the conservative declared summary, and never call
                # an inconsistent report full coverage even if its displayed totals are 100%.
                discrepancies.append({'path': name, 'metric': metric, 'declared': declared, 'itemHits': observed})
        require(set(d['functions']) == set(d['functionLines']), 'LCOV function inventory mismatch: ' + name)
        source_lines = path.read_text().splitlines()
        uncovered_lines = [n for n, hits in sorted(d['lines'].items()) if hits == 0]
        require(all(1 <= n <= len(source_lines) for n in d['lines']), 'LCOV line outside source: ' + name)
        files.append({'path': name, 'sha256': digest, 'status': 'measured', 'metrics': metrics,
                      'uncoveredLines': [{'line': n, 'source': source_lines[n-1].strip()} for n in uncovered_lines],
                      'uncoveredBranches': [{'line': n, 'block': block, 'branch': branch}
                                            for (n, block, branch), hits in sorted(d['branches'].items()) if hits == 0],
                      'uncoveredFunctions': [{'name': fn, 'line': d['functionLines'][fn]}
                                             for fn, hits in sorted(d['functions'].items()) if hits == 0]})
    totals = {k: {v: sum(f['metrics'][k][v] for f in files if f['status'] == 'measured')
                  for v in ('covered', 'total')} for k in METRICS}
    require(all(v['total'] > 0 for v in totals.values()), 'empty coverage denominator')
    return {'files': files, 'totals': totals, 'lcovItemDiscrepancies': discrepancies,
            'fullCoverage': not discrepancies and all(v['covered'] == v['total'] for v in totals.values()),
            'sourceMapWarningCount': log.count('could not find anchor'),
            'limitations': ['Minimum-IR instrumentation differs from optimized release bytecode.',
                           'Source-map gaps and assembly behavior require review; percentages are tool-reported.',
                           'LCOV supplies line/function/branch locations; statement counts come from Foundry summary.',
                           'Any LCOV declared/item-hit discrepancies remain visible; uncovered-location lists may be incomplete.',
                           'This local contract-test baseline excludes explicitly listed script/gas tests and RPC forks.',
                           'Coverage does not prove assertion quality, complete E2E acceptance, or absence of vulnerabilities.']}


def markdown(report):
    out = ['# Production-source coverage\n', 'Measurement status: **' + report['status'] + '**.\n']
    if 'totals' not in report:
        return '\n'.join(out + [report.get('error', 'Measurement has not completed.')]) + '\n'
    out += ['Full coverage target met: **' + str(report['fullCoverage']).lower() + '**.\n',
            '| Source | Lines | Statements | Branches | Functions |', '|---|---:|---:|---:|---:|']
    def cell(m):
        return f"{100*m['covered']/m['total']:.2f}% ({m['covered']}/{m['total']})" if m['total'] else 'N/A (0/0)'
    for f in report['files']:
        out.append('| ' + f['path'] + ' | ' + (' | '.join(cell(f['metrics'][k]) for k in METRICS)
                    if f['status'] == 'measured' else 'N/A | N/A | N/A | N/A') + ' |')
    out += ['| Total | ' + ' | '.join(cell(report['totals'][k]) for k in METRICS) + ' |',
            '\n## Interpretation\n', *['- ' + s for s in report['limitations']],
            '\nSource-map anchor warnings (all compiled sources): ' + str(report['sourceMapWarningCount']) + '.',
            '\nLCOV declared/item-hit discrepancies: ' + str(len(report['lcovItemDiscrepancies'])) + '.',
            '\nSee report.json for hashes, the complete source inventory, uncovered locations and test omissions.']
    for f in report['files']:
        if f['status'] != 'measured':
            continue
        out += ['\n## ' + f['path'] + '\n',
                'Uncovered lines: ' + (', '.join(str(x['line']) for x in f['uncoveredLines']) or 'none') + '.',
                'Uncovered functions: ' + (', '.join(x['name'] for x in f['uncoveredFunctions']) or 'none') + '.',
                'Uncovered branch paths: ' + str(len(f['uncoveredBranches'])) + '.']
    return '\n'.join(out) + '\n'
