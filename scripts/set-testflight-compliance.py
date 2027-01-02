#!/usr/bin/env python3
"""Automate App Store Connect TestFlight export compliance for Breaker.

By default, clears TestFlight export compliance by setting
`usesNonExemptEncryption = false` on the target (or latest) build, matching
`App/Info.plist` (`ITSAppUsesNonExemptEncryption = false`).

Pass `--non-exempt-option2` if you instead need to attach an Option 2
("Standard encryption algorithms") + France=NO declaration.

Required environment variables:
  APP_IDENTIFIER  Bundle identifier (or pass `--bundle-id`)
  ASC_KEY_ID      App Store Connect API Key ID
  ASC_ISSUER_ID   App Store Connect Issuer ID (or saved in `~/.appstoreconnect/issuer_id`)

Optional environment variables:
  ASC_APP_ID      App Store Connect numeric App ID (skips bundle ID lookup if set)
  ASC_KEY_PATH    Path to AuthKey_<ASC_KEY_ID>.p8
                  (defaults to `~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8`)

Usage:
  APP_IDENTIFIER=com.example.breaker ASC_KEY_ID=... ASC_ISSUER_ID=... \\
    python3 scripts/set-testflight-compliance.py [--build 40] [--non-exempt-option2]
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API_BASE = "https://api.appstoreconnect.apple.com"
DEFAULT_ISSUER_ID_PATH = Path.home() / ".appstoreconnect" / "issuer_id"
DEFAULT_APP_DESCRIPTION = (
    "Self-custodial Bitcoin wallet using standard cryptographic algorithms "
    "(AES-256-GCM, SHA-256, secp256k1, and TLS) in addition to Apple OS encryption."
)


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
    signing_input = f"{b64url(json.dumps(header, separators=(',', ':')).encode())}.{b64url(json.dumps(payload, separators=(',', ':')).encode())}"
    proc = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_path)],
        input=signing_input.encode("ascii"),
        capture_output=True,
        check=True,
    )
    signature = der_ecdsa_to_raw_rs(proc.stdout, size=32)
    return f"{signing_input}.{b64url(signature)}"


def api_request(token: str, method: str, path: str, body: dict | None = None) -> dict:
    url = path if path.startswith("http") else f"{API_BASE}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read()
            return json.loads(raw.decode("utf-8")) if raw else {}
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"ASC API {method} {path} failed ({exc.code}): {detail}") from exc


def find_app(token: str, bundle_id: str) -> dict:
    q = urllib.parse.urlencode({"filter[bundleId]": bundle_id})
    resp = api_request(token, "GET", f"/v1/apps?{q}")
    apps = resp.get("data", [])
    if not apps:
        raise RuntimeError(f"No app found in App Store Connect for bundle ID '{bundle_id}'")
    return apps[0]


def get_or_create_option2_no_france_declaration(token: str, app_id: str) -> dict:
    resp = api_request(token, "GET", f"/v1/apps/{app_id}/appEncryptionDeclarations?limit=50")
    for decl in resp.get("data", []):
        attrs = decl.get("attributes", {})
        if (
            attrs.get("containsThirdPartyCryptography") is True
            and attrs.get("containsProprietaryCryptography") is False
            and attrs.get("availableOnFrenchStore") is False
            and attrs.get("appEncryptionDeclarationState") in {"APPROVED", "IN_REVIEW", None}
        ):
            return decl

    payload = {
        "data": {
            "type": "appEncryptionDeclarations",
            "attributes": {
                "appDescription": DEFAULT_APP_DESCRIPTION,
                "containsProprietaryCryptography": False,
                "containsThirdPartyCryptography": True,
                "availableOnFrenchStore": False,
            },
            "relationships": {
                "app": {
                    "data": {
                        "type": "apps",
                        "id": app_id,
                    }
                }
            },
        }
    }
    created = api_request(token, "POST", "/v1/appEncryptionDeclarations", payload)
    return created["data"]


def find_build(
    token: str,
    app_id: str,
    build_version: str | None,
    wait_seconds: int,
    platform: str | None = None,
) -> dict:
    deadline = time.time() + wait_seconds
    while True:
        params = {"filter[app]": app_id, "sort": "-uploadedDate", "limit": "20"}
        if build_version:
            params["filter[version]"] = build_version
        if platform:
            params["filter[preReleaseVersion.platform]"] = platform
        q = urllib.parse.urlencode(params)
        resp = api_request(token, "GET", f"/v1/builds?{q}")
        builds = resp.get("data", [])
        if builds:
            build = builds[0]
            state = build.get("attributes", {}).get("processingState")
            ver = build.get("attributes", {}).get("version")
            if state == "VALID":
                return build
            if state in {"INVALID", "FAILED"}:
                raise RuntimeError(f"Build {ver} failed App Store Connect processing (state: {state})")
            if time.time() >= deadline:
                raise RuntimeError(
                    f"Timed out waiting for build {ver} to become VALID (last state: {state})"
                )
            print(f"Build {ver} is {state}; waiting...", flush=True)
        elif time.time() >= deadline:
            target = f"version {build_version}" if build_version else "latest build"
            raise RuntimeError(f"Timed out waiting for {target} to appear in App Store Connect")
        else:
            print("Waiting for uploaded build to appear in App Store Connect...", flush=True)
        time.sleep(15)


def set_exempt_encryption(token: str, build_id: str) -> dict:
    payload = {
        "data": {
            "type": "builds",
            "id": build_id,
            "attributes": {
                "usesNonExemptEncryption": False,
            },
        }
    }
    return api_request(token, "PATCH", f"/v1/builds/{build_id}", payload)


def attach_declaration_to_build(token: str, build_id: str, declaration_id: str) -> dict:
    payload = {
        "data": {
            "type": "builds",
            "id": build_id,
            "attributes": {
                "usesNonExemptEncryption": True,
            },
            "relationships": {
                "appEncryptionDeclaration": {
                    "data": {
                        "type": "appEncryptionDeclarations",
                        "id": declaration_id,
                    }
                }
            },
        }
    }
    return api_request(token, "PATCH", f"/v1/builds/{build_id}", payload)


def main() -> int:
    parser = argparse.ArgumentParser(description="Clear TestFlight export compliance in App Store Connect")
    parser.add_argument("--build", help="CFBundleVersion to update (defaults to latest uploaded build)")
    parser.add_argument("--bundle-id", help="App bundle identifier (defaults to APP_IDENTIFIER env var)")
    parser.add_argument("--app-id", help="App Store Connect numeric App ID (defaults to ASC_APP_ID env var)")
    parser.add_argument(
        "--platform",
        choices=["IOS", "MAC_OS"],
        help="Optional App Store Connect platform filter (IOS or MAC_OS)",
    )
    parser.add_argument("--wait", type=int, default=300, help="Seconds to wait for build processing (default: 300)")
    parser.add_argument(
        "--non-exempt-option2",
        action="store_true",
        help="Attach an Option 2 + France=NO declaration (usesNonExemptEncryption=true) instead of setting usesNonExemptEncryption=false",
    )
    args = parser.parse_args()

    issuer_id = os.environ.get("ASC_ISSUER_ID", "").strip()
    if not issuer_id and DEFAULT_ISSUER_ID_PATH.is_file():
        issuer_id = DEFAULT_ISSUER_ID_PATH.read_text(encoding="utf-8").strip()
    if not issuer_id:
        print(
            f"Error: set ASC_ISSUER_ID or save it to {DEFAULT_ISSUER_ID_PATH} "
            "(from App Store Connect -> Users and Access -> Integrations -> App Store Connect API).",
            file=sys.stderr,
        )
        return 2

    key_id = os.environ.get("ASC_KEY_ID", "").strip()
    if not key_id:
        print("Error: set ASC_KEY_ID to your App Store Connect API Key ID.", file=sys.stderr)
        return 2

    raw_key_path = os.environ.get("ASC_KEY_PATH", "").strip()
    key_path = Path(
        raw_key_path
        or str(Path.home() / ".appstoreconnect" / "private_keys" / f"AuthKey_{key_id}.p8")
    ).expanduser()
    if not key_path.is_file():
        print(f"Error: API private key not found at {key_path} (override with ASC_KEY_PATH).", file=sys.stderr)
        return 2

    app_id = (args.app_id or os.environ.get("ASC_APP_ID", "")).strip()
    bundle_id = (args.bundle_id or os.environ.get("APP_IDENTIFIER", "")).strip()
    if not app_id and not bundle_id:
        print("Error: set APP_IDENTIFIER (or ASC_APP_ID) in the environment, or pass --bundle-id / --app-id.", file=sys.stderr)
        return 2

    token = make_jwt(issuer_id, key_id, key_path)
    if not app_id:
        app = find_app(token, bundle_id)
        app_id = app["id"]
        print(f"App: {app['attributes'].get('name')} ({bundle_id}, id={app_id})")
    else:
        print(f"App ID: {app_id}")

    build = find_build(token, app_id, args.build, args.wait, platform=args.platform)
    build_ver = build.get("attributes", {}).get("version")

    if args.non_exempt_option2:
        decl = get_or_create_option2_no_france_declaration(token, app_id)
        decl_attrs = decl.get("attributes", {})
        print(
            f"Declaration: id={decl['id']} state={decl_attrs.get('appEncryptionDeclarationState')} "
            f"codeValue={decl_attrs.get('codeValue') or '<none>'}"
        )
        print(f"Attaching Option 2 + France=NO declaration to build {build_ver} (id={build['id']})...")
        attach_declaration_to_build(token, build["id"], decl["id"])
    else:
        current_enc = build.get("attributes", {}).get("usesNonExemptEncryption")
        if current_enc is False:
            print(f"Build {build_ver} already has usesNonExemptEncryption=false; skipping PATCH.")
            return 0
        print(f"Setting usesNonExemptEncryption=false on build {build_ver} (id={build['id']})...")
        set_exempt_encryption(token, build["id"])

    print(f"Done: build {build_ver} export compliance updated.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
