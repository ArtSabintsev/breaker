#!/usr/bin/env python3
"""Sync App Store metadata/screenshots, attach builds, and submit Breaker for App Review.

Supports both IOS and MAC_OS platforms using the App Store Connect REST API
(ES256 JWT via OpenSSL, zero third-party Python dependencies).

Credential resolution (same conventions as scripts/set-testflight-compliance.py):
  ASC_ISSUER_ID   Env var or ~/.appstoreconnect/issuer_id
  ASC_KEY_ID      Env var or inferred from ~/.appstoreconnect/private_keys/AuthKey_<ID>.p8
  ASC_KEY_PATH    Env var or ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8
  APP_IDENTIFIER  Env var, --bundle-id, or BREAKER_BUNDLE_IDENTIFIER from project.pbxproj
  ASC_APP_ID      Optional env var / --app-id to skip bundle ID lookup

Examples:
  # Read-only pre-flight preview across both platforms against build 95:
  python3 scripts/submit-appstore.py --build 95 --dry-run

  # Cancel an active WAITING_FOR_REVIEW submission, attach build 97, and resubmit:
  python3 scripts/submit-appstore.py --build 97 --version 1.0.0 --platforms IOS MAC_OS --cancel-existing --attach-build --submit
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API_BASE = "https://api.appstoreconnect.apple.com"
REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_ISSUER_ID_PATH = Path.home() / ".appstoreconnect" / "issuer_id"
DEFAULT_KEYS_DIR = Path.home() / ".appstoreconnect" / "private_keys"

EDITABLE_VERSION_STATES = {
    "PREPARE_FOR_SUBMISSION",
    "DEVELOPER_REJECTED",
    "REJECTED",
    "METADATA_REJECTED",
    "INVALID_BINARY",
}

ACTIVE_SUBMISSION_STATES = {
    "WAITING_FOR_REVIEW",
    "IN_REVIEW",
    "CANCELING",
}

# Platform -> list of (App Store Connect screenshotDisplayType, local directory, accepted (w, h) sizes)
PLATFORM_SCREENSHOT_SETS: dict[str, list[tuple[str, Path, set[tuple[int, int]]]]] = {
    "IOS": [
        (
            "APP_IPHONE_67",
            REPO_ROOT / "AppStore" / "screenshots" / "iPhone-6.9",
            {(1320, 2868), (2868, 1320), (1290, 2796), (2796, 1290), (1284, 2778), (2778, 1284)},
        ),
        (
            "APP_IPAD_PRO_3GEN_129",
            REPO_ROOT / "AppStore" / "screenshots" / "iPad-13",
            {(2048, 2732), (2732, 2048), (2064, 2752), (2752, 2064)},
        ),
    ],
    "MAC_OS": [
        (
            "APP_DESKTOP",
            REPO_ROOT / "AppStore" / "screenshots" / "macOS",
            {(2880, 1800), (2560, 1600), (1440, 900), (1280, 800)},
        ),
    ],
}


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


class ASCError(RuntimeError):
    def __init__(self, status: int, method: str, path: str, payload: object) -> None:
        self.status = status
        self.method = method
        self.path = path
        self.payload = payload
        super().__init__(self._format_message())

    def _format_message(self) -> str:
        if isinstance(self.payload, dict) and isinstance(self.payload.get("errors"), list):
            parts = []
            for err in self.payload["errors"]:
                code = err.get("code", "")
                title = err.get("title", "")
                detail = err.get("detail", "")
                source = err.get("source")
                src_str = f" source={json.dumps(source)}" if source else ""
                parts.append(f"[{code}] {title}: {detail}{src_str}")
            return f"ASC API {self.method} {self.path} failed ({self.status}): " + "; ".join(parts)
        return f"ASC API {self.method} {self.path} failed ({self.status}): {self.payload}"


class ASCClient:
    def __init__(self, issuer_id: str, key_id: str, key_path: Path, dry_run: bool = False) -> None:
        self._issuer_id = issuer_id
        self._key_id = key_id
        self._key_path = key_path
        self._token_created_at = 0.0
        self._token = ""
        self.dry_run = dry_run

    def _get_token(self) -> str:
        # Refresh JWT before 15-minute expiry.
        if not self._token or (time.time() - self._token_created_at) > 600:
            self._token = make_jwt(self._issuer_id, self._key_id, self._key_path)
            self._token_created_at = time.time()
        return self._token

    def request(self, method: str, path: str, body: dict | None = None) -> dict:
        if self.dry_run and method.upper() != "GET":
            raise RuntimeError(f"Refusing to execute mutating {method} {path} during --dry-run")
        url = path if path.startswith("http") else f"{API_BASE}{path}"
        data = json.dumps(body).encode("utf-8") if body is not None else None
        headers = {
            "Authorization": f"Bearer {self._get_token()}",
            "Accept": "application/json",
        }
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                raw = resp.read()
                return json.loads(raw.decode("utf-8")) if raw else {}
        except urllib.error.HTTPError as exc:
            raw_err = exc.read().decode("utf-8", errors="replace")
            try:
                parsed: object = json.loads(raw_err)
            except Exception:
                parsed = raw_err
            raise ASCError(exc.code, method, path, parsed) from exc

    def get(self, path: str) -> dict:
        return self.request("GET", path)

    def get_optional(self, path: str) -> tuple[int, dict]:
        try:
            return 200, self.request("GET", path)
        except ASCError as exc:
            return exc.status, exc.payload if isinstance(exc.payload, dict) else {"raw": exc.payload}

    def post(self, path: str, body: dict) -> dict:
        return self.request("POST", path, body)

    def patch(self, path: str, body: dict) -> dict:
        return self.request("PATCH", path, body)

    def delete(self, path: str) -> dict:
        return self.request("DELETE", path)

    def upload_chunk(self, method: str, url: str, headers: dict[str, str], chunk: bytes) -> None:
        if self.dry_run:
            raise RuntimeError("Refusing to upload binary chunk during --dry-run")
        req = urllib.request.Request(url, data=chunk, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                if resp.status not in (200, 201, 204):
                    raise RuntimeError(f"Asset chunk upload returned unexpected HTTP {resp.status}")
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")
            raise RuntimeError(f"Asset chunk upload {method} failed ({exc.code}): {detail}") from exc


def index_included(resp: dict) -> dict[tuple[str, str], dict]:
    return {(item["type"], item["id"]): item for item in resp.get("included", [])}


def resolve_credentials(args: argparse.Namespace) -> tuple[str, str, Path, str | None, str | None]:
    issuer_id = os.environ.get("ASC_ISSUER_ID", "").strip()
    if not issuer_id and DEFAULT_ISSUER_ID_PATH.is_file():
        issuer_id = DEFAULT_ISSUER_ID_PATH.read_text(encoding="utf-8").strip()
    if not issuer_id:
        raise RuntimeError(
            f"Set ASC_ISSUER_ID or save it to {DEFAULT_ISSUER_ID_PATH} before running this script."
        )

    raw_key_path = os.environ.get("ASC_KEY_PATH", "").strip()
    key_id = os.environ.get("ASC_KEY_ID", "").strip()

    if raw_key_path:
        key_path = Path(raw_key_path).expanduser()
    elif key_id:
        key_path = DEFAULT_KEYS_DIR / f"AuthKey_{key_id}.p8"
    else:
        candidates = sorted(DEFAULT_KEYS_DIR.glob("AuthKey_*.p8")) if DEFAULT_KEYS_DIR.is_dir() else []
        if not candidates:
            raise RuntimeError(
                f"Set ASC_KEY_ID / ASC_KEY_PATH or place AuthKey_<ID>.p8 in {DEFAULT_KEYS_DIR}."
            )
        key_path = candidates[0]

    if not key_path.is_file():
        raise RuntimeError(f"App Store Connect API key not found at {key_path}.")

    if not key_id:
        match = re.match(r"^AuthKey_([A-Za-z0-9]+)\.p8$", key_path.name)
        if not match:
            raise RuntimeError("Set ASC_KEY_ID (could not infer key ID from key filename).")
        key_id = match.group(1)

    app_id = (args.app_id or os.environ.get("ASC_APP_ID", "")).strip() or None
    bundle_id = (args.bundle_id or os.environ.get("APP_IDENTIFIER", "")).strip() or None

    if not app_id and not bundle_id:
        pbx_path = REPO_ROOT / "Breaker.xcodeproj" / "project.pbxproj"
        if pbx_path.is_file():
            pbx_text = pbx_path.read_text(encoding="utf-8")
            m = re.search(r'BREAKER_BUNDLE_IDENTIFIER\s*=\s*"?([A-Za-z0-9.-]+)"?;', pbx_text)
            if m:
                bundle_id = m.group(1)

    if not app_id and not bundle_id:
        raise RuntimeError("Set APP_IDENTIFIER / ASC_APP_ID or pass --bundle-id / --app-id.")

    return issuer_id, key_id, key_path, app_id, bundle_id


def parse_png_info(path: Path) -> tuple[int, int, bool]:
    """Return (width, height, has_alpha) directly from a PNG's IHDR chunk."""
    header = path.read_bytes()[:33]
    if len(header) < 26 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise RuntimeError(f"Invalid PNG file: {path}")
    width, height = struct.unpack(">II", header[16:24])
    color_type = header[25]
    # PNG color types: 0=gray, 2=RGB, 3=indexed, 4=gray+alpha, 6=RGBA
    has_alpha = color_type in (4, 6)
    return width, height, has_alpha


def read_local_metadata(locale: str) -> dict[str, str]:
    meta_root = REPO_ROOT / "AppStore" / "metadata"
    locale_dir = meta_root / locale
    required_files = {
        "description": locale_dir / "description.txt",
        "promotionalText": locale_dir / "promotional_text.txt",
        "keywords": locale_dir / "keywords.txt",
        "supportUrl": locale_dir / "support_url.txt",
        "marketingUrl": locale_dir / "marketing_url.txt",
        "copyright": meta_root / "copyright.txt",
        "reviewNotes": meta_root / "review_information" / "notes.txt",
    }
    optional_app_info_files = {
        "appName": locale_dir / "name.txt",
        "subtitle": locale_dir / "subtitle.txt",
        "privacyPolicyUrl": locale_dir / "privacy_url.txt",
        "primaryCategory": meta_root / "primary_category.txt",
        "secondaryCategory": meta_root / "secondary_category.txt",
    }

    data: dict[str, str] = {}
    for key, path in required_files.items():
        if not path.is_file():
            raise RuntimeError(f"Missing required metadata file: {path.relative_to(REPO_ROOT)}")
        data[key] = path.read_text(encoding="utf-8").strip()

    for key, path in optional_app_info_files.items():
        if path.is_file():
            data[key] = path.read_text(encoding="utf-8").strip()

    # Validate App Store Connect length limits up front.
    limits = {
        "description": 4000,
        "promotionalText": 170,
        "keywords": 100,
        "reviewNotes": 4000,
        "appName": 30,
        "subtitle": 30,
    }
    for key, max_len in limits.items():
        val = data.get(key, "")
        if len(val) > max_len:
            raise RuntimeError(f"Metadata field '{key}' exceeds ASC limit: {len(val)} > {max_len}")

    return data


def find_app(client: ASCClient, app_id: str | None, bundle_id: str | None) -> dict:
    if app_id:
        resp = client.get(f"/v1/apps/{app_id}")
        return resp["data"]
    assert bundle_id is not None
    q = urllib.parse.urlencode({"filter[bundleId]": bundle_id})
    resp = client.get(f"/v1/apps?{q}")
    apps = resp.get("data", [])
    if not apps:
        raise RuntimeError("No app found in App Store Connect for resolved bundle identifier.")
    return apps[0]


def get_version_bundle(client: ASCClient, app_id: str, platform: str, version_string: str) -> dict:
    q = urllib.parse.urlencode(
        {
            "filter[platform]": platform,
            "filter[versionString]": version_string,
            "include": "build,appStoreVersionLocalizations,appStoreReviewDetail",
            "limit": "10",
        }
    )
    resp = client.get(f"/v1/apps/{app_id}/appStoreVersions?{q}")
    versions = resp.get("data", [])
    if not versions:
        raise RuntimeError(f"[{platform}] App Store version {version_string} not found in ASC.")
    inc = index_included(resp)
    version = versions[0]
    rels = version.get("relationships", {})

    build_ref = (rels.get("build", {}).get("data") or {})
    attached_build = inc.get((build_ref.get("type"), build_ref.get("id"))) if build_ref else None

    rd_ref = (rels.get("appStoreReviewDetail", {}).get("data") or {})
    review_detail = inc.get((rd_ref.get("type"), rd_ref.get("id"))) if rd_ref else None

    locs = []
    for ref in rels.get("appStoreVersionLocalizations", {}).get("data") or []:
        loc = inc.get((ref["type"], ref["id"]))
        if loc:
            locs.append(loc)

    return {
        "version": version,
        "attached_build": attached_build,
        "review_detail": review_detail,
        "localizations": locs,
    }


def find_target_build(
    client: ASCClient,
    app_id: str,
    platform: str,
    build_number: str,
) -> tuple[dict | None, dict]:
    q = urllib.parse.urlencode(
        {
            "filter[app]": app_id,
            "filter[version]": build_number,
            "filter[preReleaseVersion.platform]": platform,
            "include": "preReleaseVersion,buildBetaDetail",
            "limit": "10",
        }
    )
    resp = client.get(f"/v1/builds?{q}")
    builds = resp.get("data", [])
    if not builds:
        return None, {}
    return builds[0], index_included(resp)


def check_app_wide_prerequisites(client: ASCClient, app: dict, local_meta: dict[str, str], locale: str) -> list[str]:
    """Read-only verification of appInfo, pricing, territory availability, and privacy notice."""
    warnings: list[str] = []
    app_id = app["id"]
    print("\n=== APP-WIDE PRE-FLIGHT ===")
    print(
        f"App: {app['attributes'].get('name')} | primaryLocale={app['attributes'].get('primaryLocale')} "
        f"| contentRights={app['attributes'].get('contentRightsDeclaration')}"
    )

    ai_resp = client.get(
        f"/v1/apps/{app_id}/appInfos?include=appInfoLocalizations,primaryCategory,secondaryCategory,ageRatingDeclaration&limit=10"
    )
    ai_inc = index_included(ai_resp)
    app_infos = ai_resp.get("data", [])
    if not app_infos:
        warnings.append("No appInfos found in ASC.")
    else:
        ai = app_infos[0]
        aia = ai.get("attributes", {})
        rels = ai.get("relationships", {})
        prim_cat = (rels.get("primaryCategory", {}).get("data") or {}).get("id")
        sec_cat = (rels.get("secondaryCategory", {}).get("data") or {}).get("id")
        ard_ref = rels.get("ageRatingDeclaration", {}).get("data")
        ard_ok = bool(ard_ref and ai_inc.get((ard_ref["type"], ard_ref["id"])))
        print(
            f"AppInfo: state={aia.get('state')} ageRating={aia.get('appStoreAgeRating')} "
            f"categories={prim_cat}/{sec_cat} ageRatingDeclaration={'PRESENT' if ard_ok else 'MISSING'}"
        )
        if not ard_ok:
            warnings.append("Age Rating Declaration missing on appInfo.")

        loc_match = None
        for lr in rels.get("appInfoLocalizations", {}).get("data") or []:
            cand = ai_inc.get((lr["type"], lr["id"]))
            if cand and cand.get("attributes", {}).get("locale") == locale:
                loc_match = cand
                break
        if loc_match:
            la = loc_match["attributes"]
            for asc_k, local_k in [
                ("name", "appName"),
                ("subtitle", "subtitle"),
                ("privacyPolicyUrl", "privacyPolicyUrl"),
            ]:
                live_v = (la.get(asc_k) or "").strip()
                local_v = local_meta.get(local_k, "")
                if local_v and live_v != local_v:
                    warnings.append(f"AppInfo localization '{asc_k}' differs: ASC={live_v!r} vs local={local_v!r}")
        else:
            warnings.append(f"AppInfo localization '{locale}' not found.")

        if local_meta.get("primaryCategory") and prim_cat != local_meta["primaryCategory"]:
            warnings.append(f"primaryCategory differs: ASC={prim_cat} vs local={local_meta['primaryCategory']}")
        if local_meta.get("secondaryCategory") and sec_cat != local_meta["secondaryCategory"]:
            warnings.append(f"secondaryCategory differs: ASC={sec_cat} vs local={local_meta['secondaryCategory']}")

    st_pr, pr_resp = client.get_optional(f"/v1/apps/{app_id}/appPriceSchedule")
    if st_pr == 200 and pr_resp.get("data"):
        print("Pricing: appPriceSchedule PRESENT (configured)")
    else:
        warnings.append(f"appPriceSchedule missing/unreadable (HTTP {st_pr}).")

    avail_link = app.get("relationships", {}).get("appAvailabilityV2", {}).get("links", {}).get("related")
    st_av, _ = client.get_optional(avail_link or f"/v1/apps/{app_id}/appAvailabilityV2")
    if st_av == 200:
        print("Territory Availability (v2): PRESENT")
    else:
        msg = (
            f"appAvailabilityV2 returned HTTP {st_av} (legacy availability may exist, "
            "verify Territory Availability in ASC Web UI before submitting)"
        )
        print(f"Territory Availability (v2): WARNING - {msg}")
        warnings.append(msg)

    print("App Privacy Nutrition Label: NOT readable via public ASC REST API (verify manually in ASC Web UI)")
    return warnings


def handle_cancel_existing(
    client: ASCClient,
    app_id: str,
    platform: str,
    bundle: dict,
    version_string: str,
    wait_seconds: int,
    dry_run: bool,
) -> dict:
    version = bundle["version"]
    va = version["attributes"]
    state = va.get("appStoreState") or va.get("appVersionState")
    print(f"\n[{platform}] --cancel-existing (version={va.get('versionString')}, state={state})")

    q = urllib.parse.urlencode(
        {
            "filter[platform]": platform,
            "include": "items",
            "limit": "20",
        }
    )
    rs_resp = client.get(f"/v1/apps/{app_id}/reviewSubmissions?{q}")
    submissions = rs_resp.get("data", [])

    waiting_subs = [s for s in submissions if s.get("attributes", {}).get("state") == "WAITING_FOR_REVIEW"]
    canceling_subs = [s for s in submissions if s.get("attributes", {}).get("state") == "CANCELING"]
    in_review_subs = [s for s in submissions if s.get("attributes", {}).get("state") == "IN_REVIEW"]

    print(
        f"  Existing reviewSubmissions ({platform}): waiting={len(waiting_subs)}, "
        f"canceling={len(canceling_subs)}, in_review={len(in_review_subs)}"
    )

    if in_review_subs:
        raise RuntimeError(
            f"[{platform}] Active reviewSubmission is already IN_REVIEW; cancel manually in App Store Connect if needed."
        )

    if not waiting_subs and not canceling_subs:
        if state in EDITABLE_VERSION_STATES:
            print(f"  -> No active WAITING_FOR_REVIEW submission; version is already editable ({state})")
            return bundle
        raise RuntimeError(
            f"[{platform}] No WAITING_FOR_REVIEW reviewSubmission found, yet version state is non-editable ({state})."
        )

    if dry_run:
        if waiting_subs:
            print(f"  -> DRY-RUN: WOULD cancel {len(waiting_subs)} WAITING_FOR_REVIEW reviewSubmission(s) via PATCH canceled=true")
        if canceling_subs:
            print(f"  -> DRY-RUN: WOULD wait for {len(canceling_subs)} CANCELING reviewSubmission(s) to finish")
        return bundle

    for sub in waiting_subs:
        sub_id = sub["id"]
        resp = client.patch(
            f"/v1/reviewSubmissions/{sub_id}",
            {
                "data": {
                    "type": "reviewSubmissions",
                    "id": sub_id,
                    "attributes": {"canceled": True},
                }
            },
        )
        new_sub_state = resp.get("data", {}).get("attributes", {}).get("state")
        print(f"  -> Requested cancellation for reviewSubmission (state={new_sub_state})")

    deadline = time.time() + wait_seconds
    while True:
        fresh_bundle = get_version_bundle(client, app_id, platform, version_string)
        fresh_va = fresh_bundle["version"]["attributes"]
        fresh_state = fresh_va.get("appStoreState") or fresh_va.get("appVersionState")

        rs_poll = client.get(f"/v1/apps/{app_id}/reviewSubmissions?{q}")
        active_remaining = [
            s.get("attributes", {}).get("state")
            for s in rs_poll.get("data", [])
            if s.get("attributes", {}).get("state") in ACTIVE_SUBMISSION_STATES
        ]

        if fresh_state in EDITABLE_VERSION_STATES and not active_remaining:
            print(f"  -> Cancellation complete; version {version_string} is now editable (state={fresh_state})")
            return fresh_bundle

        if time.time() >= deadline:
            raise RuntimeError(
                f"[{platform}] Timed out waiting for cancellation to complete "
                f"(versionState={fresh_state}, activeSubmissions={active_remaining})"
            )
        print(
            f"  -> Waiting for cancellation to finish (versionState={fresh_state}, activeSubmissions={active_remaining})...",
            flush=True,
        )
        time.sleep(5)


def handle_metadata(
    client: ASCClient,
    platform: str,
    bundle: dict,
    local_meta: dict[str, str],
    locale: str,
    release_type: str | None,
    dry_run: bool,
) -> None:
    version = bundle["version"]
    va = version["attributes"]
    ver_id = version["id"]
    state = va.get("appStoreState") or va.get("appVersionState")
    print(f"\n[{platform}] --update-metadata (version={va.get('versionString')}, state={state})")

    if state not in EDITABLE_VERSION_STATES:
        raise RuntimeError(f"[{platform}] Version {va.get('versionString')} is in non-editable state {state}.")

    loc = next((l for l in bundle["localizations"] if l["attributes"].get("locale") == locale), None)
    if not loc:
        raise RuntimeError(f"[{platform}] Localization '{locale}' not found on version {va.get('versionString')}.")

    la = loc["attributes"]
    loc_updates: dict[str, str] = {}
    for field in ("description", "promotionalText", "keywords", "supportUrl", "marketingUrl"):
        live_val = (la.get(field) or "").strip()
        target_val = local_meta[field]
        if live_val != target_val:
            loc_updates[field] = target_val
            print(
                f"  localization.{field}: {'WOULD UPDATE' if dry_run else 'UPDATING'} "
                f"(ASC len={len(live_val)} -> local len={len(target_val)})"
            )
        else:
            print(f"  localization.{field}: UNCHANGED (len={len(live_val)})")

    if loc_updates and not dry_run:
        client.patch(
            f"/v1/appStoreVersionLocalizations/{loc['id']}",
            {
                "data": {
                    "type": "appStoreVersionLocalizations",
                    "id": loc["id"],
                    "attributes": loc_updates,
                }
            },
        )
        print(f"  -> Patched localization ({locale}): {', '.join(loc_updates.keys())}")

    ver_updates: dict[str, str] = {}
    live_copy = (va.get("copyright") or "").strip()
    target_copy = local_meta["copyright"]
    if live_copy != target_copy:
        ver_updates["copyright"] = target_copy
        print(f"  version.copyright: {'WOULD UPDATE' if dry_run else 'UPDATING'} ({live_copy!r} -> {target_copy!r})")
    else:
        print(f"  version.copyright: UNCHANGED ({live_copy!r})")

    if release_type:
        live_rt = va.get("releaseType")
        if live_rt != release_type:
            ver_updates["releaseType"] = release_type
            print(f"  version.releaseType: {'WOULD UPDATE' if dry_run else 'UPDATING'} ({live_rt} -> {release_type})")
        else:
            print(f"  version.releaseType: UNCHANGED ({live_rt})")

    if ver_updates and not dry_run:
        client.patch(
            f"/v1/appStoreVersions/{ver_id}",
            {"data": {"type": "appStoreVersions", "id": ver_id, "attributes": ver_updates}},
        )
        print(f"  -> Patched appStoreVersion: {', '.join(ver_updates.keys())}")

    rd = bundle["review_detail"]
    if not rd:
        raise RuntimeError(
            f"[{platform}] appStoreReviewDetail missing on version; create contact details in ASC first."
        )
    rda = rd["attributes"]
    contacts_ok = all(
        bool(rda.get(k)) for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail")
    )
    print(f"  reviewDetail.contacts: {'ALL PRESENT' if contacts_ok else 'INCOMPLETE'} (preserved, redacted)")

    live_notes = (rda.get("notes") or "").strip()
    target_notes = local_meta["reviewNotes"]
    if live_notes != target_notes:
        print(
            f"  reviewDetail.notes: {'WOULD UPDATE' if dry_run else 'UPDATING'} "
            f"(ASC len={len(live_notes)} -> local len={len(target_notes)})"
        )
        if not dry_run:
            # PATCH only `notes` so existing contactFirstName/LastName/Phone/Email remain untouched.
            client.patch(
                f"/v1/appStoreReviewDetails/{rd['id']}",
                {
                    "data": {
                        "type": "appStoreReviewDetails",
                        "id": rd["id"],
                        "attributes": {"notes": target_notes},
                    }
                },
            )
            print("  -> Patched appStoreReviewDetail.notes (contacts preserved)")
    else:
        print(f"  reviewDetail.notes: UNCHANGED (len={len(live_notes)})")


def handle_screenshots(
    client: ASCClient,
    platform: str,
    bundle: dict,
    locale: str,
    wait_seconds: int,
    dry_run: bool,
) -> None:
    version = bundle["version"]
    va = version["attributes"]
    state = va.get("appStoreState") or va.get("appVersionState")
    print(f"\n[{platform}] --update-screenshots (version={va.get('versionString')}, state={state})")

    if state not in EDITABLE_VERSION_STATES:
        raise RuntimeError(f"[{platform}] Version {va.get('versionString')} is in non-editable state {state}.")

    loc = next((l for l in bundle["localizations"] if l["attributes"].get("locale") == locale), None)
    if not loc:
        raise RuntimeError(f"[{platform}] Localization '{locale}' not found.")

    loc_id = loc["id"]
    ss_resp = client.get(f"/v1/appStoreVersionLocalizations/{loc_id}/appScreenshotSets?include=appScreenshots&limit=50")
    ss_inc = index_included(ss_resp)
    existing_sets: dict[str, dict] = {}
    for sset in ss_resp.get("data", []):
        existing_sets[sset["attributes"]["screenshotDisplayType"]] = sset

    specs = PLATFORM_SCREENSHOT_SETS.get(platform, [])
    # Validate all local PNGs before making any mutations.
    validated_sets: list[tuple[str, list[tuple[Path, int, int, int]]]] = []
    for display_type, folder, allowed_sizes in specs:
        if not folder.is_dir():
            raise RuntimeError(f"[{platform}] Missing screenshot directory: {folder.relative_to(REPO_ROOT)}")
        pngs = sorted(folder.glob("*.png"))
        if not pngs:
            raise RuntimeError(f"[{platform}] No PNG screenshots found in {folder.relative_to(REPO_ROOT)}")
        if len(pngs) > 10:
            raise RuntimeError(f"[{platform}] Too many screenshots ({len(pngs)} > 10) in {folder.relative_to(REPO_ROOT)}")
        validated_files = []
        for p in pngs:
            w, h, has_alpha = parse_png_info(p)
            if has_alpha:
                raise RuntimeError(f"[{platform}] Screenshot has alpha channel (disallowed by ASC): {p.relative_to(REPO_ROOT)}")
            if (w, h) not in allowed_sizes:
                raise RuntimeError(
                    f"[{platform}] Unexpected dimensions {w}x{h} for {display_type}: {p.relative_to(REPO_ROOT)}"
                )
            validated_files.append((p, w, h, p.stat().st_size))
        validated_sets.append((display_type, validated_files))

    for display_type, local_files in validated_sets:
        sset = existing_sets.get(display_type)
        existing_shot_refs = (sset.get("relationships", {}).get("appScreenshots", {}).get("data") or []) if sset else []
        existing_summary = []
        for ref in existing_shot_refs:
            sa = ss_inc.get((ref["type"], ref["id"]), {}).get("attributes", {})
            img = sa.get("imageAsset") or {}
            existing_summary.append(
                f"{sa.get('fileName')}({img.get('width')}x{img.get('height')},{(sa.get('assetDeliveryState') or {}).get('state')})"
            )
        local_summary = [f"{p.name}({w}x{h})" for p, w, h, _ in local_files]

        print(f"  Set {display_type}:")
        print(f"    ASC   ({len(existing_summary)}): {', '.join(existing_summary) or '<none>'}")
        print(f"    Local ({len(local_summary)}): {', '.join(local_summary)}")

        if dry_run:
            action = "REPLACE" if sset else "CREATE+UPLOAD"
            print(f"    -> DRY-RUN: WOULD {action} ({len(existing_shot_refs)} old -> {len(local_files)} new)")
            continue

        # Ensure screenshot set exists.
        if not sset:
            created = client.post(
                "/v1/appScreenshotSets",
                {
                    "data": {
                        "type": "appScreenshotSets",
                        "attributes": {"screenshotDisplayType": display_type},
                        "relationships": {
                            "appStoreVersionLocalization": {
                                "data": {"type": "appStoreVersionLocalizations", "id": loc_id}
                            }
                        },
                    }
                },
            )
            set_id = created["data"]["id"]
            print(f"    -> Created appScreenshotSet {display_type}")
        else:
            set_id = sset["id"]
            for ref in existing_shot_refs:
                client.delete(f"/v1/appScreenshots/{ref['id']}")
            if existing_shot_refs:
                print(f"    -> Deleted {len(existing_shot_refs)} existing screenshot(s)")

        uploaded_ids: list[str] = []
        for path, w, h, file_size in local_files:
            raw_bytes = path.read_bytes()
            md5_hex = hashlib.md5(raw_bytes).hexdigest()

            reserve = client.post(
                "/v1/appScreenshots",
                {
                    "data": {
                        "type": "appScreenshots",
                        "attributes": {"fileName": path.name, "fileSize": file_size},
                        "relationships": {
                            "appScreenshotSet": {"data": {"type": "appScreenshotSets", "id": set_id}}
                        },
                    }
                },
            )
            shot = reserve["data"]
            shot_id = shot["id"]
            ops = shot.get("attributes", {}).get("uploadOperations") or []
            if not ops:
                raise RuntimeError(f"[{platform}] ASC returned no uploadOperations for {path.name}")

            for op in ops:
                offset = int(op["offset"])
                length = int(op["length"])
                chunk = raw_bytes[offset : offset + length]
                req_headers = {h_obj["name"]: h_obj["value"] for h_obj in op.get("requestHeaders", [])}
                client.upload_chunk(op["method"], op["url"], req_headers, chunk)

            client.patch(
                f"/v1/appScreenshots/{shot_id}",
                {
                    "data": {
                        "type": "appScreenshots",
                        "id": shot_id,
                        "attributes": {"uploaded": True, "sourceFileChecksum": md5_hex},
                    }
                },
            )
            uploaded_ids.append(shot_id)
            print(f"    -> Uploaded & committed {path.name} ({w}x{h}, {file_size} bytes)")

        # Enforce deterministic display ordering.
        if uploaded_ids:
            client.patch(
                f"/v1/appScreenshotSets/{set_id}/relationships/appScreenshots",
                {"data": [{"type": "appScreenshots", "id": sid} for sid in uploaded_ids]},
            )

        # Poll until every uploaded screenshot reaches COMPLETE.
        deadline = time.time() + wait_seconds
        while True:
            poll = client.get(f"/v1/appScreenshotSets/{set_id}/appScreenshots?limit=50")
            states: dict[str, str] = {}
            failed: list[str] = []
            for item in poll.get("data", []):
                if item["id"] not in uploaded_ids:
                    continue
                attrs = item.get("attributes", {})
                ds = attrs.get("assetDeliveryState") or {}
                st = ds.get("state", "UNKNOWN")
                states[attrs.get("fileName", item["id"])] = st
                if st == "FAILED":
                    failed.append(f"{attrs.get('fileName')}: {ds.get('errors')}")
            if failed:
                raise RuntimeError(f"[{platform}] Screenshot processing FAILED for {display_type}: {'; '.join(failed)}")
            if len(states) == len(uploaded_ids) and all(s == "COMPLETE" for s in states.values()):
                print(f"    -> All {len(uploaded_ids)} screenshot(s) COMPLETE for {display_type}")
                break
            if time.time() >= deadline:
                raise RuntimeError(
                    f"[{platform}] Timed out waiting for {display_type} screenshots to become COMPLETE: {states}"
                )
            print(f"    -> Waiting for screenshot processing ({display_type}): {states}", flush=True)
            time.sleep(5)


def handle_attach_build(
    client: ASCClient,
    app_id: str,
    platform: str,
    bundle: dict,
    build_number: str,
    expected_version: str,
    dry_run: bool,
) -> dict:
    version = bundle["version"]
    va = version["attributes"]
    ver_id = version["id"]
    state = va.get("appStoreState") or va.get("appVersionState")
    print(f"\n[{platform}] --attach-build (target build={build_number}, version={va.get('versionString')}, state={state})")

    if state not in EDITABLE_VERSION_STATES:
        raise RuntimeError(f"[{platform}] Version {va.get('versionString')} is in non-editable state {state}.")

    target_build, b_inc = find_target_build(client, app_id, platform, build_number)
    if not target_build:
        raise RuntimeError(f"[{platform}] Build {build_number} not found in App Store Connect.")

    ba = target_build["attributes"]
    prv_ref = (target_build.get("relationships", {}).get("preReleaseVersion", {}).get("data") or {})
    prv = b_inc.get((prv_ref.get("type"), prv_ref.get("id")), {}).get("attributes", {})
    mkt_ver = prv.get("version")

    proc_state = ba.get("processingState")
    expired = ba.get("expired")
    non_exempt = ba.get("usesNonExemptEncryption")

    print(
        f"  Target build {build_number}: marketingVersion={mkt_ver} processingState={proc_state} "
        f"expired={expired} usesNonExemptEncryption={non_exempt}"
    )

    if proc_state != "VALID":
        raise RuntimeError(f"[{platform}] Build {build_number} is not VALID (state={proc_state}).")
    if expired is True:
        raise RuntimeError(f"[{platform}] Build {build_number} is expired.")
    if non_exempt is not False:
        raise RuntimeError(
            f"[{platform}] Build {build_number} export compliance not cleared "
            f"(usesNonExemptEncryption={non_exempt}). Run scripts/set-testflight-compliance.py first."
        )
    if mkt_ver and mkt_ver != expected_version:
        raise RuntimeError(
            f"[{platform}] Build {build_number} marketingVersion ({mkt_ver}) != target version ({expected_version})."
        )

    attached = bundle["attached_build"]
    attached_ver = attached["attributes"].get("version") if attached else None
    attached_id = attached["id"] if attached else None

    if attached_id == target_build["id"]:
        print(f"  Attachment: ALREADY ATTACHED (build {attached_ver})")
        return target_build

    print(
        f"  Attachment: {'WOULD ATTACH' if dry_run else 'ATTACHING'} "
        f"(current={attached_ver or '<none>'} -> target={build_number})"
    )
    if not dry_run:
        client.patch(
            f"/v1/appStoreVersions/{ver_id}/relationships/build",
            {"data": {"type": "builds", "id": target_build["id"]}},
        )
        print(f"  -> Attached build {build_number} to {platform} {expected_version}")
    return target_build


def handle_submit(
    client: ASCClient,
    app_id: str,
    platform: str,
    bundle: dict,
    locale: str,
    expected_build: str | None,
    dry_run: bool,
) -> None:
    version = bundle["version"]
    va = version["attributes"]
    ver_id = version["id"]
    state = va.get("appStoreState") or va.get("appVersionState")
    print(f"\n[{platform}] --submit (version={va.get('versionString')}, state={state})")

    # Inspect existing review submissions for this platform.
    q = urllib.parse.urlencode(
        {
            "filter[platform]": platform,
            "include": "items",
            "limit": "20",
        }
    )
    rs_resp = client.get(f"/v1/apps/{app_id}/reviewSubmissions?{q}")
    rs_inc = index_included(rs_resp)
    submissions = rs_resp.get("data", [])

    active_subs = [s for s in submissions if s.get("attributes", {}).get("state") in ACTIVE_SUBMISSION_STATES]
    ready_subs = [s for s in submissions if s.get("attributes", {}).get("state") == "READY_FOR_REVIEW"]
    unresolved_subs = [s for s in submissions if s.get("attributes", {}).get("state") == "UNRESOLVED_ISSUES"]

    print(
        f"  Existing reviewSubmissions ({platform}): total={len(submissions)}, "
        f"active={len(active_subs)}, ready_draft={len(ready_subs)}, unresolved={len(unresolved_subs)}"
    )
    if active_subs:
        st = active_subs[0]["attributes"].get("state")
        raise RuntimeError(f"[{platform}] An active reviewSubmission already exists (state={st}).")
    if unresolved_subs:
        raise RuntimeError(
            f"[{platform}] An UNRESOLVED_ISSUES reviewSubmission exists in ASC; resolve or cancel it before submitting."
        )

    # Pre-submit validation checks.
    blockers: list[str] = []
    if state not in EDITABLE_VERSION_STATES:
        blockers.append(f"version state is {state} (not editable)")

    attached = bundle["attached_build"]
    attached_ver = attached["attributes"].get("version") if attached else None
    if not attached:
        blockers.append("no build attached to App Store version")
    else:
        ba = attached["attributes"]
        if ba.get("processingState") != "VALID":
            blockers.append(f"attached build {attached_ver} processingState={ba.get('processingState')}")
        if ba.get("expired") is True:
            blockers.append(f"attached build {attached_ver} is expired")
        if ba.get("usesNonExemptEncryption") is not False:
            blockers.append(f"attached build {attached_ver} usesNonExemptEncryption={ba.get('usesNonExemptEncryption')}")
        if expected_build and attached_ver != expected_build:
            blockers.append(f"attached build is {attached_ver} (expected {expected_build}; run --attach-build)")

    loc = next((l for l in bundle["localizations"] if l["attributes"].get("locale") == locale), None)
    if not loc:
        blockers.append(f"missing localization {locale}")
    else:
        la = loc["attributes"]
        for req_field in ("description", "keywords", "supportUrl"):
            if not (la.get(req_field) or "").strip():
                blockers.append(f"empty localization.{req_field}")
        ss_resp = client.get(
            f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets?include=appScreenshots&limit=50"
        )
        ss_inc = index_included(ss_resp)
        ss_counts: dict[str, int] = {}
        for sset in ss_resp.get("data", []):
            stype = sset["attributes"]["screenshotDisplayType"]
            refs = sset.get("relationships", {}).get("appScreenshots", {}).get("data") or []
            complete = sum(
                1
                for r in refs
                if (ss_inc.get((r["type"], r["id"]), {}).get("attributes", {}).get("assetDeliveryState") or {}).get(
                    "state"
                )
                == "COMPLETE"
            )
            ss_counts[stype] = complete
        for required_type, _, _ in PLATFORM_SCREENSHOT_SETS.get(platform, []):
            if ss_counts.get(required_type, 0) < 1:
                blockers.append(f"missing COMPLETE screenshots for {required_type}")

    if not (va.get("copyright") or "").strip():
        blockers.append("empty version.copyright")

    rd = bundle["review_detail"]
    if not rd:
        blockers.append("missing appStoreReviewDetail")
    else:
        rda = rd["attributes"]
        missing_contacts = [
            k for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail") if not rda.get(k)
        ]
        if missing_contacts:
            blockers.append(f"missing reviewDetail fields: {', '.join(missing_contacts)}")

    if dry_run:
        if blockers:
            print(f"  DRY-RUN readiness: NOT YET READY (expected if prior steps have not run): {'; '.join(blockers)}")
        else:
            print("  DRY-RUN readiness: READY TO SUBMIT via modern reviewSubmissions API")
        print(
            "  DRY-RUN plan: "
            + ("reuse existing READY_FOR_REVIEW draft" if ready_subs else "POST /v1/reviewSubmissions")
            + " -> ensure appStoreVersion item -> PATCH submitted=true"
        )
        return

    if blockers:
        raise RuntimeError(f"[{platform}] Refusing to submit due to pre-flight blockers: {'; '.join(blockers)}")

    # Create or reuse READY_FOR_REVIEW submission draft.
    if ready_subs:
        sub = ready_subs[0]
        sub_id = sub["id"]
        print("  -> Reusing existing READY_FOR_REVIEW reviewSubmission draft")
        existing_items = [
            rs_inc.get((ref["type"], ref["id"]))
            for ref in (sub.get("relationships", {}).get("items", {}).get("data") or [])
        ]
        already_has_version = False
        for item in existing_items:
            if not item:
                continue
            item_ver_ref = item.get("relationships", {}).get("appStoreVersion", {}).get("data") or {}
            if item_ver_ref.get("id") == ver_id:
                already_has_version = True
                break
    else:
        created_sub = client.post(
            "/v1/reviewSubmissions",
            {
                "data": {
                    "type": "reviewSubmissions",
                    "attributes": {"platform": platform},
                    "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
                }
            },
        )
        sub_id = created_sub["data"]["id"]
        already_has_version = False
        print(f"  -> Created reviewSubmission ({platform})")

    if not already_has_version:
        client.post(
            "/v1/reviewSubmissionItems",
            {
                "data": {
                    "type": "reviewSubmissionItems",
                    "relationships": {
                        "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sub_id}},
                        "appStoreVersion": {"data": {"type": "appStoreVersions", "id": ver_id}},
                    },
                }
            },
        )
        print(f"  -> Linked {platform} appStoreVersion {va.get('versionString')} to reviewSubmission")

    try:
        submitted = client.patch(
            f"/v1/reviewSubmissions/{sub_id}",
            {
                "data": {
                    "type": "reviewSubmissions",
                    "id": sub_id,
                    "attributes": {"submitted": True},
                }
            },
        )
        new_state = submitted.get("data", {}).get("attributes", {}).get("state")
        print(f"  -> SUBMITTED {platform} v{va.get('versionString')} for App Review (submission state={new_state})")
    except ASCError as exc:
        print(f"\n[{platform}] Submission rejected by App Store Connect:", file=sys.stderr)
        print(f"  {exc}", file=sys.stderr)
        print(
            "  Common ASC Web UI blockers if metadata/build/screenshots are valid:\n"
            "   - App Privacy Nutrition Label not published (ASC Web UI -> App Privacy)\n"
            "   - Territory Availability not saved (ASC Web UI -> Pricing and Availability)\n"
            "   - Unanswered Age Rating or Content Rights questions\n"
            "   - Missing required screenshot display sizes for supported devices",
            file=sys.stderr,
        )
        raise


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Sync Breaker App Store metadata/screenshots, attach builds, and submit for App Review."
    )
    parser.add_argument(
        "--platforms",
        nargs="+",
        choices=["IOS", "MAC_OS"],
        default=["IOS", "MAC_OS"],
        help="Target platforms (default: IOS MAC_OS)",
    )
    parser.add_argument("--build", help="CFBundleVersion build number to verify/attach (e.g. 95)")
    parser.add_argument("--version", default="1.0.0", help="App Store marketing version (default: 1.0.0)")
    parser.add_argument("--locale", default="en-US", help="Primary localization code (default: en-US)")
    parser.add_argument("--bundle-id", help="App bundle identifier (defaults to APP_IDENTIFIER or project.pbxproj)")
    parser.add_argument("--app-id", help="App Store Connect numeric App ID (defaults to ASC_APP_ID)")
    parser.add_argument(
        "--release-type",
        choices=["MANUAL", "AFTER_APPROVAL"],
        help="Optional releaseType override on appStoreVersions when updating metadata",
    )
    parser.add_argument(
        "--cancel-existing",
        action="store_true",
        help="Cancel active WAITING_FOR_REVIEW reviewSubmissions and poll until version is editable",
    )
    parser.add_argument("--update-metadata", action="store_true", help="Sync metadata, copyright, and review notes")
    parser.add_argument("--update-screenshots", action="store_true", help="Replace App Store screenshots from repo")
    parser.add_argument("--attach-build", action="store_true", help="Verify and attach --build to App Store versions")
    parser.add_argument("--submit", action="store_true", help="Submit App Store versions via reviewSubmissions API")
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Read-only preview (if no action flags are specified, previews all applicable stages)",
    )
    parser.add_argument(
        "--wait",
        type=int,
        default=300,
        help="Seconds to wait for screenshot processing or submission cancellation (default: 300)",
    )
    args = parser.parse_args()

    any_action = (
        args.cancel_existing
        or args.update_metadata
        or args.update_screenshots
        or args.attach_build
        or args.submit
    )
    if not any_action and not args.dry_run:
        parser.error(
            "Specify at least one action (--cancel-existing, --update-metadata, --update-screenshots, "
            "--attach-build, --submit) or --dry-run."
        )

    do_cancel = args.cancel_existing
    do_metadata = args.update_metadata or (args.dry_run and not any_action)
    do_screenshots = args.update_screenshots or (args.dry_run and not any_action)
    do_attach = args.attach_build or (args.dry_run and not any_action and bool(args.build))
    do_submit = args.submit or (args.dry_run and not any_action)

    if args.attach_build and not args.build:
        parser.error("--attach-build requires --build <N>.")

    try:
        issuer_id, key_id, key_path, explicit_app_id, bundle_id = resolve_credentials(args)
        local_meta = read_local_metadata(args.locale)

        print(
            f"Mode: {'DRY-RUN (read-only)' if args.dry_run else 'LIVE'} | "
            f"Platforms: {', '.join(args.platforms)} | Version: {args.version} | Locale: {args.locale}"
        )
        print("Credentials: issuer_id=PRESENT key_id=PRESENT key_file=PRESENT")

        client = ASCClient(issuer_id=issuer_id, key_id=key_id, key_path=key_path, dry_run=args.dry_run)
        app = find_app(client, explicit_app_id, bundle_id)
        app_id = app["id"]

        check_app_wide_prerequisites(client, app, local_meta, args.locale)

        for platform in args.platforms:
            print(f"\n==================== {platform} ====================")
            bundle = get_version_bundle(client, app_id, platform, args.version)

            if do_cancel:
                bundle = handle_cancel_existing(
                    client=client,
                    app_id=app_id,
                    platform=platform,
                    bundle=bundle,
                    version_string=args.version,
                    wait_seconds=args.wait,
                    dry_run=args.dry_run,
                )

            if do_metadata:
                handle_metadata(
                    client=client,
                    platform=platform,
                    bundle=bundle,
                    local_meta=local_meta,
                    locale=args.locale,
                    release_type=args.release_type,
                    dry_run=args.dry_run,
                )

            if do_screenshots:
                handle_screenshots(
                    client=client,
                    platform=platform,
                    bundle=bundle,
                    locale=args.locale,
                    wait_seconds=args.wait,
                    dry_run=args.dry_run,
                )

            if do_attach:
                assert args.build is not None
                handle_attach_build(
                    client=client,
                    app_id=app_id,
                    platform=platform,
                    bundle=bundle,
                    build_number=args.build,
                    expected_version=args.version,
                    dry_run=args.dry_run,
                )

            if do_submit:
                # Re-fetch fresh version bundle if live mutations ran prior to submit.
                if not args.dry_run and (do_metadata or do_screenshots or do_attach):
                    bundle = get_version_bundle(client, app_id, platform, args.version)
                handle_submit(
                    client=client,
                    app_id=app_id,
                    platform=platform,
                    bundle=bundle,
                    locale=args.locale,
                    expected_build=args.build,
                    dry_run=args.dry_run,
                )

        print("\nDone.")
        return 0
    except Exception as exc:
        print(f"\nError: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
