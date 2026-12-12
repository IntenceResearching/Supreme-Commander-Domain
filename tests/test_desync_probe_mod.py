"""The Desync Probe must stay a separate, passive, option-free mod.

Requirements this file pins (checked, not promised in prose):

* it is a **separate mod** — own folder, own `mod_info.lua`, own uid prefix, so
  it can be installed alone or next to any gameplay mod, including ours;
* it is **passive** — it registers no callbacks, creates no units, touches no
  economy, has no UI and no options; the only thing it produces is log lines;
* the gameplay mod no longer writes diagnostics, so the two concerns cannot drift
  back together;
* the log format stayed compatible, so `tools/modfinger.py` and
  `tools/desync_verdict.py` read v29 logs and probe logs with one parser.
"""

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROBE = ROOT / "desync-probe"

sys.path.insert(0, str(ROOT / "tools"))

from modfinger import FINGER_PREFIX  # noqa: E402

FINGERPRINT = "[DESYNC_PROBE]"

#: Ни одного упоминания другого мода: ни имени, ни аббревиатуры, ни его uid.
FOREIGN_MARKERS = (
    "SCD",
    "Supreme Commander",
    "supreme_commander_domain",
    "faf-base-domains",
    "oopreme",  # ловит случайные опечатки/перестановки в имени
)

# Anything that would make the probe more than an observer.
FORBIDDEN_API = (
    "CreateUnit",
    "CreateUnitHPR",
    "GiveResource",
    "SetHealth",
    "SetMaxHealth",
    "Kill",
    "Damage",
    "Buff",
    "AddUnitToArmy",
    "CreateProp",
    "IssueCommand",
    "SimCallback",
    "CreateUI",
    "import('/lua/ui",  # UI imports
)


def probe_files():
    return sorted(path for path in PROBE.rglob("*") if path.is_file())


def code_lines(text):
    """Файл без комментариев: тесты про поведение, а не про слова в комментариях."""
    return [line for line in text.splitlines() if not line.strip().startswith("--")]


class DesyncProbeModTests(unittest.TestCase):
    def setUp(self):
        self.info = (PROBE / "mod_info.lua").read_text(encoding="utf-8")
        self.module = (PROBE / "lua/sim/desync_probe.lua").read_text(encoding="utf-8")
        self.hook = (PROBE / "hook/lua/SimCallbacks.lua").read_text(encoding="utf-8")

    def test_is_a_separate_mod_with_its_own_uid(self):
        self.assertTrue(PROBE.is_dir())
        name = re.search(r'name\s*=\s*"([^"]+)"', self.info).group(1)
        uid = re.search(r'uid\s*=\s*"([^"]+)"', self.info).group(1)
        version = int(re.search(r"version\s*=\s*(\d+)", self.info).group(1))

        self.assertEqual(name, "Desync Probe")
        self.assertTrue(uid.startswith("desync_probe_"), uid)
        self.assertEqual(uid, "desync_probe_{}".format(version))
        # и мод-хозяин, и проба следуют схеме «uid = префикс_версия»
        domain = (ROOT / "mod_info.lua").read_text(encoding="utf-8")
        domain_uid = re.search(r'uid\s*=\s*"([^"]+)"', domain).group(1)
        domain_version = int(re.search(r"version\s*=\s*(\d+)", domain).group(1))
        self.assertEqual(domain_uid, "supreme_commander_domain_{}".format(domain_version))
        self.assertNotEqual(domain_uid.split("_")[0], uid.split("_")[0])

        self.assertIn("ui_only = false", self.info)
        self.assertIn("selectable = true", self.info)

    def test_has_no_options_and_no_ui(self):
        # поле options (любой формы: options = {...} или options {} ) запрещено,
        # а слово «options» в описании («no options») — это просто описание
        self.assertIsNone(re.search(r"(?m)^\s*options\s*=", self.info), self.info)
        self.assertFalse(list(PROBE.rglob("*option*")), "probe must not ship an options file")
        self.assertFalse((PROBE / "lua" / "ui").exists(), "probe must not ship UI code")
        self.assertFalse(list(PROBE.rglob("*.bp")), "probe must not ship blueprints")
        self.assertFalse(list(PROBE.rglob("*.dds")) + list(PROBE.rglob("*.png")), "probe must not ship art")

    def test_ships_only_two_lua_files(self):
        files = [path.relative_to(PROBE).as_posix() for path in probe_files()]
        lua_files = [path for path in files if path.endswith(".lua") and path != "mod_info.lua"]
        self.assertEqual(
            sorted(lua_files),
            ["hook/lua/SimCallbacks.lua", "lua/sim/desync_probe.lua"],
            files,
        )

    def test_registers_no_callbacks(self):
        for source, label in ((self.hook, "hook"), (self.module, "module")):
            body = "\n".join(code_lines(source))
            self.assertNotIn("Callbacks.", body, "{} must not touch callbacks".format(label))
        self.assertIn("pcall(probe.Schedule)", self.hook)

    def test_touches_nothing_in_the_game(self):
        for source, label in ((self.module, "module"), (self.hook, "hook")):
            body = "\n".join(code_lines(source))
            for api in FORBIDDEN_API:
                self.assertNotIn(api, body, "{} must not call {}".format(label, api))
        # единственный побочный эффект — строки лога
        self.assertIn("LOG(", self.module)
        self.assertIn("WARN(", self.hook)

    def test_log_format_matches_the_companion_tools(self):
        self.assertEqual(FINGER_PREFIX, FINGERPRINT + " ")
        self.assertIn('"' + FINGERPRINT + " \"", self.module)
        self.assertIn("order %d %s v%s %s", self.module)
        self.assertIn("unit a=%d id=%d bp=%s", self.module)

    def test_mentions_no_other_mod(self):
        """Мод не аффилирован: ни имени, ни аббревиатуры, ни ссылки на чужой репозиторий."""
        for path in probe_files():
            text = path.read_text(encoding="utf-8")
            for marker in FOREIGN_MARKERS:
                self.assertNotIn(marker, text, "{} mentions {}".format(path.relative_to(ROOT), marker))
            self.assertNotIn("github.com", text, "{} links to an unrelated repository".format(path.relative_to(ROOT)))

    def test_writes_only_its_own_tag(self):
        self.assertNotIn("[SCD_MODFINGER]", self.module + self.hook)
        self.assertEqual(self.module.count('"' + FINGERPRINT + " \""), 1)

    def test_gameplay_mod_no_longer_writes_diagnostics(self):
        for folder in ("lua", "hook"):
            for path in (ROOT / folder).rglob("*.lua"):
                text = path.read_text(encoding="utf-8")
                self.assertNotIn(FINGERPRINT, text, "{} still writes the fingerprint".format(path))
                self.assertNotIn("mod_fingerprint", text, "{} still imports the old module".format(path))
        self.assertFalse((ROOT / "lua/sim/mod_fingerprint.lua").exists())


if __name__ == "__main__":
    unittest.main()
