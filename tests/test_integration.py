"""Validation and integration tests for zabbix-template-Oxidized."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import re
import sys
import tempfile
import types
import unittest
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
UUID_V4_RE = re.compile(r"^[a-f0-9]{12}4[a-f0-9]{3}[89ab][a-f0-9]{15}$")


def load_script_module(name: str, path: Path):
    if "fcntl" not in sys.modules:
        fake_fcntl = types.ModuleType("fcntl")
        fake_fcntl.LOCK_EX = 2
        fake_fcntl.LOCK_UN = 8
        fake_fcntl.flock = lambda fd, op: None
        sys.modules["fcntl"] = fake_fcntl

    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class TestZabbixTemplate(unittest.TestCase):
    def setUp(self) -> None:
        self.template_path = REPO_ROOT / "zabbix" / "template_oxidized.yaml"
        self.data = yaml.safe_load(self.template_path.read_text(encoding="utf-8"))

    def test_template_structure_and_cross_version_compatibility(self) -> None:
        export = self.data["zabbix_export"]
        # Use 7.0 schema so 7.0, 7.4, 8.0, and 8.2 can all import it cleanly.
        self.assertEqual(export["version"], "7.0")
        self.assertEqual(len(export["templates"]), 1)
        tpl = export["templates"][0]
        self.assertEqual(tpl["template"], "Oxidized by Zabbix agent 2")
        # 7.4+ Host Wizard fields must be absent for Zabbix 7.0 compatibility.
        self.assertNotIn("wizard_ready", tpl)
        self.assertNotIn("readme", tpl)

    def test_lld_macros_valid(self) -> None:
        allowed_lld_macros = {"{#OX.NODE}", "{#OX.IP}", "{#OX.GROUP}", "{#OX.MODEL}"}
        raw_text = self.template_path.read_text(encoding="utf-8")
        found = set(re.findall(r"\{#[A-Z0-9_.]+\}", raw_text))
        self.assertEqual(found, allowed_lld_macros)

    def test_all_uuids_valid_and_unique(self) -> None:
        uuids: list[str] = []

        def walk(obj):
            if isinstance(obj, dict):
                if "uuid" in obj:
                    uuids.append(str(obj["uuid"]))
                for v in obj.values():
                    walk(v)
            elif isinstance(obj, list):
                for item in obj:
                    walk(item)

        walk(self.data)
        self.assertGreater(len(uuids), 15)
        for u in uuids:
            self.assertRegex(u, UUID_V4_RE, f"Invalid Zabbix UUIDv4: {u}")
        self.assertEqual(len(uuids), len(set(uuids)), "Duplicate UUIDs found")

    def test_dependent_items_triggers_and_lld_settings(self) -> None:
        tpl = self.data["zabbix_export"]["templates"][0]
        items_by_key = {it["key"]: it for it in tpl["items"]}
        self.assertIn("oxidized.status", items_by_key)
        self.assertIn("oxidized.version", items_by_key)
        self.assertIn("oxidized.web.version", items_by_key)
        self.assertIn("oxidized.collector.ts", items_by_key)
        self.assertIn("oxidized.state.corrupt_files", items_by_key)
        self.assertEqual(items_by_key["oxidized.status"]["timeout"], "10s")

        for it in tpl["items"]:
            if it.get("type") == "DEPENDENT":
                self.assertIn(it["master_item"]["key"], items_by_key)

        lld = tpl["discovery_rules"][0]
        self.assertEqual(lld["type"], "DEPENDENT")
        self.assertEqual(lld["enabled_lifetime_type"], "DISABLE_AFTER")
        self.assertIn(lld["master_item"]["key"], items_by_key)

        valuemap_names = {vm["name"] for vm in tpl["valuemaps"]}
        for proto in lld["item_prototypes"]:
            self.assertEqual(proto["type"], "DEPENDENT")
            self.assertIn(proto["master_item"]["key"], items_by_key)
            if "valuemap" in proto:
                self.assertIn(proto["valuemap"]["name"], valuemap_names)

        priorities = {tr["priority"] for tr in lld["trigger_prototypes"]}
        priorities |= {
            tr["priority"]
            for it in tpl["items"]
            for tr in it.get("triggers", [])
        }
        self.assertTrue({"HIGH", "AVERAGE", "WARNING", "INFO"}.issubset(priorities))

        all_triggers = list(lld["trigger_prototypes"]) + [
            tr for it in tpl["items"] for tr in it.get("triggers", [])
        ]
        for tr in all_triggers:
            self.assertEqual(tr.get("manual_close"), "YES", f"Missing manual_close on {tr['name']}")

        # Ensure nodata triggers exist on collector.ts and systemd ActiveState,
        # and that items using nodata() do not have a longer DISCARD_UNCHANGED_HEARTBEAT.
        collector_triggers = items_by_key["oxidized.collector.ts"]["triggers"]
        self.assertTrue(any("nodata(" in t["expression"] for t in collector_triggers))
        active_state_item = items_by_key['systemd.unit.info["{$OXIDIZED.SERVICE.NAME}",ActiveState]']
        self.assertFalse(
            any(
                step["type"] == "DISCARD_UNCHANGED_HEARTBEAT"
                for step in active_state_item.get("preprocessing", [])
            )
        )

        # Ensure Configuration changed uses RECOVERY_EXPRESSION
        cfg_chg = [t for t in lld["trigger_prototypes"] if "Configuration changed" in t["name"]][0]
        self.assertEqual(cfg_chg["recovery_mode"], "RECOVERY_EXPRESSION")
        self.assertIn("last_change_age", cfg_chg["recovery_expression"])

    def test_dashboards_layout_references_and_compatibility(self) -> None:
        tpl = self.data["zabbix_export"]["templates"][0]
        item_keys = {it["key"] for it in tpl["items"]}
        allowed_types = {
            "item",
            "piechart",
            "svggraph",
            "problemsbysv",
            "problems",
            "itemnavigator",
        }
        dashboards = tpl.get("dashboards", [])
        self.assertEqual(len(dashboards), 1)
        dash = dashboards[0]
        self.assertEqual(dash["name"], "Oxidized Overview")
        if "auto_start" in dash:
            self.assertIn(dash["auto_start"], {"YES", "NO"})
        pages = dash["pages"]
        self.assertEqual(len(pages), 2)

        refs: list[str] = []
        for page in pages:
            occupied: set[tuple[int, int]] = set()
            for w in page["widgets"]:
                self.assertIn(w["type"], allowed_types)
                x = int(w.get("x", 0))
                y = int(w.get("y", 0))
                width = int(w["width"])
                height = int(w["height"])
                self.assertGreaterEqual(x, 0)
                self.assertGreaterEqual(y, 0)
                self.assertLessEqual(x + width, 72)
                self.assertLessEqual(y + height, 64)
                for cx in range(x, x + width):
                    for cy in range(y, y + height):
                        self.assertNotIn(
                            (cx, cy),
                            occupied,
                            f"Widget overlap at ({cx},{cy}) on page {page['name']}",
                        )
                        occupied.add((cx, cy))

                if w["type"] in {"problems", "problemsbysv"}:
                    tag_fields = {f["name"]: f["value"] for f in w.get("fields", [])}
                    self.assertEqual(tag_fields.get("tags.0.tag"), "target")
                    self.assertEqual(tag_fields.get("tags.0.value"), "oxidized")

                for f in w.get("fields", []):
                    if f["name"] == "reference":
                        refs.append(f["value"])
                    if f["type"] == "ITEM":
                        self.assertEqual(f["value"]["host"], tpl["template"])
                        self.assertIn(f["value"]["key"], item_keys)

        self.assertEqual(len(refs), len(set(refs)), "Duplicate widget references")


class TestConfigPatcher(unittest.TestCase):
    def setUp(self) -> None:
        self.patcher = load_script_module(
            "oxidized_config_patch",
            REPO_ROOT / "scripts" / "oxidized-config-patch.py",
        )

    def test_add_when_no_hooks_section_preserves_ruby_tags(self) -> None:
        sample = (
            "---\n"
            "username: oxidized\n"
            "prompt: !ruby/regexp /^([\\w.@-]+[#>]\\s?)$/\n"
            "# keep my comment\n"
            "interval: 3600\n"
        )
        updated, changed = self.patcher.add_hook(sample)
        self.assertTrue(changed)
        self.assertIn("!ruby/regexp", updated)
        self.assertIn("# keep my comment", updated)
        self.assertIn("zabbix_monitoring:", updated)

        updated2, changed2 = self.patcher.add_hook(updated)
        self.assertFalse(changed2)
        self.assertEqual(updated, updated2)

    def test_add_into_empty_hooks_with_comment_and_remove(self) -> None:
        sample = "---\ninterval: 3600\nhooks: {} # trailing comment\nsource:\n  default: csv\n"
        updated, changed = self.patcher.add_hook(sample)
        self.assertTrue(changed)
        self.assertIn("hooks:\n  zabbix_monitoring:", updated)
        self.assertIn("source:\n  default: csv", updated)

        removed, r_changed = self.patcher.remove_hook(updated)
        self.assertTrue(r_changed)
        self.assertIn("hooks: {}", removed)
        self.assertNotIn("zabbix_monitoring", removed)

    def test_hooks_with_trailing_comment_and_quoted_key(self) -> None:
        sample = "hooks: # empty section\nsource:\n  default: csv\n"
        updated, changed = self.patcher.add_hook(sample)
        self.assertTrue(changed)
        self.assertIn("zabbix_monitoring:", updated)

        quoted_sample = "'hooks':\n  other:\n    type: exec\n"
        q_updated, q_changed = self.patcher.add_hook(quoted_sample)
        self.assertTrue(q_changed)
        self.assertEqual(q_updated.count("hooks"), 1)
        self.assertIn("zabbix_monitoring:", q_updated)

    def test_update_existing_outdated_hook_in_place(self) -> None:
        outdated = (
            "hooks:\n"
            "  zabbix_monitoring:\n"
            "    type: exec\n"
            "    events: [node_fail]\n"
            "    cmd: /old/path\n"
            "    async: true\n"
            "    timeout: 5\n"
        )
        updated, changed = self.patcher.add_hook(outdated)
        self.assertTrue(changed)
        self.assertIn("events: [node_success, node_fail, post_store, nodes_done]", updated)
        self.assertIn("cmd: /usr/local/bin/oxidized-zabbix-hook", updated)
        self.assertNotIn("/old/path", updated)


class TestHookAndCollector(unittest.TestCase):
    def setUp(self) -> None:
        self.hook = load_script_module(
            "oxidized_zabbix_hook",
            REPO_ROOT / "scripts" / "oxidized-zabbix-hook",
        )
        self.collector = load_script_module(
            "oxidized_zabbix_collector",
            REPO_ROOT / "scripts" / "oxidized-zabbix-collector",
        )
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.state_dir = Path(self.tmp_dir.name)
        self.nodes_dir = self.state_dir / "nodes"
        self.nodes_dir.mkdir(parents=True, exist_ok=True)
        self.cycle_file = self.state_dir / "cycle.json"

    def tearDown(self) -> None:
        self.tmp_dir.cleanup()

    def _with_env(self, env_vars: dict[str, str]):
        old = {k: os.environ.get(k) for k in env_vars}
        os.environ.update(env_vars)
        return old

    def _restore_env(self, old: dict[str, str | None]) -> None:
        for k, v in old.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

    def test_lifecycle_ages_sanitization_and_prune(self) -> None:
        env1 = {
            "OX_NODE_NAME": "core-sw-01.dc1",
            "OX_NODE_IP": "10.0.0.1",
            "OX_NODE_GROUP": "core",
            "OX_NODE_MODEL": "Oxidized::Models::IOS",
            "OX_JOB_STATUS": "success",
            "OX_JOB_TIME": "3.45",
            "OX_REPO_COMMITREF": "abc1234",
            "OX_ERR_TYPE": "",
            "OX_ERR_REASON": "",
        }
        old = self._with_env(env1)
        try:
            self.hook.handle_node_event("node_success", self.nodes_dir, self.cycle_file, 1000)
            self.hook.handle_node_event("post_store", self.nodes_dir, self.cycle_file, 1001)
        finally:
            self._restore_env(old)

        env2 = {
            "OX_NODE_NAME": "edge-fw-02",
            "OX_NODE_IP": "10.0.0.2",
            "OX_NODE_GROUP": "firewalls",
            "OX_NODE_MODEL": "RouterOS",
            "OX_JOB_STATUS": "no_connection",
            "OX_JOB_TIME": "20.1",
            "OX_ERR_TYPE": "Net::SSH::AuthenticationFailed",
            "OX_ERR_REASON": "Auth failed password=SuperSecret123\nsecond line ignored",
        }
        old = self._with_env(env2)
        try:
            self.hook.handle_node_event("node_fail", self.nodes_dir, self.cycle_file, 1005)
        finally:
            self._restore_env(old)

        self.hook.handle_nodes_done(self.nodes_dir, self.cycle_file, 1010)

        out = self.collector.collect(self.state_dir, now=1060)
        self.assertEqual(out["summary"]["total_nodes"], 2)
        self.assertEqual(out["summary"]["ok_nodes"], 1)
        self.assertEqual(out["summary"]["failed_nodes"], 1)
        self.assertEqual(out["summary"]["corrupt_files"], 0)
        self.assertEqual(out["summary"]["cycle_id"], 1)
        self.assertEqual(out["summary"]["last_cycle_done_ts"], 1010)
        self.assertEqual(out["summary"]["last_cycle_age"], 50)
        self.assertEqual(out["summary"]["last_cycle_duration"], 10.0)

        sw1 = out["nodes"]["core-sw-01.dc1"]
        self.assertEqual(sw1["status"], 0)
        self.assertEqual(sw1["model"], "IOS")
        self.assertEqual(sw1["changes_count"], 1)
        self.assertEqual(sw1["commitref"], "abc1234")
        self.assertEqual(sw1["last_success_age"], 60)
        self.assertEqual(sw1["last_change_age"], 59)

        fw2 = out["nodes"]["edge-fw-02"]
        self.assertEqual(fw2["status"], 2)
        self.assertEqual(fw2["consecutive_fails"], 1)
        self.assertIn("password=***", fw2["err_reason"])
        self.assertNotIn("SuperSecret123", fw2["err_reason"])
        self.assertNotIn("second line", fw2["err_reason"])

        # Corrupt file isolation test
        (self.nodes_dir / "broken.json").write_text('{"node": "bad", "status": "not_int"}', encoding="utf-8")
        (self.nodes_dir / "invalid.json").write_text("{not-json", encoding="utf-8")
        out_corrupt = self.collector.collect(self.state_dir, now=1060)
        self.assertEqual(out_corrupt["summary"]["corrupt_files"], 2)
        self.assertEqual(out_corrupt["summary"]["total_nodes"], 2)

        # Prune after 3 cycles
        for ts in (2000, 3000, 4000):
            old = self._with_env(env1)
            try:
                self.hook.handle_node_event("node_success", self.nodes_dir, self.cycle_file, ts)
            finally:
                self._restore_env(old)
            self.hook.handle_nodes_done(self.nodes_dir, self.cycle_file, ts + 5)

        out_after = self.collector.collect(self.state_dir, now=4010)
        self.assertEqual(out_after["summary"]["total_nodes"], 1)
        self.assertIn("core-sw-01.dc1", out_after["nodes"])
        self.assertNotIn("edge-fw-02", out_after["nodes"])

    def test_cached_versions_and_user_install_gem_path(self) -> None:
        # Simulate ~/.local/share/gem/ruby/3.3.0/bin/oxidized
        fake_gem_root = self.state_dir / ".local" / "share" / "gem" / "ruby" / "3.3.0"
        (fake_gem_root / "gems").mkdir(parents=True, exist_ok=True)
        (fake_gem_root / "bin").mkdir(parents=True, exist_ok=True)
        fake_ox_bin = fake_gem_root / "bin" / "oxidized"
        env = self.hook.build_ruby_env(str(fake_ox_bin))
        self.assertIn(str(fake_gem_root), env.get("GEM_PATH", ""))

        # Verify collector reads cached versions from cycle.json
        self.cycle_file.write_text(
            json.dumps({"oxidized_version": "0.38.0", "oxidized_web_version": "0.19.0"}),
            encoding="utf-8",
        )
        self.assertEqual(self.collector.get_oxidized_version(self.state_dir), "0.38.0")
        self.assertEqual(self.collector.get_oxidized_web_version(self.state_dir), "0.19.0")


class TestLineEndings(unittest.TestCase):
    def test_no_crlf_in_linux_files(self) -> None:
        targets = [
            REPO_ROOT / "install.sh",
            REPO_ROOT / "uninstall.sh",
            REPO_ROOT / "scripts" / "oxidized-zabbix-hook",
            REPO_ROOT / "scripts" / "oxidized-zabbix-collector",
            REPO_ROOT / "scripts" / "oxidized-config-patch.py",
            REPO_ROOT / "zabbix" / "userparameter_oxidized.conf",
            REPO_ROOT / "zabbix" / "template_oxidized.yaml",
        ]
        for path in targets:
            raw = path.read_bytes()
            self.assertNotIn(b"\r\n", raw, f"CRLF detected in {path}")


if __name__ == "__main__":
    unittest.main()
