#!/usr/bin/env python3
"""Static nondeterminism gate for the shipped sim paths (TZ zone Z12).

Line-based regex scan (no Lua parsing) over the sim paths handed to it as
arguments; with no arguments it derives the defaults from the repository it
runs in (SCD / PSG / CAO, detected by marker files). Every match outside the
allowlist is reported to out/nondet.json and out/nondet.md. With
--fail-on=all the process exits 1 when any non-allowlisted match exists, so
a CI step can gate on it:

    python3 tools/nondet_scan.py <sim paths> \
        --allowlist tools/nondet_allowlist.txt --fail-on=all

The allowlist is one entry per line: ``<file>:<line-or-*>:<regex>``, where
``file`` matches the repo-relative path (or any path suffix ending in it),
``line`` is either the exact 1-based line number or ``*`` (any line), and
``regex`` is matched against the raw text of the line. Blank lines and
lines starting with ``#`` are comments; the justification lives in the
comment lines directly above the entry (TZ section 6).

The scanner never edits anything: it only reports. A match is a candidate
for a desync-fix zone or an allowlisted known-false-positive, nothing more.
"""
import argparse
import fnmatch
import json
import re
import sys
from pathlib import Path

RULES = [
    ('SORT-TOSTRING', r'tostring\s*\([^)]*\)\s*[<>]'),
    ('KEY-TOSTRING', r'\[\s*tostring\s*\('),
    ('RNG-MATH', r'math\.random\s*\(|randomseed'),
    ('CLOCK-OS', r'\bos\.(?:time|clock|date)\s*\('),
    ('CLOCK-SYSTEM', r'GetSystemTimeSeconds|GetRealTimeSeconds|GetFrameTimeSeconds'),
    ('BRIDGE-UI-IMPORT', r'import\s*\(\s*[\'"]/lua/ui/'),
    ('ACTIVE-MODS-PAIRS', r'pairs\s*\(\s*__active_mods'),
]
COMPILED = [(name, re.compile(pattern)) for name, pattern in RULES]

CAO_LUA_GLOBS = ['Campaign_AI_Overhaul/lua/Coop*.lua', 'Campaign_AI_Overhaul/lua/CAIOResolve.lua',
                 'Campaign_AI_Overhaul/hook/lua/**/*.lua']


def default_paths(root):
    """Repo-specific sim paths (TZ Z12), detected by marker files.

    Entries that do not exist in the current repository layout are skipped
    with a note instead of failing the scan.
    """
    requested = []
    if (root / 'lua' / 'sim' / 'domain_visual_prototype.lua').exists():
        requested = ['lua/sim', 'hook/lua/SimCallbacks.lua', 'hook/lua/sim']          # SCD
    elif (root / 'mods' / 'current' / 'PlatoonSquadGenerator').exists():
        psg = 'mods/current/PlatoonSquadGenerator'
        requested = [psg + '/lua/runtime.lua', psg + '/lua/service.lua',
                     psg + '/lua/probe.lua', psg + '/hook/lua/SimCallbacks.lua',
                     psg + '/hook/lua/sim']                                           # PSG
    elif (root / 'Campaign_AI_Overhaul').exists():
        requested = CAO_LUA_GLOBS                                                     # CAO
    else:
        raise SystemExit('nondet_scan: cannot detect the repository; pass sim paths explicitly')
    existing = []
    for raw in requested:
        if any(ch in raw for ch in '*?[]') or (root / raw).exists():
            existing.append(raw)
        else:
            print(f'nondet_scan: skipping default path not present in this repo: {raw}',
                  file=sys.stderr)
    return existing


def iter_files(root, paths):
    seen = set()
    for raw in paths:
        if any(ch in raw for ch in '*?[]'):
            candidates = sorted(root.glob(raw))
        elif (root / raw).exists():
            candidates = [root / raw]
        else:
            # A missing path is not fatal (TZ Z12: hook/lua/sim/ does not
            # exist in every tree); say so and keep scanning the rest.
            print(f'nondet_scan: path not present, skipping: {raw}', file=sys.stderr)
            continue
        for path in candidates:
            if path.is_dir():
                candidates = sorted(path.rglob('*.lua'))
            elif path.suffix == '.lua':
                candidates = [path]
            else:
                raise SystemExit(f'nondet_scan: not a Lua file or directory: {path}')
            for candidate in candidates:
                resolved = candidate.resolve()
                if resolved not in seen:
                    seen.add(resolved)
                    yield candidate


def load_allowlist(path):
    entries = []
    if path is None:
        return entries
    for raw in path.read_text(encoding='utf-8').splitlines():
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        file_spec, line_spec, pattern = (line.split(':', 2) + ['', ''])[:3]
        entries.append((file_spec, line_spec, re.compile(pattern)))
    return entries


def is_allowlisted(match, allowlist, relpath):
    line_no, text = match
    for file_spec, line_spec, pattern in allowlist:
        norm = relpath.replace('\\', '/')
        if not (norm == file_spec or norm.endswith('/' + file_spec) or fnmatch.fnmatch(norm, file_spec)):
            continue
        if line_spec != '*' and line_spec != str(line_no):
            continue
        if pattern.search(text):
            return True
    return False


def scan(root, paths, allowlist):
    findings = []
    suppressed = 0
    for file_path in iter_files(root, paths):
        try:
            text = file_path.read_text(encoding='utf-8')
        except UnicodeDecodeError:
            text = file_path.read_text(encoding='utf-8', errors='replace')
        try:
            relpath = file_path.relative_to(root).as_posix()
        except ValueError:
            # Target outside the repository root (e.g. a scratch file handed
            # to the scanner by a test): report it by its absolute path.
            relpath = file_path.resolve().as_posix()
        for rule, pattern in COMPILED:
            for index, line in enumerate(text.splitlines(), start=1):
                if pattern.search(line):
                    finding = {'rule': rule, 'file': relpath, 'line': index, 'text': line.strip()}
                    if is_allowlisted((index, line), allowlist, relpath):
                        suppressed += 1
                    else:
                        findings.append(finding)
    return findings, suppressed


def write_reports(findings, out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / 'nondet.json').write_text(
        json.dumps({'findings': findings}, indent=2, ensure_ascii=False) + '\n',
        encoding='utf-8')
    lines = ['# Nondeterminism scan', '',
             f'{len(findings)} non-allowlisted finding(s).', '']
    by_rule = {}
    for finding in findings:
        by_rule.setdefault(finding['rule'], []).append(finding)
    for rule, _ in RULES:
        items = by_rule.get(rule, [])
        if not items:
            continue
        lines.append(f'## {rule} ({len(items)})')
        lines.append('')
        for item in items:
            lines.append(f"- `{item['file']}:{item['line']}` — `{item['text']}`")
        lines.append('')
    (out_dir / 'nondet.md').write_text('\n'.join(lines), encoding='utf-8')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('paths', nargs='*', help='sim paths (files or directories); '
                        'defaults are derived from the repository')
    parser.add_argument('--allowlist', help='allowlist file (see module docstring)')
    parser.add_argument('--out', default='out', help='report directory (default out/)')
    parser.add_argument('--fail-on', choices=('all', 'none'), default='all',
                        help='exit 1 when any non-allowlisted match exists (default all)')
    parser.add_argument('--root', default='.', help='repository root (default cwd)')
    args = parser.parse_args(argv)
    root = Path(args.root).resolve()
    paths = args.paths or default_paths(root)
    allowlist = load_allowlist(Path(args.allowlist) if args.allowlist else None)
    findings, suppressed = scan(root, paths, allowlist)
    write_reports(findings, root / args.out)
    print(f'nondet_scan: {len(findings)} finding(s), {suppressed} allowlisted '
          f'-> {args.out}/nondet.json, {args.out}/nondet.md')
    for finding in findings:
        print(f"  {finding['rule']}: {finding['file']}:{finding['line']}: {finding['text']}")
    return 1 if (args.fail_on == 'all' and findings) else 0


if __name__ == '__main__':
    sys.exit(main())
