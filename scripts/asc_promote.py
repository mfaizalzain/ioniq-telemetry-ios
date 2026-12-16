#!/usr/bin/env python3
"""Inspect an App Store Connect version, or set its notes and submit it for review.

The App Store has no track to repoint — a version record in App Store Connect is
what gets reviewed, and it needs three things before it can be submitted: a build
attached, "What's New" text per localization, and export compliance. This script
does the first two and reports on the third.

    python3 scripts/asc_promote.py state
    python3 scripts/asc_promote.py notes  --version 1.0.12
    python3 scripts/asc_promote.py submit --version 1.0.12 --build 20261203120000

Credentials come from the environment (the same API key the release workflow can
use, so nothing is typed into a shell):

    ASC_API_KEY_ID       the key's identifier (e.g. 363AHNYS4U)
    ASC_API_ISSUER_ID    the team issuer id from App Store Connect -> Users and Access
    ASC_API_KEY_BASE64   the .p8 private key, base64 encoded, or
    ASC_API_KEY_PATH     a path to the .p8 (local use)

Requires `pyjwt` and `cryptography` (pip install pyjwt cryptography) for ES256.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request

BUNDLE_ID = os.environ.get("ASC_BUNDLE_ID", "com.fmz.IoniqTelemetry")
BASE = "https://api.appstoreconnect.apple.com/v1"
AUDIENCE = "appstoreconnect-v1"
# ASC's limit for a "What's New" field; the store silently refuses longer values.
MAX_NOTE_CHARS = 4000


# --- auth ------------------------------------------------------------------

def _key_bytes() -> bytes:
    raw = os.environ.get("ASC_API_KEY_BASE64")
    path = os.environ.get("ASC_API_KEY_PATH")
    if raw:
        return base64.b64decode(raw)
    if path:
        with open(os.path.expanduser(path), "rb") as fh:
            return fh.read()
    sys.exit("Set ASC_API_KEY_BASE64 (base64 of the .p8) or ASC_API_KEY_PATH.")


def token() -> str:
    try:
        import jwt  # PyJWT
    except ImportError as err:
        sys.exit(f"pyjwt and cryptography are required: pip install pyjwt cryptography ({err})")

    key_id = os.environ.get("ASC_API_KEY_ID")
    issuer = os.environ.get("ASC_API_ISSUER_ID")
    if not key_id or not issuer:
        sys.exit("Set ASC_API_KEY_ID and ASC_API_ISSUER_ID.")

    now = int(time.time())
    payload = {"iss": issuer, "iat": now, "exp": now + 900, "aud": AUDIENCE}
    # ES256 is the only algorithm ASC accepts; PyJWT needs `cryptography` for it,
    # which is why that is an explicit dependency rather than an optional extra.
    return jwt.encode(payload, _key_bytes(), algorithm="ES256", headers={"kid": key_id})


# --- http ------------------------------------------------------------------

def call(method: str, path: str, body: dict | None = None, tok: str | None = None) -> dict:
    url = path if path.startswith("http") else f"{BASE}{path}"
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {tok or token()}")
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            payload = resp.read()
            return json.loads(payload) if payload else {}
    except urllib.error.HTTPError as err:
        detail = err.read().decode(errors="replace")
        # ASC errors are a JSON {errors:[{title, detail}]} list; keep it readable.
        try:
            errs = json.loads(detail).get("errors", [])
            detail = "; ".join(f"{e.get('title')}: {e.get('detail')}" for e in errs) or detail
        except json.JSONDecodeError:
            pass
        sys.exit(f"{method} {url}\nHTTP {err.code}: {detail}")


def cmd_signing(_args) -> None:
    """Read-only look at the account's certificates and profiles for this app."""
    certs = call("GET", "/certificates?limit=200&fields[certificates]=name,certificateType,expirationDate")
    print(f"certificates: {len(certs.get('data', []))}")
    for c in certs.get("data", []):
        a = c["attributes"]
        print(f"  {a.get('certificateType')}\t{a.get('name')}\texpires {str(a.get('expirationDate'))[:10]}\tid={c['id']}")
    aid = app_id()
    bundle = call("GET", f"/apps/{aid}/betaAppLocalizations?limit=1", tok=None) if False else None
    profs = call("GET", "/profiles?limit=200&fields[profiles]=name,profileType,profileState,expirationDate")
    print(f"profiles: {len(profs.get('data', []))}")
    for p in profs.get("data", []):
        a = p["attributes"]
        print(f"  {a.get('profileType')}\t{a.get('profileState')}\t{a.get('name')}\texpires {str(a.get('expirationDate'))[:10]}")


def cmd_apps(_args) -> None:
    """Every app this key can see — bundle id, name, id, current version state."""
    data = call("GET", "/apps?limit=200&fields[apps]=name,bundleId")
    for row in data.get("data", []):
        print(f"{row['attributes'].get('bundleId')}\t{row['attributes'].get('name')}\t{row['id']}")
    print(f"total: {len(data.get('data', []))}")


def app_id() -> str:
    data = call("GET", f"/apps?filter[bundleId]={BUNDLE_ID}&limit=1")
    rows = data.get("data", [])
    if not rows:
        sys.exit(f"No App Store app for {BUNDLE_ID} on this key.")
    return rows[0]["id"]


def version(version_string: str | None) -> dict:
    """The editable (or newest) App Store version record for the app."""
    aid = app_id()
    data = call(
        "GET",
        f"/apps/{aid}/appStoreVersions?filter[platform]=IOS&limit=20"
        "&include=build&fields[appStoreVersions]=versionString,appStoreState,releaseType,"
        "createdDate,build",
    )
    rows = data.get("data", [])
    if not rows:
        sys.exit("The app has no App Store version records yet; create one in App Store Connect.")
    if version_string:
        for row in rows:
            if row["attributes"].get("versionString") == version_string:
                return row
        sys.exit(f"No version {version_string}; App Store Connect holds: "
                 + ", ".join(r["attributes"].get("versionString", "?") for r in rows))
    # Default: the one still being prepared, else the highest version string.
    for row in rows:
        state = row["attributes"].get("appStoreState")
        if state in {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"}:
            return row
    def _ver_key(row: dict) -> tuple[int, ...]:
        parts = []
        for p in str(row["attributes"].get("versionString", "")).split("."):
            try:
                parts.append(int(p))
            except ValueError:
                parts.append(0)
        return tuple(parts)

    return sorted(rows, key=_ver_key)[-1]


def localizations(version_id: str) -> list[dict]:
    data = call(
        "GET",
        f"/appStoreVersions/{version_id}/appStoreVersionLocalizations"
        "?fields[appStoreVersionLocalizations]=locale,description,keywords,promotionalText,supportUrl,marketingUrl,whatsNew&limit=50",
    )
    return data.get("data", [])


def build_for(number: str | None) -> dict:
    aid = app_id()
    if number:
        data = call("GET", f"/builds?filter[app]={aid}&filter[version]={number}&limit=1"
                           "&fields[builds]=version,processingState,expired,uploadedDate")
        rows = data.get("data", [])
        if not rows:
            sys.exit(f"No build {number} for the app yet (uploads can take a few minutes to appear).")
        return rows[0]
    data = call("GET", f"/builds?filter[app]={aid}&limit=5&sort=-uploadedDate"
                       "&fields[builds]=version,processingState,expired,uploadedDate")
    rows = [r for r in data.get("data", []) if not r["attributes"].get("expired")]
    if not rows:
        sys.exit("The app has no unexpired builds; upload one with the release workflow first.")
    return rows[0]


# --- notes -----------------------------------------------------------------

def notes_from_args(args) -> dict[str, str]:
    """Notes from --notes-text (inline, `\\n` allowed) or the changelog tree."""
    text = getattr(args, "notes_text", "") or ""
    if text:
        locale = getattr(args, "notes_lang", "") or "en-US"
        rendered = text.replace("\\n", "\n")
        if len(rendered) > MAX_NOTE_CHARS:
            sys.exit(f"--notes-text for {locale} is {len(rendered)} chars (max {MAX_NOTE_CHARS}).")
        return {locale: rendered}
    return read_notes(args.notes_dir)


def read_notes(notes_dir: str) -> dict[str, str]:
    """`en-US/default.txt` (or flat `en-US.txt`) -> {locale: text}."""
    notes: dict[str, str] = {}
    if not os.path.isdir(notes_dir):
        return notes
    for entry in sorted(os.listdir(notes_dir)):
        path = os.path.join(notes_dir, entry)
        if os.path.isdir(path) and os.path.isfile(os.path.join(path, "default.txt")):
            locale, chosen = entry, os.path.join(path, "default.txt")
        elif entry.endswith(".txt") and os.path.isfile(path):
            locale, chosen = entry[: -len(".txt")], path
        else:
            continue
        with open(chosen, encoding="utf-8") as fh:
            text = fh.read().strip()
        if not text:
            continue
        if len(text) > MAX_NOTE_CHARS:
            sys.exit(f"{chosen} is {len(text)} chars; App Store Connect's limit is {MAX_NOTE_CHARS}.")
        notes[locale] = text
    return notes


# --- commands --------------------------------------------------------------

def cmd_state(_args) -> None:
    aid = app_id()
    print(f"app id: {aid} ({BUNDLE_ID})")
    versions = call(
        "GET", f"/apps/{aid}/appStoreVersions?filter[platform]=IOS&limit=20&include=build")
    for row in versions.get("data", []):
        a = row["attributes"]
        linked = (row.get("relationships", {}).get("build", {}).get("data") or {}).get("id")
        build = "-"
        for inc in versions.get("included", []):
            if inc["type"] == "builds" and inc["id"] == linked:
                build = inc["attributes"].get("version", "-")
        print(f"version {a.get('versionString')} state={a.get('appStoreState')} "
              f"releaseType={a.get('releaseType')} build={build} id={row['id']}")
    builds = call("GET", f"/builds?filter[app]={aid}&limit=5&sort=-uploadedDate")
    for b in builds.get("data", []):
        print(f"build {b['attributes'].get('version')} "
              f"processing={b['attributes'].get('processingState')} "
              f"uploaded={b['attributes'].get('uploadedDate')} "
              f"expired={b['attributes'].get('expired')}")
    subs = call("GET", f"/reviewSubmissions?filter[app]={aid}&limit=5")
    for s in subs.get("data", []):
        print(f"reviewSubmission {s['attributes'].get('state')} id={s['id']}")


def cmd_detail(args) -> None:
    """What a version record carries: locales, text fields, screenshot sets."""
    row = version(args.version)
    a = row["attributes"]
    print(f"version {a.get('versionString')} state={a.get('appStoreState')} "
          f"releaseType={a.get('releaseType')} id={row['id']}")
    locs = call(
        "GET",
        f"/appStoreVersions/{row['id']}/appStoreVersionLocalizations"
        "?fields[appStoreVersionLocalizations]=locale,description,keywords,supportUrl,"
        "marketingUrl,promotionalText,whatsNew&limit=50")
    for loc in locs.get("data", []):
        attrs = loc["attributes"]
        fields = {k: (len(v) if isinstance(v, str) else 0)
                  for k, v in attrs.items() if k != "locale"}
        print(f"  {attrs.get('locale')}: {fields}")
        sets = call("GET", f"/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets"
                           "?include=appScreenshots&limit=50")
        for st in sets.get("data", []):
            shots = [i for i in sets.get("included", [])
                     if i["type"] == "appScreenshots"
                     and i["id"] in [r2.get("id") for r2 in
                                     st.get("relationships", {}).get("appScreenshots", {}).get("data", [])]]
            print(f"    set {st['attributes'].get('screenshotDisplayType')}: {len(shots)} shots")


def cmd_dump(args) -> None:
    """Print a version's localization text in full, for translating or diffing."""
    row = version(args.version)
    print(f"version {row['attributes'].get('versionString')} id={row['id']}")
    for loc in localizations(row["id"]):
        print(f"=== {loc['attributes']['locale']} ===")
        for key in ("description", "keywords", "promotionalText", "supportUrl", "marketingUrl", "whatsNew"):
            value = loc["attributes"].get(key) or ""
            print(f"--- {key} ({len(value)} chars) ---")
            print(value)
            print(f"--- end {key} ---")


def cmd_notes(args) -> None:
    row = version(args.version)
    vid, state = row["id"], row["attributes"].get("appStoreState")
    print(f"version {row['attributes'].get('versionString')} state={state}")
    if state not in {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"}:
        sys.exit(f"Version is {state}; 'What's New' is only editable before submission/rejection.")

    notes = read_notes(args.notes_dir)
    if not notes:
        sys.exit(f"No <locale>/default.txt under {args.notes_dir}.")
    locs = {l["attributes"]["locale"]: l for l in localizations(vid)}
    print(f"localizations in ASC: {', '.join(sorted(locs)) or 'none'}")
    if "en-US" not in locs:
        sys.exit("ASC has no en-US localization; refusing to guess the primary locale.")

    missing = [loc for loc in locs if loc not in notes]
    if missing:
        print(f"::warning::No notes for {', '.join(missing)} — those locales keep their current text.")

    for locale, text in notes.items():
        if locale not in locs:
            print(f"::warning::Skipping {locale}: not a localization of this version in ASC.")
            continue
        if args.dry_run:
            print(f"DRY RUN — would set {locale} whatsNew ({len(text)} chars)")
            continue
        call("PATCH", f"/appStoreVersionLocalizations/{locs[locale]['id']}", {
            "data": {
                "type": "appStoreVersionLocalizations",
                "id": locs[locale]["id"],
                "attributes": {"whatsNew": text},
            }
        })
        print(f"set {locale} whatsNew ({len(text)} chars)")

    if args.dry_run:
        return
    for loc in localizations(vid):
        got = loc["attributes"].get("whatsNew") or ""
        print(f"verified {loc['attributes']['locale']}: {len(got)} chars "
              f"{'ok' if got else 'EMPTY'}")


def cmd_submit(args) -> None:
    row = version(args.version)
    vid, vs = row["id"], row["attributes"].get("versionString")
    state = row["attributes"].get("appStoreState")
    print(f"version {vs} state={state}")

    build = build_for(args.build)
    bn = build["attributes"].get("version")
    print(f"build {bn} processing={build['attributes'].get('processingState')}")

    if args.dry_run:
        print(f"DRY RUN — would attach build {bn} to {vs}, then create and submit a review submission.")
        return

    if build["attributes"].get("processingState") != "VALID":
        sys.exit(f"Build {bn} is {build['attributes'].get('processingState')}, not VALID; wait for "
                 "processing to finish (TestFlight shows it) and retry.")

    call("PATCH", f"/appStoreVersions/{vid}/relationships/build",
         {"data": {"type": "builds", "id": build["id"]}})
    print(f"attached build {bn} to version {vs}")

    sub = call("POST", "/reviewSubmissions", {
        "data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"},
                 "relationships": {"app": {"data": {"type": "apps", "id": app_id()}}}}
    })
    sid = sub["data"]["id"]
    call("POST", "/reviewSubmissionItems", {
        "data": {"type": "reviewSubmissionItems",
                 "relationships": {
                     "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sid}},
                     "appStoreVersion": {"data": {"type": "appStoreVersions", "id": vid}},
                 }}
    })
    call("PATCH", f"/reviewSubmissions/{sid}", {
        "data": {"type": "reviewSubmissions", "id": sid, "attributes": {"submitted": True}}
    })
    print(f"submitted reviewSubmission {sid} for {vs} (build {bn})")

    after = version(vs)["attributes"]
    print(f"verified: version {after.get('versionString')} state={after.get('appStoreState')}")


# --- release: create a version record and submit it -------------------------

def _screenshot_bytes(shot: dict) -> bytes:
    """Download an existing screenshot through its public Apple CDN template URL."""
    asset = shot["attributes"].get("imageAsset") or {}
    template = asset.get("templateUrl")
    if not template:
        sys.exit(f"screenshot {shot['id']} has no imageAsset.templateUrl")
    file_name = str(shot["attributes"].get("fileName") or "screenshot.png")
    ext = os.path.splitext(file_name)[1].lstrip(".").lower() or "png"
    url = (
        template
        .replace("{w}", str(asset.get("width", 0)))
        .replace("{h}", str(asset.get("height", 0)))
        .replace("{f}", ext)
    )
    req = urllib.request.Request(url)
    with urllib.request.urlopen(req, timeout=180) as resp:
        return resp.read()


def _upload_screenshot(loc_id: str, shot: dict, data: bytes, tok: str) -> None:
    """POST the reservation, PUT the bytes, then PATCH uploaded=true."""
    created = call("POST", "/appScreenshots", {
        "data": {"type": "appScreenshots",
                 "attributes": {"fileName": shot["attributes"]["fileName"], "fileSize": len(data)},
                 "relationships": {"appScreenshotSet": {"data": {"type": "appScreenshotSets", "id": loc_id}}}}
    }, tok)["data"]
    for op in created["attributes"].get("uploadOperations", []):
        chunk = data[op.get("offset", 0): op.get("offset", 0) + op["length"]]
        req = urllib.request.Request(op["url"], data=chunk, method=op.get("method", "PUT"))
        for h in op.get("requestHeaders", []):
            req.add_header(h["name"], h["value"])
        with urllib.request.urlopen(req, timeout=300) as resp:
            resp.read()
    checksum = hashlib.md5(data).hexdigest()
    call("PATCH", f"/appScreenshots/{created['id']}", {
        "data": {"type": "appScreenshots", "id": created["id"],
                 "attributes": {"uploaded": True, "sourceFileChecksum": checksum}}
    }, tok)


def cmd_release(args) -> None:
    """Create a version record cloned from an older one, then attach + submit.

    An App Store version is not created by uploading a build: the record, its
    localizations, its screenshots and its review contact details all have to
    exist before a build can be submitted against it. Every step is idempotent —
    a half-built version from a failed run is completed rather than duplicated.

    Note ASC creates the primary locale's localization with the version, so the
    clone PATCHes it instead of POSTing a duplicate (which 409s).
    """
    tok = token()
    aid = app_id()
    src_version = version(args.from_version)
    src_id = src_version["id"]
    target = args.version
    print(f"cloning {src_version['attributes'].get('versionString')} -> {target}")

    vid = None
    for row in call("GET", f"/apps/{aid}/appStoreVersions?filter[platform]=IOS&limit=20",
                    tok=tok)["data"]:
        if row["attributes"].get("versionString") == target:
            vid = row["id"]
            print(f"version {target} exists: state={row['attributes'].get('appStoreState')} id={vid}")

    src_locs = localizations(src_id)
    src_sets: dict[str, tuple[dict, list[dict]]] = {}
    for loc in src_locs:
        sets = call("GET", f"/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets"
                           "?include=appScreenshots&limit=50", tok=tok)
        for st in sets.get("data", []):
            shot_ids = {
                r2.get("id")
                for r2 in st.get("relationships", {}).get("appScreenshots", {}).get("data", [])
            }
            src_sets[f"{loc['attributes']['locale']}|{st['attributes'].get('screenshotDisplayType')}"] = (
                st,
                [i for i in sets.get("included", []) if i["type"] == "appScreenshots" and i["id"] in shot_ids],
            )

    if args.dry_run:
        print(f"DRY RUN — version {target}: {len(src_locs)} localization(s) "
              f"{[l['attributes']['locale'] for l in src_locs]}")
        for key, (st, shots) in src_sets.items():
            print(f"  would copy {len(shots)} screenshots of {st['attributes'].get('screenshotDisplayType')}")
        print("  then: What's New from the changelog, attach the build, submit for review")
        return

    notes = notes_from_args(args)
    if not notes:
        sys.exit(f"No <locale>/default.txt under {args.notes_dir} and no --notes-text.")

    if vid is None:
        vid = call("POST", "/appStoreVersions", {
            "data": {"type": "appStoreVersions",
                     "attributes": {"platform": "IOS", "versionString": target,
                                    "releaseType": "AFTER_APPROVAL"},
                     "relationships": {"app": {"data": {"type": "apps", "id": aid}}}}
        }, tok)["data"]["id"]
        print(f"created version {target} id={vid}")

    target_locs = {l["attributes"]["locale"]: l for l in localizations(vid)}
    for loc in src_locs:
        locale = loc["attributes"]["locale"]
        attrs = {k: v for k, v in loc["attributes"].items()
                 if k not in {"locale", "whatsNew"} and v not in (None, "")}
        if locale in target_locs:
            tgt = target_locs[locale]
            call("PATCH", f"/appStoreVersionLocalizations/{tgt['id']}", {
                "data": {"type": "appStoreVersionLocalizations", "id": tgt["id"], "attributes": attrs}
            }, tok)
            print(f"  localization {locale}: text fields copied into the existing record")
        else:
            tgt = call("POST", "/appStoreVersionLocalizations", {
                "data": {"type": "appStoreVersionLocalizations",
                         "attributes": {"locale": locale, **attrs},
                         "relationships": {"appStoreVersion":
                                           {"data": {"type": "appStoreVersions", "id": vid}}}}
            }, tok)["data"]
            print(f"  localization {locale}: created")

        have = call("GET", f"/appStoreVersionLocalizations/{tgt['id']}/appScreenshotSets"
                           "?include=appScreenshots&limit=50", tok=tok)
        have_by_type = {st["attributes"].get("screenshotDisplayType"): st for st in have.get("data", [])}
        for key, (st, shots) in src_sets.items():
            set_locale, dtype = key.split("|", 1)
            if set_locale != locale:
                continue
            existing = have_by_type.get(dtype)
            if existing:
                existing_ids = {
                    r2.get("id")
                    for r2 in existing.get("relationships", {}).get("appScreenshots", {}).get("data", [])
                }
                count = len([
                    i for i in have.get("included", [])
                    if i["type"] == "appScreenshots" and i["id"] in existing_ids
                ])
                if count >= len(shots):
                    print(f"  {dtype}: {count} screenshots already present, skipping")
                    continue
                set_id = existing["id"]
            else:
                set_id = call("POST", "/appScreenshotSets", {
                    "data": {"type": "appScreenshotSets", "attributes": {"screenshotDisplayType": dtype},
                             "relationships": {"appStoreVersionLocalization":
                                               {"data": {"type": "appStoreVersionLocalizations",
                                                         "id": tgt["id"]}}}}
                }, tok)["data"]["id"]
            for shot in shots:
                _upload_screenshot(set_id, shot, _screenshot_bytes(shot), tok)
            print(f"  {dtype}: copied {len(shots)} screenshots")

    existing_detail = call("GET", f"/appStoreVersions/{vid}/appStoreReviewDetail", tok=tok).get("data")
    if existing_detail:
        print("  review contact details already present")
    else:
        src_detail = call("GET", f"/appStoreVersions/{src_id}/appStoreReviewDetail", tok=tok).get("data")
        if src_detail:
            attrs = {k: v for k, v in src_detail["attributes"].items()
                     if k != "demoAccountPassword" and v not in (None, "")}
            try:
                call("POST", "/appStoreReviewDetails", {
                    "data": {"type": "appStoreReviewDetails", "attributes": attrs,
                             "relationships": {"appStoreVersion":
                                               {"data": {"type": "appStoreVersions", "id": vid}}}}
                }, tok)
                print("  review contact details copied")
            except SystemExit as err:
                print(f"::warning::review details not copied ({err})")

    for loc in localizations(vid):
        locale = loc["attributes"]["locale"]
        if locale not in notes:
            print(f"::warning::no notes for {locale}; leaving its current text")
            continue
        call("PATCH", f"/appStoreVersionLocalizations/{loc['id']}", {
            "data": {"type": "appStoreVersionLocalizations", "id": loc["id"],
                     "attributes": {"whatsNew": notes[locale]}}
        }, tok)
        print(f"set {locale} whatsNew ({len(notes[locale])} chars)")

    build = build_for(args.build)
    if build["attributes"].get("processingState") != "VALID":
        sys.exit(f"build {build['attributes'].get('version')} is not VALID yet")
    call("PATCH", f"/appStoreVersions/{vid}/relationships/build",
         {"data": {"type": "builds", "id": build["id"]}}, tok)
    print(f"attached build {build['attributes'].get('version')}")

    state = version(target)["attributes"].get("appStoreState")
    if state in {"WAITING_FOR_REVIEW", "IN_REVIEW", "PENDING_DEVELOPER_RELEASE", "READY_FOR_SALE"}:
        print(f"already {state}; not submitting again")
        return

    sub = call("POST", "/reviewSubmissions", {
        "data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"},
                 "relationships": {"app": {"data": {"type": "apps", "id": aid}}}}
    }, tok)["data"]
    call("POST", "/reviewSubmissionItems", {
        "data": {"type": "reviewSubmissionItems",
                 "relationships": {
                     "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sub["id"]}},
                     "appStoreVersion": {"data": {"type": "appStoreVersions", "id": vid}}}}
    }, tok)
    call("PATCH", f"/reviewSubmissions/{sub['id']}", {
        "data": {"type": "reviewSubmissions", "id": sub["id"], "attributes": {"submitted": True}}
    }, tok)
    print(f"submitted reviewSubmission {sub['id']} for {target}")

    after = version(target)["attributes"]
    print(f"verified: {after.get('versionString')} state={after.get('appStoreState')} "
          f"releaseType={after.get('releaseType')}")


def cmd_replace(args) -> None:
    """Cancel an active IN_REVIEW/WAITING_FOR_REVIEW submission, update that version
    record to --version (keeping all screenshots/metadata), set What's New, attach
    --build, and submit for review."""
    tok = token()
    aid = app_id()
    target = args.version
    if not target:
        sys.exit("--version is required for replace.")

    subs = call(
        "GET",
        f"/apps/{aid}/reviewSubmissions?filter[state]=WAITING_FOR_REVIEW,IN_REVIEW,READY_FOR_REVIEW&limit=10",
        tok=tok,
    ).get("data", [])
    print(f"active reviewSubmissions to cancel: {len(subs)}")
    for s in subs:
        print(f"  submission {s['id']} state={s['attributes'].get('state')}")

    notes = notes_from_args(args)
    if not notes:
        sys.exit(f"No <locale>/default.txt under {args.notes_dir} and no --notes-text.")

    build = build_for(args.build)
    if build["attributes"].get("processingState") != "VALID":
        sys.exit(f"build {build['attributes'].get('version')} is not VALID yet")

    if args.dry_run:
        print(f"DRY RUN — would cancel {len(subs)} submission(s), set versionString={target}, "
              f"update What's New ({list(notes.keys())}), attach build {build['attributes'].get('version')}, and submit.")
        return

    for s in subs:
        call("PATCH", f"/reviewSubmissions/{s['id']}", {
            "data": {"type": "reviewSubmissions", "id": s["id"], "attributes": {"canceled": True}}
        }, tok)
        print(f"canceled reviewSubmission {s['id']}")

    # Poll briefly until the pulled version transitions to an editable state.
    editable_states = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"}
    ver = None
    for _ in range(12):
        rows = call(
            "GET",
            f"/apps/{aid}/appStoreVersions?filter[platform]=IOS&limit=20"
            "&fields[appStoreVersions]=versionString,appStoreState,releaseType",
            tok=tok,
        ).get("data", [])
        ver = next((r for r in rows if r["attributes"].get("appStoreState") in editable_states), None)
        if ver is not None:
            break
        time.sleep(3)

    if ver is None:
        sys.exit("No editable App Store version found after canceling active review submission.")

    vid = ver["id"]
    old_ver = ver["attributes"].get("versionString")
    print(f"editable version id={vid} version={old_ver} state={ver['attributes'].get('appStoreState')}")

    if old_ver != target:
        call("PATCH", f"/appStoreVersions/{vid}", {
            "data": {"type": "appStoreVersions", "id": vid, "attributes": {"versionString": target}}
        }, tok)
        print(f"updated versionString {old_ver} -> {target}")

    for loc in localizations(vid):
        locale = loc["attributes"]["locale"]
        if locale not in notes:
            print(f"::warning::no notes for {locale}; leaving its current text")
            continue
        call("PATCH", f"/appStoreVersionLocalizations/{loc['id']}", {
            "data": {"type": "appStoreVersionLocalizations", "id": loc["id"],
                     "attributes": {"whatsNew": notes[locale]}}
        }, tok)
        print(f"set {locale} whatsNew ({len(notes[locale])} chars)")

    call("PATCH", f"/appStoreVersions/{vid}/relationships/build",
         {"data": {"type": "builds", "id": build["id"]}}, tok)
    print(f"attached build {build['attributes'].get('version')}")

    sub = call("POST", "/reviewSubmissions", {
        "data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"},
                 "relationships": {"app": {"data": {"type": "apps", "id": aid}}}}
    }, tok)["data"]
    call("POST", "/reviewSubmissionItems", {
        "data": {"type": "reviewSubmissionItems",
                 "relationships": {
                     "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sub["id"]}},
                     "appStoreVersion": {"data": {"type": "appStoreVersions", "id": vid}}}}
    }, tok)
    call("PATCH", f"/reviewSubmissions/{sub['id']}", {
        "data": {"type": "reviewSubmissions", "id": sub["id"], "attributes": {"submitted": True}}
    }, tok)
    print(f"submitted reviewSubmission {sub['id']} for {target}")

    after = version(target)["attributes"]
    print(f"verified: {after.get('versionString')} state={after.get('appStoreState')} "
          f"releaseType={after.get('releaseType')}")


def main() -> None:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("apps", help="list every app the key can see").set_defaults(func=cmd_apps)

    sub.add_parser("signing", help="list the account's signing certs and profiles").set_defaults(
        func=cmd_signing)

    sub.add_parser("state", help="print versions, builds and review submissions").set_defaults(
        func=cmd_state)

    p = sub.add_parser("detail", help="print a version's locales, text fields and screenshots")
    p.add_argument("--version", default="", help="marketing version; default = the editable one")
    p.set_defaults(func=cmd_detail)

    p = sub.add_parser("dump", help="print every localization's text in full")
    p.add_argument("--version", default="", help="marketing version; default = the editable one")
    p.set_defaults(func=cmd_dump)

    p = sub.add_parser("notes", help="set 'What's New' from the changelog tree")
    p.add_argument("--version", default="", help="marketing version; default = the editable one")
    p.add_argument("--notes-dir", default="store_assets/changelogs")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(func=cmd_notes)

    p = sub.add_parser("release",
                       help="create a version cloned from an older one, attach a build, submit")
    p.add_argument("--version", required=True, help="the version to create, e.g. 1.0.12")
    p.add_argument("--from-version", required=True,
                   help="the version whose metadata/screenshots to clone, e.g. 1.0.3")
    p.add_argument("--build", default="", help="build number; default = newest unexpired")
    p.add_argument("--notes-dir", default="store_assets/changelogs")
    p.add_argument("--notes-text", default="",
                   help="inline What's New (use \\n for newlines); overrides --notes-dir")
    p.add_argument("--notes-lang", default="en-US", help="locale for --notes-text")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(func=cmd_release)

    p = sub.add_parser("submit", help="attach a build and submit the version for review")
    p.add_argument("--version", default="", help="marketing version; default = the editable one")
    p.add_argument("--build", default="", help="build number; default = newest unexpired")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(func=cmd_submit)

    p = sub.add_parser("replace", help="cancel active review, update version string/notes/build, resubmit")
    p.add_argument("--version", required=True, help="new marketing version, e.g. 1.0.15")
    p.add_argument("--build", default="", help="build number; default = newest unexpired")
    p.add_argument("--notes-dir", default="store_assets/changelogs")
    p.add_argument("--notes-text", default="",
                   help="inline What's New (use \\n for newlines); overrides --notes-dir")
    p.add_argument("--notes-lang", default="en-US", help="locale for --notes-text")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(func=cmd_replace)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
