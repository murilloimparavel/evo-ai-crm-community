#!/usr/bin/env python3
"""Promote a digest-pinned CRM image to a Coolify Service Compose with automatic rollback.

Only updates the `image:` line for the requested Compose services (default:
evocrm_crm and evocrm_crm_sidekiq), preserving all other services, env vars,
volumes, and labels untouched. Refuses mutable tags (requires @sha256:...).
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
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


def coolify_request(
    base_url: str, token: str, method: str, path: str, payload: dict | None = None
) -> dict:
    url = f"{base_url.rstrip('/')}/api/v1{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=30) as resp:
        body = resp.read().decode("utf-8")
        return json.loads(body) if body else {}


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
            service = coolify_request(base_url, token, "GET", f"/services/{service_uuid}")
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


def patch_and_restart(base_url: str, token: str, service_uuid: str, compose_raw: str) -> None:
    encoded = base64.b64encode(compose_raw.encode("utf-8")).decode("ascii")
    coolify_request(
        base_url,
        token,
        "PATCH",
        f"/services/{service_uuid}",
        {"docker_compose_raw": encoded},
    )
    coolify_request(base_url, token, "POST", f"/services/{service_uuid}/restart")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Promote CRM digest image to Coolify Service")
    parser.add_argument("--image", required=True, help="Digest-pinned image (image@sha256:...)")
    parser.add_argument(
        "--services",
        default="evocrm_crm,evocrm_crm_sidekiq",
        help="Comma-separated compose service names to update",
    )
    parser.add_argument("--base-url", default=os.environ.get("COOLIFY_BASE_URL", ""))
    parser.add_argument("--service-uuid", default=os.environ.get("COOLIFY_SERVICE_UUID", ""))
    parser.add_argument("--health-url", default=os.environ.get("COOLIFY_CRM_HEALTH_URL", ""))
    parser.add_argument("--timeout", type=int, default=240)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)

    token = os.environ.get("COOLIFY_API_TOKEN", "")
    if not args.base_url or not args.service_uuid or not token:
        print("Missing COOLIFY_BASE_URL, COOLIFY_SERVICE_UUID, or COOLIFY_API_TOKEN", file=sys.stderr)
        return 2

    validate_digest_image(args.image)
    targets = [s.strip() for s in args.services.split(",") if s.strip()]

    service = coolify_request(args.base_url, token, "GET", f"/services/{args.service_uuid}")
    previous_compose = service.get("docker_compose_raw", "")
    if not previous_compose:
        print("Coolify service returned empty docker_compose_raw", file=sys.stderr)
        return 1

    new_compose, updated = replace_service_images(previous_compose, targets, args.image)
    print(f"Prepared compose update for services={sorted(updated)} image={args.image}")

    if args.dry_run:
        print("Dry run enabled; skipping Coolify PATCH and restart.")
        return 0

    patch_and_restart(args.base_url, token, args.service_uuid, new_compose)
    print("Coolify PATCH and restart triggered; waiting for target services to report running:healthy...")

    # Give Coolify/Docker a brief grace period to pull image and start recreating containers.
    time.sleep(20)
    if not wait_for_coolify_health(
        args.base_url, token, args.service_uuid, targets, timeout_seconds=args.timeout
    ):
        print("Healthcheck failed! Rolling back to previous docker_compose_raw...", file=sys.stderr)
        patch_and_restart(args.base_url, token, args.service_uuid, previous_compose)
        print("Rollback triggered.", file=sys.stderr)
        return 1

    print("Promotion succeeded.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
