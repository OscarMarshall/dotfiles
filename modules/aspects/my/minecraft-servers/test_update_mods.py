"""Tests for update-mods.py's version choice, against a fake Modrinth.

Usage: test_update_mods.py UPDATE_MODS_PY (run by the flake's `checks.update-minecraft-mods`)
"""

import importlib.util
import sys
import unittest

spec = importlib.util.spec_from_file_location("update_mods", sys.argv.pop(1))
update_mods = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update_mods)


def version(slug, game_version):
    return {
        "date_published": game_version,
        "dependencies": [],
        "files": [{"hashes": {"sha512": f"{slug}-{game_version}"}, "primary": True, "url": f"https://example/{slug}"}],
        "game_versions": [game_version],
        "project_id": slug,
        "version_number": f"{slug}-{game_version}",
        "version_type": "release",
    }


def fake_get(builds):
    """Modrinth's API, with each slug built for the game versions in `builds`."""

    def get(path, **params):
        if path == "/projects":
            return [{"id": slug, "title": slug.title()} for slug in params["ids"]]
        slug = path.removeprefix("/project/").removesuffix("/version")
        return [version(slug, game_version) for game_version in builds[slug]]

    return get


def mod(if_available=False):
    return {"channel": "release", "ifAvailable": if_available, "side": "both"}


class ResolveWorld(unittest.TestCase):
    def resolve(self, builds, mods):
        update_mods.get = fake_get(builds)
        world = {"gameVersion": None, "loader": "fabric", "mods": mods}
        return update_mods.resolve_world("world", world, {"1.0", "1.1"}, ["1.1", "1.0"], {"gameVersion": "1.0"})

    def test_lagging_if_available_mod_is_skipped_not_holding_back(self):
        lock = self.resolve({"base": ["1.0", "1.1"], "extra": ["1.0"]}, {"base": mod(), "extra": mod(if_available=True)})
        self.assertEqual(lock["gameVersion"], "1.1")
        self.assertEqual(lock["mods"].keys(), {"base"})
        self.assertEqual(lock["skipped"], {"extra": {"channel": "release", "side": "both"}})

    def test_available_if_available_mod_is_kept(self):
        lock = self.resolve({"base": ["1.0", "1.1"], "extra": ["1.0", "1.1"]}, {"base": mod(), "extra": mod(if_available=True)})
        self.assertEqual(lock["gameVersion"], "1.1")
        self.assertTrue(lock["mods"]["extra"]["ifAvailable"])
        self.assertNotIn("skipped", lock)

    def test_lagging_required_mod_still_holds_back(self):
        lock = self.resolve({"base": ["1.0", "1.1"], "extra": ["1.0"]}, {"base": mod(), "extra": mod()})
        self.assertEqual(lock["gameVersion"], "1.0")


if __name__ == "__main__":
    unittest.main()
