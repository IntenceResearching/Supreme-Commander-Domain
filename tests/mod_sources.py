"""Every Lua source shipped by this repository, across all mods.

The repository holds two independent FAF mods:

* the repository root — the gameplay mod `Supreme Commander Domain`;
* `desync-probe/` — the passive diagnostic mod (no options, no UI).

Both are uploaded to the Vault separately and both run under FA's Lua 5.0.1, so
the compatibility lints (`test_lua50_compat`, `test_lua50_scoping`,
`test_lua50_upvalues`) must scan both. Keeping the discovery here means a new mod
folder cannot silently escape the lints.
"""

from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]

#: (root, mod_info) pairs: the repository root is a mod itself.
MOD_ROOTS = (
    ("Supreme Commander Domain", REPO_ROOT),
    ("Desync Probe", REPO_ROOT / "desync-probe"),
)


def lua_sources():
    """``[(path, mod_name), ...]`` — every ``lua/**`` and ``hook/**`` file plus ``mod_info.lua``."""
    sources = []
    for name, root in MOD_ROOTS:
        for folder in ("lua", "hook"):
            for path in sorted((root / folder).rglob("*.lua")):
                sources.append((path, name))
        sources.append((root / "mod_info.lua", name))
    return sources


def source_paths():
    return [path for path, _ in lua_sources()]
