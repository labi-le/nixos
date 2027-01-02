import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import routes
from config import MAX_TEXT


class Registry(unittest.TestCase):
    def test_terminal_route_is_indexed(self):
        rows = [row for row in routes.parse_registry()["rows"] if any(entry["path"] == "modules/terminal.nix" for entry in row["paths"])]
        self.assertTrue(rows)

    def test_every_route_has_a_path_and_hosts(self):
        for row in routes.parse_registry()["rows"]:
            self.assertTrue(row["paths"], row["task"])
            self.assertTrue(row["hosts"], row["task"])

    def test_swap_route_is_scoped_to_server(self):
        rows = [
            row
            for row in routes.parse_registry()["rows"]
            if any(entry["path"] == "modules/swap.nix" for entry in row["paths"])
        ]
        self.assertIn("server", rows[0]["hosts"])

    def test_note_anchors_resolve(self):
        known = routes.doc_targets()
        for row in routes.parse_registry()["rows"]:
            if row["doc"].startswith("docs/routes-notes.md#"):
                self.assertIn(row["doc"], known, row["task"])

    def test_host_scope_matches_imports(self):
        self.assertEqual(routes.host_drift(routes.parse_registry()["rows"]), [])

    def test_host_closures_follow_unquoted_imports(self):
        closures = routes.host_closures()
        self.assertIn("modules/monitoring/pr-review.nix", closures["server"])
        self.assertNotIn("modules/monitoring/pr-review.nix", closures["pc"])

    def test_host_scope_drift_detects_wrong_hosts(self):
        rows = [
            {
                "task": "wrong scope",
                "steps": [],
                "hosts": ["pc"],
                "paths": [{"path": "modules/monitoring/pr-review.nix"}],
            }
        ]
        drift = routes.host_drift(rows)
        self.assertEqual(len(drift), 1)
        self.assertEqual(drift[0]["imported_by"], ["server"])

    def test_placeholder_routes_do_not_cover_new_modules(self):
        routed = {"modules/<name>.nix", "modules/omp/default.nix"}
        self.assertEqual(routes.coverage_patterns(routed), [])

    def test_root_flake_does_not_cover_subdirectories(self):
        routed = {"flake.nix"}
        self.assertFalse(routes.covered_by_directory("modules/new.nix", routed))
        self.assertTrue(routes.covered_by_directory("modules/omp/new.nix", routed | {"modules/omp/default.nix"}))


class Tokenizing(unittest.TestCase):
    def test_cyrillic_query_maps_to_english_term(self):
        self.assertIn("terminal", routes.tokenize("настроить терминал"))

    def test_cyrillic_swap_maps(self):
        self.assertIn("swap", routes.tokenize("свап"))


class RoutingQueries(unittest.TestCase):
    def best(self, query, host=None):
        text, _ = routes.tool_route({"query": query, "host": host, "limit": 1}, "test", "test")
        return json.loads(text)

    def test_russian_terminal_query_is_confident(self):
        data = self.best("настроить терминал")
        self.assertTrue(data["confident"])
        self.assertEqual(data["matches"][0]["paths"][0]["path"], "modules/terminal.nix")

    def test_swap_on_server_prefers_swap_module(self):
        data = self.best("swap", "server")
        self.assertEqual(data["matches"][0]["paths"][0]["path"], "modules/swap.nix")

    def test_unknown_query_is_not_confident(self):
        data = self.best("zzzz")
        self.assertFalse(data["confident"])
        self.assertEqual(data["matches"], [])

    def test_knowledge_moved_to_notes_is_still_found(self):
        data = self.best("sqlite_busy")
        self.assertEqual(data["matches"][0]["paths"][0]["path"], "modules/grafana.nix")
        self.assertFalse(data["confident"])
        self.assertIn("caveat", data)

    def test_strong_task_match_has_no_caveat(self):
        data = self.best("terminal")
        self.assertTrue(data["confident"])
        self.assertNotIn("caveat", data)

    def test_reverse_lookup_finds_terminal(self):
        text, _ = routes.tool_route_file({"path": "modules/terminal.nix"}, "test", "test")
        data = json.loads(text)
        self.assertTrue(data["routed"])

    def test_reverse_lookup_finds_skill_cleanup(self):
        for path in ("modules/omp/settings/skills.nix", "modules/omp/skills-prune.sh"):
            text, _ = routes.tool_route_file({"path": path}, "test", "test")
            self.assertTrue(json.loads(text)["routed"], path)

    def test_route_and_audit_payloads_stay_valid_json(self):
        text, _ = routes.tool_route({"query": "model", "limit": 25}, "test", "test")
        self.assertLessEqual(len(text), MAX_TEXT)
        data = json.loads(text)
        self.assertNotIn("registry_warning", data)
        text, _ = routes.tool_routes_audit({"group": "System Modules"}, "test", "test")
        self.assertLessEqual(len(text), MAX_TEXT)
        data = json.loads(text)
        self.assertFalse(data["needs_update"])
        for key in ("dead_paths", "duplicate_paths", "missing_docs", "unrouted_nix_files", "host_scope_drift"):
            self.assertEqual(data[key], [], key)


class RegistryWarnings(unittest.TestCase):
    def test_warning_lists_issues(self):
        warning = routes.registry_warning({"dead_paths": [{"task": "x"}], "unrouted_nix_files": []})
        self.assertTrue(warning["needs_update"])
        self.assertEqual(warning["issues"], {"dead_paths": 1})

    def test_warning_absent_when_clean(self):
        self.assertIsNone(routes.registry_warning({"dead_paths": [], "unrouted_nix_files": []}))


if __name__ == "__main__":
    unittest.main(verbosity=2)
