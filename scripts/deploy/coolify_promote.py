#!/usr/bin/env python3
"""Offline Compose planning and read-only Coolify health checks.

Production changes belong to the aggregator's selective promotion workflow.
"""

from __future__ import annotations

import json
import re
import time
import urllib.error
import urllib.request
from typing import Iterable

DIGEST_RE = re.compile(r"^[^@\s]+@sha256:[0-9a-f]{64}$")


def validate_digest_image(image: str) -> None:
    if not DIGEST_RE.match(image):
        raise ValueError(
            f"Image must be pinned by sha256 digest (image@sha256:<64 hex>), got: {image!r}"
        )


def replace_service_images(
    compose_raw: str, target_services: Iterable[str], new_image: str
) -> tuple[str, set[str]]:
    """Replace `image:` only under the specified top-level Compose services."""
    validate_digest_image(new_image)
    targets = set(target_services)
    updated: set[str] = set()
    lines = compose_raw.splitlines(keepends=True)
    out: list[str] = []

    in_services = False
    current_service: str | None = None
    service_indent: int | None = None

    for line in lines:
        stripped = line.strip()
        indent = len(line) - len(line.lstrip(" "))

        if not stripped or stripped.startswith("#"):
            out.append(line)
            continue

        if indent == 0 and stripped == "services:":
            in_services = True
            current_service = None
            service_indent = None
            out.append(line)
            continue

        if indent == 0 and stripped.endswith(":") and stripped != "services:":
            in_services = False
            current_service = None
            service_indent = None
            out.append(line)
            continue

        if in_services:
            if service_indent is None and stripped.endswith(":"):
                service_indent = indent
            if service_indent is not None and indent == service_indent and stripped.endswith(":"):
                current_service = stripped[:-1].strip()
                out.append(line)
                continue

            if (
                current_service in targets
                and service_indent is not None
                and indent > service_indent
                and re.match(r"^image\s*:", stripped)
            ):
                newline = "\n" if line.endswith("\n") else ""
                out.append(f"{' ' * indent}image: {new_image}{newline}")
                updated.add(current_service)
                continue

        out.append(line)

    missing = targets - updated
    if missing:
        raise ValueError(f"Target services not found or missing image line: {sorted(missing)}")

    return "".join(out), updated


def fetch_service(base_url: str, token: str, service_uuid: str) -> dict:
    url = f"{base_url.rstrip('/')}/api/v1/services/{service_uuid}"
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    req = urllib.request.Request(url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def services_are_healthy(service_payload: dict, target_services: Iterable[str]) -> tuple[bool, dict[str, str]]:
    statuses = {
        app.get("name", ""): app.get("status", "unknown")
        for app in service_payload.get("applications", [])
        if isinstance(app, dict)
    }
    target_statuses = {name: statuses.get(name, "missing") for name in target_services}
    all_healthy = all(status == "running:healthy" for status in target_statuses.values())
    return all_healthy, target_statuses


def wait_for_coolify_health(
    base_url: str,
    token: str,
    service_uuid: str,
    target_services: Iterable[str],
    timeout_seconds: int = 300,
    required_consecutive: int = 3,
    interval: int = 10,
) -> bool:
    targets = list(target_services)
    deadline = time.monotonic() + timeout_seconds
    consecutive = 0
    while time.monotonic() < deadline:
        try:
            service = fetch_service(base_url, token, service_uuid)
            healthy, statuses = services_are_healthy(service, targets)
            if healthy:
                consecutive += 1
                print(f"[health] {statuses} ({consecutive}/{required_consecutive})")
                if consecutive >= required_consecutive:
                    return True
            else:
                consecutive = 0
                print(f"[health] waiting: {statuses}")
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            consecutive = 0
            print(f"[health] Coolify API probe failed: {exc}")
        time.sleep(interval)
    return False


if __name__ == "__main__":
    raise SystemExit("Direct promotion retired. Use the aggregator staging and selective release workflow.")
