#!/usr/bin/env python3
"""Query App Store Connect API v1 for Breaker TestFlight crashes, feedback, and diagnostics.

Matches the authentication discovery used by `scripts/set-testflight-compliance.py`
with zero hardcoded Apple Team IDs, API Key IDs, Issuer IDs, or numeric App IDs.

Authentication & app discovery:
  ASC_ISSUER_ID   App Store Connect Issuer ID (or saved in `~/.appstoreconnect/issuer_id`)
  ASC_KEY_ID      App Store Connect API Key ID (auto-discovered if exactly one
                  `~/.appstoreconnect/private_keys/AuthKey_*.p8` file exists)
  ASC_KEY_PATH    Path to AuthKey_<ASC_KEY_ID>.p8
                  (defaults to `~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8`)
  ASC_APP_ID      App Store Connect numeric App ID (optional; skips bundle ID lookup)
  APP_IDENTIFIER  App bundle identifier (or `--bundle-id`; falls back to
                  `BREAKER_BUNDLE_IDENTIFIER` / `PRODUCT_BUNDLE_IDENTIFIER` in `Breaker.xcodeproj/project.pbxproj`)

Usage:
  python3 scripts/check-testflight-crashes.py
  python3 scripts/check-testflight-crashes.py --fail-on-crashes
  python3 scripts/check-testflight-crashes.py --builds 10 --diagnostic-builds 3 --json
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

API_BASE = "https://api.appstoreconnect.apple.com"
DEFAULT_ISSUER_ID_PATH = Path.home() / ".appstoreconnect" / "issuer_id"
DEFAULT_PRIVATE_KEYS_DIR = Path.home() / ".appstoreconnect" / "private_keys"
REPO_ROOT = Path(__file__).resolve().parent.parent
PBXPROJ_PATH = REPO_ROOT / "Breaker.xcodeproj" / "project.pbxproj"


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def der_ecdsa_to_raw_rs(der: bytes, size: int = 32) -> bytes:
    """Convert ASN.1 DER-encoded ECDSA signature to raw 64-byte R||S for ES256 JWT."""
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError("Invalid DER signature header")
    idx = 2
    if der[1] & 0x80:
        idx += der[1] & 0x7F
    if der[idx] != 0x02:
        raise ValueError("Invalid DER integer tag for R")
    r_len = der[idx + 1]
    r_start = idx + 2
    r_bytes = der[r_start : r_start + r_len]

    idx = r_start + r_len
    if der[idx] != 0x02:
        raise ValueError("Invalid DER integer tag for S")
    s_len = der[idx + 1]
    s_start = idx + 2
    s_bytes = der[s_start : s_start + s_len]

    r_int = int.from_bytes(r_bytes, "big")
    s_int = int.from_bytes(s_bytes, "big")
    return r_int.to_bytes(size, "big") + s_int.to_bytes(size, "big")


def make_jwt(issuer_id: str, key_id: str, key_path: Path) -> str:
    now = int(time.time())
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    payload = {
        "iss": issuer_id,
        "iat": now,
        "exp": now + 15 * 60,
        "aud": "appstoreconnect-v1",
    }
    signing_input = (
        f"{b64url(json.dumps(header, separators=(',', ':')).encode())}."
        f"{b64url(json.dumps(payload, separators=(',', ':')).encode())}"
    )
    proc = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_path)],
        input=signing_input.encode("ascii"),
        capture_output=True,
        check=True,
    )
    signature = der_ecdsa_to_raw_rs(proc.stdout, size=32)
    return f"{signing_input}.{b64url(signature)}"


class ASCAPIError(RuntimeError):
    def __init__(self, status: int, method: str, path: str, detail: str) -> None:
        self.status = status
        self.method = method
        self.path = path
        self.detail = detail
        super().__init__(f"ASC API {method} {path} failed ({status}): {detail}")


def api_request(token: str, method: str, path: str) -> dict[str, Any]:
    url = path if path.startswith("http") else f"{API_BASE}{path}"
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
    }
    req = urllib.request.Request(url, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read()
            return json.loads(raw.decode("utf-8")) if raw else {}
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise ASCAPIError(exc.code, method, path, detail) from exc


def discover_credentials() -> tuple[str, str, Path]:
    issuer_id = os.environ.get("ASC_ISSUER_ID", "").strip()
    if not issuer_id and DEFAULT_ISSUER_ID_PATH.is_file():
        issuer_id = DEFAULT_ISSUER_ID_PATH.read_text(encoding="utf-8").strip()
    if not issuer_id:
        raise ValueError(
            f"Set ASC_ISSUER_ID or save it to {DEFAULT_ISSUER_ID_PATH} "
            "(from App Store Connect -> Users and Access -> Integrations -> App Store Connect API)."
        )

    key_id = os.environ.get("ASC_KEY_ID", "").strip()
    raw_key_path = os.environ.get("ASC_KEY_PATH", "").strip()

    if not key_id:
        if raw_key_path:
            match = re.search(r"AuthKey_([A-Za-z0-9]+)\.p8$", Path(raw_key_path).name)
            if match:
                key_id = match.group(1)
        elif DEFAULT_PRIVATE_KEYS_DIR.is_dir():
            candidates = sorted(DEFAULT_PRIVATE_KEYS_DIR.glob("AuthKey_*.p8"))
            if len(candidates) == 1:
                match = re.match(r"^AuthKey_([A-Za-z0-9]+)\.p8$", candidates[0].name)
                if match:
                    key_id = match.group(1)
                    raw_key_path = str(candidates[0])
            elif len(candidates) > 1:
                raise ValueError(
                    f"Multiple AuthKey_*.p8 files found in {DEFAULT_PRIVATE_KEYS_DIR}; "
                    "set ASC_KEY_ID (and optionally ASC_KEY_PATH) to choose one."
                )

    if not key_id:
        raise ValueError(
            "Set ASC_KEY_ID to your App Store Connect API Key ID "
            f"(or place a single AuthKey_<KEY_ID>.p8 in {DEFAULT_PRIVATE_KEYS_DIR})."
        )

    key_path = Path(
        raw_key_path or str(DEFAULT_PRIVATE_KEYS_DIR / f"AuthKey_{key_id}.p8")
    ).expanduser()
    if not key_path.is_file():
        raise ValueError(
            f"API private key not found at {key_path} (override with ASC_KEY_PATH)."
        )

    return issuer_id, key_id, key_path


def infer_bundle_id_from_project() -> str:
    if not PBXPROJ_PATH.is_file():
        return ""
    text = PBXPROJ_PATH.read_text(encoding="utf-8", errors="replace")
    match = re.search(r"BREAKER_BUNDLE_IDENTIFIER\s*=\s*\"?([A-Za-z0-9.-]+)\"?;", text)
    if match:
        return match.group(1)
    for m in re.finditer(r"PRODUCT_BUNDLE_IDENTIFIER\s*=\s*\"?([A-Za-z0-9.-]+)\"?;", text):
        candidate = m.group(1)
        if not candidate.endswith(".widgets"):
            return candidate
    return ""


def find_app(token: str, bundle_id: str) -> dict[str, Any]:
    q = urllib.parse.urlencode({"filter[bundleId]": bundle_id})
    resp = api_request(token, "GET", f"/v1/apps?{q}")
    apps = resp.get("data", [])
    if not apps:
        raise RuntimeError(f"No app found in App Store Connect for bundle ID '{bundle_id}'")
    return apps[0]


def parse_crash_log_summary(crash_log_text: str, max_frames: int = 10) -> dict[str, Any]:
    """Extract high-signal exception, termination, and crashed-thread frames from an Apple crash log."""
    summary: dict[str, Any] = {
        "incident_id": None,
        "exception_type": None,
        "exception_codes": None,
        "termination_reason": None,
        "triggered_by_thread": None,
        "top_frames": [],
    }
    if not crash_log_text:
        return summary

    lines = crash_log_text.splitlines()
    for line in lines[:120]:
        if line.startswith("Incident Identifier:"):
            summary["incident_id"] = line.split(":", 1)[1].strip()
        elif line.startswith("Exception Type:"):
            summary["exception_type"] = line.split(":", 1)[1].strip()
        elif line.startswith("Exception Codes:"):
            summary["exception_codes"] = line.split(":", 1)[1].strip()
        elif line.startswith("Termination Reason:"):
            summary["termination_reason"] = line.split(":", 1)[1].strip()
        elif line.startswith("Triggered by Thread:"):
            summary["triggered_by_thread"] = line.split(":", 1)[1].strip()

    # Locate "Last Exception Backtrace:" or "Thread N Crashed:" block
    crashed_header = None
    if summary["triggered_by_thread"] is not None:
        crashed_header = f"Thread {summary['triggered_by_thread']} Crashed"

    capture_sections = ["Last Exception Backtrace:"]
    if crashed_header:
        capture_sections.append(crashed_header)

    frames: list[str] = []
    for target in capture_sections:
        in_section = False
        for line in lines:
            if not in_section:
                if line.startswith(target):
                    in_section = True
                continue
            stripped = line.strip()
            if not stripped:
                break
            if re.match(r"^\d+\s+", stripped):
                frames.append(stripped)
                if len(frames) >= max_frames:
                    break
        if frames:
            break

    summary["top_frames"] = frames
    return summary


def version_sort_key(build: dict[str, Any]) -> tuple[int, str]:
    attrs = build.get("attributes", {})
    ver = str(attrs.get("version", ""))
    num = int(ver) if ver.isdigit() else -1
    return (num, str(attrs.get("uploadedDate", "")))


def build_report(
    token: str,
    app_id: str,
    app_name: str,
    bundle_id: str,
    builds_limit: int,
    diagnostic_builds_limit: int,
) -> dict[str, Any]:
    # 1. Recent builds
    q_builds = urllib.parse.urlencode(
        {"filter[app]": app_id, "sort": "-version", "limit": str(builds_limit)}
    )
    builds_resp = api_request(token, "GET", f"/v1/builds?{q_builds}")
    raw_builds = builds_resp.get("data", [])
    # Keep numeric ordering so e.g. build 61 appears ahead of build 9 even under lexical sort.
    builds = sorted(raw_builds, key=version_sort_key, reverse=True)

    recent_builds: list[dict[str, Any]] = []
    for b in builds:
        attrs = b.get("attributes", {})
        recent_builds.append(
            {
                "id": b.get("id"),
                "version": attrs.get("version"),
                "processingState": attrs.get("processingState"),
                "uploadedDate": attrs.get("uploadedDate"),
                "usesNonExemptEncryption": attrs.get("usesNonExemptEncryption"),
                "expired": attrs.get("expired"),
            }
        )

    # 2. Beta feedback crash submissions (+ crashLog summary)
    crash_items: list[dict[str, Any]] = []
    crash_endpoint_note: str | None = None
    try:
        q_crashes = urllib.parse.urlencode({"limit": "50", "include": "build,tester"})
        crashes_resp = api_request(
            token, "GET", f"/v1/apps/{app_id}/betaFeedbackCrashSubmissions?{q_crashes}"
        )
        included_by_key: dict[tuple[str, str], dict[str, Any]] = {}
        for inc in crashes_resp.get("included", []):
            inc_type = inc.get("type")
            inc_id = inc.get("id")
            if inc_type and inc_id:
                included_by_key[(inc_type, inc_id)] = inc

        for sub in crashes_resp.get("data", []):
            sub_id = sub.get("id", "")
            attrs = sub.get("attributes", {})
            rels = sub.get("relationships", {})

            build_ref = (rels.get("build") or {}).get("data") or {}
            build_inc = included_by_key.get(("builds", build_ref.get("id", "")), {})
            build_ver = build_inc.get("attributes", {}).get("version") or attrs.get("buildBundleId")

            crash_log_summary: dict[str, Any] = {}
            try:
                log_resp = api_request(
                    token, "GET", f"/v1/betaFeedbackCrashSubmissions/{sub_id}/crashLog"
                )
                log_text = (log_resp.get("data") or {}).get("attributes", {}).get("logText", "")
                crash_log_summary = parse_crash_log_summary(log_text)
            except ASCAPIError as exc:
                crash_log_summary = {"error": f"HTTP {exc.status} fetching crashLog"}

            crash_items.append(
                {
                    "id": sub_id,
                    "createdDate": attrs.get("createdDate"),
                    "buildVersion": build_ver,
                    "osVersion": attrs.get("osVersion"),
                    "deviceModel": attrs.get("deviceModel"),
                    "connectionType": attrs.get("connectionType"),
                    "appUptimeInMilliseconds": attrs.get("appUptimeInMilliseconds"),
                    "comment": attrs.get("comment"),
                    "crashLog": crash_log_summary,
                }
            )
    except ASCAPIError as exc:
        crash_endpoint_note = f"HTTP {exc.status} querying betaFeedbackCrashSubmissions"

    # 3. Beta feedback screenshot submissions
    screenshot_items: list[dict[str, Any]] = []
    screenshot_endpoint_note: str | None = None
    try:
        q_screens = urllib.parse.urlencode({"limit": "50"})
        screens_resp = api_request(
            token, "GET", f"/v1/apps/{app_id}/betaFeedbackScreenshotSubmissions?{q_screens}"
        )
        for sub in screens_resp.get("data", []):
            attrs = sub.get("attributes", {})
            screenshot_items.append(
                {
                    "id": sub.get("id"),
                    "createdDate": attrs.get("createdDate"),
                    "osVersion": attrs.get("osVersion"),
                    "deviceModel": attrs.get("deviceModel"),
                    "comment": attrs.get("comment"),
                }
            )
    except ASCAPIError as exc:
        screenshot_endpoint_note = f"HTTP {exc.status} querying betaFeedbackScreenshotSubmissions"

    # 4. Diagnostic signatures for the latest N builds
    diagnostics: list[dict[str, Any]] = []
    total_diagnostic_signatures = 0
    for b in recent_builds[:diagnostic_builds_limit]:
        b_id = b["id"]
        b_ver = b["version"]
        entry: dict[str, Any] = {
            "buildVersion": b_ver,
            "signatures": [],
            "note": None,
        }
        try:
            diag_resp = api_request(
                token, "GET", f"/v1/builds/{b_id}/diagnosticSignatures?limit=50"
            )
            sigs = []
            for sig in diag_resp.get("data", []):
                s_attrs = sig.get("attributes", {})
                sigs.append(
                    {
                        "id": sig.get("id"),
                        "diagnosticType": s_attrs.get("diagnosticType"),
                        "signature": s_attrs.get("signature"),
                        "weight": s_attrs.get("weight"),
                    }
                )
            entry["signatures"] = sigs
            total_diagnostic_signatures += len(sigs)
        except ASCAPIError as exc:
            if exc.status == 404:
                entry["note"] = "no diagnostic signatures (404)"
            else:
                entry["note"] = f"HTTP {exc.status}"
        diagnostics.append(entry)

    return {
        "appName": app_name,
        "bundleId": bundle_id,
        "recentBuilds": recent_builds,
        "crashSubmissions": crash_items,
        "crashEndpointNote": crash_endpoint_note,
        "screenshotSubmissions": screenshot_items,
        "screenshotEndpointNote": screenshot_endpoint_note,
        "diagnosticSignatures": diagnostics,
        "totalCrashSubmissions": len(crash_items),
        "totalScreenshotSubmissions": len(screenshot_items),
        "totalDiagnosticSignatures": total_diagnostic_signatures,
    }


def print_triage_report(report: dict[str, Any]) -> None:
    print(f"=== TestFlight Crash & Feedback Triage: {report['appName']} ({report['bundleId']}) ===")
    print()

    print(f"1. Recent Builds ({len(report['recentBuilds'])}):")
    if not report["recentBuilds"]:
        print("   (none)")
    for b in report["recentBuilds"]:
        enc = b.get("usesNonExemptEncryption")
        enc_str = "exempt" if enc is False else ("non-exempt" if enc is True else "unset")
        print(
            f"   - Build {b.get('version')} | state={b.get('processingState')} | "
            f"encryption={enc_str} | uploaded={b.get('uploadedDate')}"
        )
    print()

    print(f"2. Beta Feedback Crash Submissions ({report['totalCrashSubmissions']}):")
    if report["crashEndpointNote"]:
        print(f"   [warning] {report['crashEndpointNote']}")
    elif not report["crashSubmissions"]:
        print("   None.")
    else:
        for idx, c in enumerate(report["crashSubmissions"], 1):
            print(
                f"   [{idx}] Build {c.get('buildVersion') or '?'} | {c.get('createdDate')} | "
                f"{c.get('deviceModel')} / OS {c.get('osVersion')} | {c.get('connectionType') or '?'}"
            )
            if c.get("comment"):
                print(f"       Comment: {c['comment']!r}")
            cl = c.get("crashLog") or {}
            if cl.get("error"):
                print(f"       Crash log: {cl['error']}")
            else:
                if cl.get("incident_id"):
                    print(f"       Incident: {cl['incident_id']}")
                if cl.get("exception_type") or cl.get("termination_reason"):
                    print(
                        f"       Exception: {cl.get('exception_type') or '?'} | "
                        f"Termination: {cl.get('termination_reason') or '?'}"
                    )
                frames = cl.get("top_frames") or []
                if frames:
                    print("       Top frames:")
                    for frame in frames[:8]:
                        print(f"         {frame}")
    print()

    print(f"3. Beta Feedback Screenshot Submissions ({report['totalScreenshotSubmissions']}):")
    if report["screenshotEndpointNote"]:
        print(f"   [warning] {report['screenshotEndpointNote']}")
    elif not report["screenshotSubmissions"]:
        print("   None.")
    else:
        for idx, s in enumerate(report["screenshotSubmissions"], 1):
            print(
                f"   [{idx}] {s.get('createdDate')} | {s.get('deviceModel')} / OS {s.get('osVersion')} | "
                f"comment={s.get('comment')!r}"
            )
    print()

    print(
        f"4. Diagnostic Signatures (latest {len(report['diagnosticSignatures'])} builds, "
        f"total={report['totalDiagnosticSignatures']}):"
    )
    for d in report["diagnosticSignatures"]:
        sigs = d["signatures"]
        if sigs:
            print(f"   - Build {d['buildVersion']}: {len(sigs)} signature(s)")
            for sig in sigs:
                print(
                    f"       [{sig.get('diagnosticType')}] weight={sig.get('weight')} "
                    f"{sig.get('signature')}"
                )
        else:
            note = f" ({d['note']})" if d.get("note") else ""
            print(f"   - Build {d['buildVersion']}: 0 signatures{note}")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Check TestFlight crash submissions, screenshot feedback, and diagnostic signatures."
    )
    parser.add_argument(
        "--bundle-id",
        help="App bundle identifier (defaults to APP_IDENTIFIER or Breaker.xcodeproj)",
    )
    parser.add_argument(
        "--app-id",
        help="App Store Connect numeric App ID (defaults to ASC_APP_ID env var)",
    )
    parser.add_argument(
        "--builds",
        type=int,
        default=10,
        help="Number of recent builds to list (default: 10)",
    )
    parser.add_argument(
        "--diagnostic-builds",
        type=int,
        default=3,
        help="Number of latest builds to query for diagnosticSignatures (default: 3)",
    )
    parser.add_argument(
        "--fail-on-crashes",
        action="store_true",
        help="Exit with code 1 if any crash submission or diagnostic signature is present",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON instead of the formatted triage report",
    )
    args = parser.parse_args()

    try:
        issuer_id, key_id, key_path = discover_credentials()
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2

    app_id = (args.app_id or os.environ.get("ASC_APP_ID", "")).strip()
    bundle_id = (
        args.bundle_id
        or os.environ.get("APP_IDENTIFIER", "").strip()
        or infer_bundle_id_from_project()
    )
    if not app_id and not bundle_id:
        print(
            "Error: set APP_IDENTIFIER or ASC_APP_ID in the environment, or pass --bundle-id / --app-id.",
            file=sys.stderr,
        )
        return 2

    token = make_jwt(issuer_id, key_id, key_path)
    app_name = "Breaker"
    if not app_id:
        app = find_app(token, bundle_id)
        app_id = app["id"]
        app_name = app.get("attributes", {}).get("name") or app_name

    report = build_report(
        token=token,
        app_id=app_id,
        app_name=app_name,
        bundle_id=bundle_id or "<by-app-id>",
        builds_limit=max(1, args.builds),
        diagnostic_builds_limit=max(1, args.diagnostic_builds),
    )

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print_triage_report(report)

    has_crashes = (
        report["totalCrashSubmissions"] > 0 or report["totalDiagnosticSignatures"] > 0
    )
    if args.fail_on_crashes and has_crashes:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
