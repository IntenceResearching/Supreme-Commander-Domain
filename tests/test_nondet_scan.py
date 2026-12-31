"""T10: the Z12 nondeterminism gate falls on a seeded tostring comparator.

The scanner must exit 1 on a file containing ``tostring(a) < tostring(b)``
inside the scanned sim paths, stay quiet on a clean file, and honour the
allowlist format documented in its docstring (TZ section 5, T10).
"""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCANNER = ROOT / 'tools' / 'nondet_scan.py'

SEEDED = "local function cmp(a, b)\n    return tostring(a) < tostring(b)\nend\n"
CLEAN = "local function cmp(a, b)\n    return a.name < b.name\nend\n"


def run_scan(target, allowlist=None):
    with tempfile.TemporaryDirectory() as out:
        argv = [sys.executable, str(SCANNER), str(target), '--out', out, '--fail-on=all']
        if allowlist:
            argv += ['--allowlist', str(allowlist)]
        proc = subprocess.run(argv, capture_output=True, text=True)
        findings = json.loads((Path(out) / 'nondet.json').read_text(encoding='utf-8'))
        return proc.returncode, findings


class NondetScanGateTests(unittest.TestCase):
    def test_seeded_tostring_comparator_fails_the_gate(self):
        with tempfile.TemporaryDirectory() as tmp:
            seeded = Path(tmp) / 'seeded.lua'
            seeded.write_text(SEEDED, encoding='utf-8')
            code, findings = run_scan(seeded)
            self.assertEqual(code, 1)
            rules = {finding['rule'] for finding in findings['findings']}
            self.assertIn('SORT-TOSTRING', rules)
            self.assertEqual(findings['findings'][0]['file'], str(seeded))
            self.assertEqual(findings['findings'][0]['line'], 2)

    def test_clean_file_passes_the_gate(self):
        with tempfile.TemporaryDirectory() as tmp:
            clean = Path(tmp) / 'clean.lua'
            clean.write_text(CLEAN, encoding='utf-8')
            code, findings = run_scan(clean)
            self.assertEqual(code, 0)
            self.assertEqual(findings['findings'], [])

    def test_allowlisted_line_passes_the_gate(self):
        with tempfile.TemporaryDirectory() as tmp:
            seeded = Path(tmp) / 'seeded.lua'
            seeded.write_text(SEEDED, encoding='utf-8')
            allowlist = Path(tmp) / 'allowlist.txt'
            # Justification lives in the comment above the entry (TZ section 6 style).
            allowlist.write_text(
                '# test seed: operands are plain strings, tostring is idempotent\n'
                'seeded.lua:*:tostring\\(a\\) < tostring\\(b\\)\n', encoding='utf-8')
            code, findings = run_scan(seeded, allowlist)
            self.assertEqual(code, 0)
            self.assertEqual(findings['findings'], [])
            self.assertEqual(findings, {'findings': []})

    def test_allowlist_ignores_comments_and_other_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            seeded = Path(tmp) / 'seeded.lua'
            seeded.write_text(SEEDED, encoding='utf-8')
            allowlist = Path(tmp) / 'allowlist.txt'
            allowlist.write_text(
                '# only a comment\n'
                'other.lua:*:tostring\n', encoding='utf-8')
            code, _ = run_scan(seeded, allowlist)
            self.assertEqual(code, 1)


if __name__ == '__main__':
    unittest.main()
