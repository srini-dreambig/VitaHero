#!/usr/bin/env python3
"""Hand an uploaded build to TestFlight testers through the App Store Connect API.

  1. Waits until Apple has finished processing the build.
  2. Sets the "What to test" note.
  3. Adds the build to every internal group that does not get builds automatically.
  4. Adds it to the external group (created, empty, if it does not exist yet) and
     submits it for Beta App Review. External testers get it once Apple approves.

This never submits anything for App Store review and never adds or removes testers.

Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH (the .p8), BUNDLE_ID,
     BUILD_NUMBER (empty = newest upload), EXTERNAL_GROUP, WHATS_NEW,
     SKIP_EXTERNAL ("true" = internal only).
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

import jwt  # PyJWT[crypto]

API = "https://api.appstoreconnect.apple.com/v1"


def token():
    with open(os.environ["ASC_KEY_PATH"]) as f:
        key = f.read()
    now = int(time.time())
    return jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1100, "aud": "appstoreconnect-v1"},
        key, algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"},
    )


def call(method, path, body=None, ok=(200, 201, 204)):
    url = path if path.startswith("http") else API + path
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None)
    req.add_header("Authorization", "Bearer " + token())
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read()
        data = json.loads(raw) if raw else {}
        if e.code in ok:
            return e.code, data
        return e.code, data


def must(method, path, body=None):
    status, data = call(method, path, body)
    if status >= 300:
        details = "; ".join(x.get("detail") or x.get("title", "") for x in data.get("errors", []))
        sys.exit(f"{method} {path.split('?')[0]} failed ({status}): {details}")
    return data


def mask(v):
    v = str(v or "")
    return v[:2] + "…" + v[-2:] if len(v) > 5 else "…"


def fill_test_information(app_id):
    """Fill TestFlight Test Information from what the App Store listing already
    has: the App Review contact and demo sign-in, the description, and the
    privacy policy link. Only empty fields are filled; nothing is invented."""
    versions = must("GET", f"/apps/{app_id}/appStoreVersions?limit=10")["data"]
    review, description = {}, ""
    for v in versions:
        _, r = call("GET", f"/appStoreVersions/{v['id']}/appStoreReviewDetail")
        a = (r.get("data") or {}).get("attributes") or {}
        if not review and a.get("contactEmail"):
            review = a
        if not description:
            locs = must("GET", f"/appStoreVersions/{v['id']}/appStoreVersionLocalizations")["data"]
            loc = next((l for l in locs if l["attributes"]["locale"].startswith("en")), locs[0] if locs else None)
            description = ((loc or {}).get("attributes") or {}).get("description") or ""
        if review and description:
            break

    privacy = ""
    for info in must("GET", f"/apps/{app_id}/appInfos")["data"]:
        for l in must("GET", f"/appInfos/{info['id']}/appInfoLocalizations")["data"]:
            privacy = privacy or (l["attributes"].get("privacyPolicyUrl") or "")

    # Contact and demo sign-in
    _, detail = call("GET", f"/apps/{app_id}/betaAppReviewDetail")
    bd = detail.get("data") or {}
    have = bd.get("attributes") or {}
    keys = ("contactFirstName", "contactLastName", "contactPhone", "contactEmail",
            "demoAccountName", "demoAccountPassword", "demoAccountRequired", "notes")
    patch = {k: review[k] for k in keys if review.get(k) not in (None, "") and not have.get(k)}
    # A contact given to the workflow wins over anything copied or stored.
    given = {"contactFirstName": os.environ.get("CONTACT_FIRST_NAME", ""),
             "contactLastName": os.environ.get("CONTACT_LAST_NAME", ""),
             "contactPhone": os.environ.get("CONTACT_PHONE", ""),
             "contactEmail": os.environ.get("CONTACT_EMAIL", "")}
    given = {k: v.strip() for k, v in given.items() if v.strip()}
    patch.update(given)
    if given.get("contactEmail"):
        review = {**review, "contactEmail": given["contactEmail"]}
    if patch and bd.get("id"):
        must("PATCH", f"/betaAppReviewDetails/{bd['id']}",
             {"data": {"type": "betaAppReviewDetails", "id": bd["id"], "attributes": patch}})
    shown = {k: (mask(v) if k in ("contactPhone", "contactEmail", "demoAccountName") else
                 "set" if k in ("demoAccountPassword", "notes") else v) for k, v in patch.items()}
    print("Review contact filled from App Review details:", shown or "nothing new")

    # Beta app description, feedback email, privacy link
    locs = must("GET", f"/apps/{app_id}/betaAppLocalizations")["data"]
    mine = next((l for l in locs if l["attributes"]["locale"].startswith("en")), None)
    cur = (mine or {}).get("attributes") or {}
    attrs = {}
    if description and not cur.get("description"):
        attrs["description"] = description[:4000]
    if review.get("contactEmail") and not cur.get("feedbackEmail"):
        attrs["feedbackEmail"] = review["contactEmail"]
    if privacy and not cur.get("privacyPolicyUrl"):
        attrs["privacyPolicyUrl"] = privacy
    if attrs:
        if mine:
            must("PATCH", f"/betaAppLocalizations/{mine['id']}",
                 {"data": {"type": "betaAppLocalizations", "id": mine["id"], "attributes": attrs}})
        else:
            must("POST", "/betaAppLocalizations", {"data": {
                "type": "betaAppLocalizations", "attributes": {"locale": "en-US", **attrs},
                "relationships": {"app": {"data": {"type": "apps", "id": app_id}}}}})
    print("Beta description/feedback/privacy filled:", sorted(attrs) or "nothing new")
    if not review:
        print("::warning::No App Review contact found on any App Store version; fill the contact by hand.")
    if not description:
        print("::warning::No App Store description found; write the beta description by hand.")


def report_status(app_id, build_id, version):
    """Read-only: where the build stands with Beta App Review and testers."""
    _, sub = call("GET", f"/betaAppReviewSubmissions?filter[build]={build_id}")
    for s in sub.get("data") or []:
        a = s["attributes"]
        print(f"Build {version} Beta App Review: {a.get('betaReviewState')} "
              f"(submitted {a.get('submittedDate') or '?'})")
    if not sub.get("data"):
        print(f"Build {version}: no Beta App Review submission found")
    _, state = call("GET", f"/builds/{build_id}/buildBetaDetail")
    a = (state.get("data") or {}).get("attributes", {})
    print(f"Internal: {a.get('internalBuildState')}  External: {a.get('externalBuildState')}")
    for g in must("GET", f"/apps/{app_id}/betaGroups?limit=200")["data"]:
        ga = g["attributes"]
        _, testers = call("GET", f"/betaGroups/{g['id']}/betaTesters?limit=200&fields[betaTesters]=state")
        kind = "internal" if ga.get("isInternalGroup") else "external"
        link = " public link on" if ga.get("publicLinkEnabled") else ""
        print(f"Group '{ga['name']}' ({kind}): {len(testers.get('data') or [])} testers{link}")


def main():
    bundle = os.environ["BUNDLE_ID"]
    app = must("GET", f"/apps?filter[bundleId]={bundle}&limit=1")["data"]
    if not app:
        sys.exit(f"No app with bundle id {bundle}")
    app_id = app[0]["id"]

    number = os.environ.get("BUILD_NUMBER", "").strip()
    query = f"/builds?filter[app]={app_id}&sort=-uploadedDate&limit=1&fields[builds]=version,processingState,expired"
    if number:
        query += f"&filter[version]={number}"

    # Processing usually takes 10-30 minutes after the upload.
    build = None
    for _ in range(90):
        found = must("GET", query)["data"]
        if found:
            build = found[0]
            state = build["attributes"]["processingState"]
            print(f"Build {build['attributes']['version']}: {state}")
            if state == "VALID":
                break
            if state in ("FAILED", "INVALID"):
                sys.exit("Apple could not process this build.")
        else:
            print("Build not visible yet")
        time.sleep(60)
    else:
        sys.exit("Timed out waiting for Apple to process the build.")
    build_id = build["id"]
    version = build["attributes"]["version"]

    if os.environ.get("STATUS_ONLY", "").lower() == "true":
        report_status(app_id, build_id, version)
        return

    # "What to test"
    whats_new = os.environ.get("WHATS_NEW", "").strip()
    if whats_new:
        locs = must("GET", f"/builds/{build_id}/betaBuildLocalizations")["data"]
        mine = next((l for l in locs if l["attributes"]["locale"] == "en-US"), None)
        if mine:
            must("PATCH", f"/betaBuildLocalizations/{mine['id']}",
                 {"data": {"type": "betaBuildLocalizations", "id": mine["id"], "attributes": {"whatsNew": whats_new}}})
        else:
            must("POST", "/betaBuildLocalizations", {"data": {
                "type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": whats_new},
                "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
        print("Set the 'What to test' note")

    groups = must("GET", f"/apps/{app_id}/betaGroups?limit=200")["data"]
    link = {"data": [{"type": "builds", "id": build_id}]}

    for g in groups:
        a = g["attributes"]
        if not a.get("isInternalGroup"):
            continue
        if a.get("hasAccessToAllBuilds"):
            print(f"Internal group '{a['name']}': gets every build automatically")
            continue
        must("POST", f"/betaGroups/{g['id']}/relationships/builds", link)
        print(f"Internal group '{a['name']}': build {version} added")

    if os.environ.get("SKIP_EXTERNAL", "").lower() == "true":
        return

    name = os.environ.get("EXTERNAL_GROUP", "").strip() or "vitahero-external-testers"
    ext = next((g for g in groups if not g["attributes"].get("isInternalGroup") and g["attributes"]["name"] == name), None)
    if not ext:
        ext = must("POST", "/betaGroups", {"data": {
            "type": "betaGroups", "attributes": {"name": name},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}}}})["data"]
        print(f"Created external group '{name}' (no testers in it yet)")
    must("POST", f"/betaGroups/{ext['id']}/relationships/builds", link)
    print(f"External group '{name}': build {version} added")

    if os.environ.get("FILL_TEST_INFO", "").lower() == "true":
        fill_test_information(app_id)

    # Beta App Review needs contact details on the app; say what is missing.
    _, detail = call("GET", f"/apps/{app_id}/betaAppReviewDetail")
    d = (detail.get("data") or {}).get("attributes", {})
    missing = [k for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail") if not d.get(k)]
    if missing:
        print("::warning::Test Information is missing " + ", ".join(missing) +
              ". Fill it in App Store Connect > TestFlight > Test Information.")

    # Adding the build to another group must not try to submit it twice.
    _, prior = call("GET", f"/betaAppReviewSubmissions?filter[build]={build_id}")
    if prior.get("data"):
        state = prior["data"][0]["attributes"].get("betaReviewState")
        print(f"Build {version} is already submitted for Beta App Review: {state}")
        report_status(app_id, build_id, version)
        return

    status, data = call("POST", "/betaAppReviewSubmissions",
                        {"data": {"type": "betaAppReviewSubmissions",
                                  "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
    if status < 300:
        print(f"Build {version} submitted for Beta App Review")
    else:
        details = "; ".join(x.get("detail") or x.get("title", "") for x in data.get("errors", []))
        if status == 409 and "already" in details.lower():
            print(f"Build {version} is already in Beta App Review")
        else:
            sys.exit(f"Beta App Review submission failed ({status}): {details}")

    _, state = call("GET", f"/builds/{build_id}/buildBetaDetail")
    a = (state.get("data") or {}).get("attributes", {})
    print(f"Internal: {a.get('internalBuildState')}  External: {a.get('externalBuildState')}")


if __name__ == "__main__":
    main()
