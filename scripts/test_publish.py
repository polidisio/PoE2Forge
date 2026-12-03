import hashlib
import json
import tempfile
import unittest
from pathlib import Path

import publish


class PublishTest(unittest.TestCase):
    def run_publish(self, build_file=None):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            resources, content = tmp / "res", tmp / "content"
            resources.mkdir()
            (content / "builds").mkdir(parents=True)
            (content / "notes").mkdir()
            for name in publish.DATA_FILES:
                (resources / f"{name}.json").write_bytes((publish.RESOURCES / f"{name}.json").read_bytes())
            (content / "notes" / "2026-12-03-hola.md").write_text("# Hola\nTexto\n")
            if build_file:
                (content / "builds" / "a.json").write_text(json.dumps(build_file))
            manifest, built, warnings = publish.publish(resources, content, tmp / "public")
            for entry in manifest["files"].values():
                raw = (tmp / "public" / "v1" / entry["path"]).read_bytes()
                self.assertEqual(hashlib.sha256(raw).hexdigest(), entry["sha256"])
            return built, warnings

    def build(self, **changes):
        build = {"id": "3DB97C0A-4D6A-4A6D-8D91-D1196248AD91", "name": "x", "className": "Witch",
                 "level": 1, "notes": "", "nodes": [], "skills": [], "gear": {}}
        return {"summary": "s", "patch": "0.5.5", "build": {**build, **changes}}

    def test_manifest_and_notes(self):
        built, warnings = self.run_publish(self.build())
        self.assertEqual(built["notes"][0]["title"], "Hola")
        self.assertEqual(warnings, [])

    def test_removed_reference_only_warns(self):
        _, warnings = self.run_publish(self.build(nodes=["nope"]))
        self.assertEqual(warnings, ["a.json: unknown node nope"])

    def test_malformed_build_fails(self):
        with self.assertRaises(ValueError):
            self.run_publish(self.build(level="ten"))


if __name__ == "__main__":
    unittest.main()
