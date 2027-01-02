#!/usr/bin/env python3
"""Regression tests for voice-sidecar Basalt model resolution."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "voice"))

import server


class FakeResponse:
    def __init__(self, payload):
        self.payload = payload

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def read(self):
        return json.dumps(self.payload).encode("utf-8")


class ModelResolutionTests(unittest.TestCase):
    ACTIVE = "models/Agent-Venus-35B-A3B.basalt"
    ALIAS = "Agent-Venus-35BA3B"
    QWEN_PATH = "models/Qwen4-35B-A3B-abliterated-NVFP4.basalt"
    QWEN_ALIAS = "Qwen4-35B-A3B"

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.state_file = Path(self.temp.name) / "state.json"
        self.config_file = Path(self.temp.name) / "basalt_config.json"

    def resolve(self, state, config, ids):
        self.state_file.write_text(json.dumps(state), encoding="utf-8")
        if config is None:
            self.config_file.unlink(missing_ok=True)
        else:
            self.config_file.write_text(json.dumps(config), encoding="utf-8")

        calls = []

        def opener(url, timeout=None):
            calls.append((url, timeout))
            self.assertEqual(url, server.ENGINE + "/v1/models")
            self.assertEqual(timeout, 3)
            return FakeResponse({"data": [{"id": model_id} for model_id in ids]})

        with mock.patch.object(server, "STATE_FILE", str(self.state_file)), \
                mock.patch.object(server, "CONFIG_FILE", str(self.config_file)), \
                mock.patch.object(server, "ENGINE_MODEL_CACHE",
                                  {"at": 0.0, "model": None, "ids": []}), \
                mock.patch.object(server.urllib.request, "urlopen", opener):
            return server.engine_model()

    def config(self):
        return {"models": [
            {"model": self.ACTIVE, "alias": self.ALIAS},
            {"model": self.QWEN_PATH, "alias": self.QWEN_ALIAS},
        ]}

    def test_active_entry_resolves_to_configured_alias(self):
        picked = self.resolve(
            {"lastActiveModel": self.ACTIVE, "basaltAliasHolder": self.QWEN_PATH},
            self.config(), [self.ALIAS, self.QWEN_ALIAS])
        self.assertEqual(picked, self.ALIAS)

    def test_alias_holder_resolves_through_same_config_mapping(self):
        picked = self.resolve(
            {"lastActiveModel": "", "basaltAliasHolder": self.QWEN_PATH},
            self.config(), [self.ALIAS, self.QWEN_ALIAS])
        self.assertEqual(picked, self.QWEN_ALIAS)

    def test_stale_active_hint_still_falls_back_to_qwen(self):
        picked = self.resolve(
            {"lastActiveModel": "models/Retired.basalt", "basaltAliasHolder": ""},
            {"models": []}, [self.QWEN_ALIAS, "FirstOtherModel"])
        self.assertEqual(picked, self.QWEN_ALIAS)

    def test_no_qwen_id_uses_first_advertised_model(self):
        picked = self.resolve(
            {"lastActiveModel": "models/Retired.basalt", "basaltAliasHolder": ""},
            None, ["FirstOtherModel", "SecondOtherModel"])
        self.assertEqual(picked, "FirstOtherModel")

    def test_basename_hint_remains_available_without_config(self):
        picked = self.resolve(
            {"lastActiveModel": self.ACTIVE, "basaltAliasHolder": ""},
            None, [self.ALIAS])
        self.assertEqual(picked, self.ALIAS)


if __name__ == "__main__":
    unittest.main(verbosity=2)
