#!/usr/bin/env python3
"""Unit tests for scripts/deploy/coolify_promote.py."""

import subprocess
import sys
import unittest
from pathlib import Path

from scripts.deploy.coolify_promote import (
    replace_service_images,
    services_are_healthy,
    validate_digest_image,
)

SAMPLE_COMPOSE = """services:
  evocrm_crm:
    image: ghcr.io/murilloimparavel/crcn-release-crm@sha256:037660aaf563cffd7c480591b5dcc2e2cc697014714d96869c36b119abb901f5
    environment:
      RAILS_ENV: production
  evocrm_crm_sidekiq:
    image: ghcr.io/murilloimparavel/crcn-release-crm@sha256:037660aaf563cffd7c480591b5dcc2e2cc697014714d96869c36b119abb901f5
  evocrm_frontend:
    image: ghcr.io/murilloimparavel/crcn-release-frontend@sha256:edb6e7b0f48220b1dc31b14e6c0241c958cec812a86766889a790ba6077cbe44
"""

NEW_IMAGE = "ghcr.io/murilloimparavel/evo-ai-crm-community@sha256:" + ("a" * 64)


class CoolifyPromoteTest(unittest.TestCase):
    def test_github_workflows_do_not_promote_to_coolify(self):
        repository_root = Path(__file__).resolve().parents[2]
        workflow_paths = list((repository_root / ".github/workflows").glob("*.y*ml"))
        self.assertTrue(workflow_paths)
        for workflow_path in workflow_paths:
            with self.subTest(workflow=workflow_path.name):
                workflow = workflow_path.read_text(encoding="utf-8")
                self.assertNotIn("coolify_promote.py", workflow)
                self.assertNotIn("COOLIFY_API_TOKEN", workflow)
                self.assertNotIn("COOLIFY_SERVICE_UUID", workflow)

    def test_direct_promotion_is_retired(self):
        result = subprocess.run([sys.executable, str(Path(__file__).with_name("coolify_promote.py"))],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Direct promotion retired", result.stderr)

    def test_rejects_mutable_tags(self):
        with self.assertRaises(ValueError):
            validate_digest_image("ghcr.io/murilloimparavel/evo-ai-crm-community:latest")

    def test_accepts_sha256_digest(self):
        validate_digest_image(NEW_IMAGE)

    def test_updates_only_target_services(self):
        updated_compose, updated = replace_service_images(
            SAMPLE_COMPOSE, ["evocrm_crm", "evocrm_crm_sidekiq"], NEW_IMAGE
        )
        self.assertEqual(updated, {"evocrm_crm", "evocrm_crm_sidekiq"})
        self.assertEqual(updated_compose.count(NEW_IMAGE), 2)
        self.assertIn(
            "ghcr.io/murilloimparavel/crcn-release-frontend@sha256:edb6e7b0f48220b1dc31b14e6c0241c958cec812a86766889a790ba6077cbe44",
            updated_compose,
        )

    def test_raises_when_target_service_missing(self):
        with self.assertRaises(ValueError):
            replace_service_images(SAMPLE_COMPOSE, ["evocrm_crm", "nonexistent"], NEW_IMAGE)

    def test_services_are_healthy_requires_all_targets_healthy(self):
        payload = {
            "applications": [
                {"name": "evocrm_crm", "status": "running:healthy"},
                {"name": "evocrm_crm_sidekiq", "status": "running:healthy"},
            ]
        }
        healthy, statuses = services_are_healthy(payload, ["evocrm_crm", "evocrm_crm_sidekiq"])
        self.assertTrue(healthy)
        self.assertEqual(statuses["evocrm_crm"], "running:healthy")

        payload["applications"][1]["status"] = "running:starting"
        healthy, _ = services_are_healthy(payload, ["evocrm_crm", "evocrm_crm_sidekiq"])
        self.assertFalse(healthy)


if __name__ == "__main__":
    unittest.main()
