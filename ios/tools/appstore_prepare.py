#!/usr/bin/env python3
"""Get an App Store version ready for review, without submitting it.

  1. Finds the editable iOS version (or creates one) and sets its version string.
  2. Attaches the build, sets a manual release, and turns on phased release.
  3. Fills App Review Information: contact, demo sign-in name, notes.
     The demo password is never handled here; type it in App Store Connect.
  4. Prints what App Store Connect still needs before "Add for Review".

This never submits anything for review and never releases anything.

Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH, BUNDLE_ID, VERSION, BUILD_NUMBER,
     CONTACT_FIRST_NAME, CONTACT_LAST_NAME, CONTACT_PHONE, CONTACT_EMAIL,
     DEMO_ACCOUNT_NAME, REVIEW_NOTES.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from testflight_distribute import call, mask, must  # noqa: E402

EDITABLE = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED",
            "METADATA_REJECTED", "INVALID_BINARY"}


def env(name):
    return os.environ.get(name, "").strip()


def main():
    bundle, version, number = env("BUNDLE_ID"), env("VERSION"), env("BUILD_NUMBER")
    if not (version and number):
        sys.exit("VERSION and BUILD_NUMBER are required")
    app = must("GET", f"/apps?filter[bundleId]={bundle}&limit=1")["data"]
    if not app:
        sys.exit(f"No app with bundle id {bundle}")
    app_id = app[0]["id"]

    builds = must("GET", f"/builds?filter[app]={app_id}&filter[version]={number}"
                         f"&filter[preReleaseVersion.version]={version}&limit=1")["data"]
    if not builds:
        sys.exit(f"No build {number} for version {version}")
    build = builds[0]
    if build["attributes"].get("processingState") != "VALID":
        sys.exit(f"Build {number} is {build['attributes'].get('processingState')}, not VALID")

    # 1. The version record
    versions = must("GET", f"/apps/{app_id}/appStoreVersions?filter[platform]=IOS&limit=20")["data"]
    for v in versions:
        a = v["attributes"]
        print(f"Existing version {a['versionString']}: {a.get('appStoreState')}")
    live = next((v for v in versions if v["attributes"]["versionString"] == version), None)
    if live and live["attributes"].get("appStoreState") not in EDITABLE:
        sys.exit(f"Version {version} is {live['attributes'].get('appStoreState')}; it cannot be edited now.")
    ver = live or next((v for v in versions if v["attributes"].get("appStoreState") in EDITABLE), None)
    if ver is None:
        ver = must("POST", "/appStoreVersions", {"data": {
            "type": "appStoreVersions",
            "attributes": {"platform": "IOS", "versionString": version, "releaseType": "MANUAL"},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}}}})["data"]
        print(f"Created version {version}")
    ver_id = ver["id"]

    # 2. Version string, manual release, build
    must("PATCH", f"/appStoreVersions/{ver_id}", {"data": {
        "type": "appStoreVersions", "id": ver_id,
        "attributes": {"versionString": version, "releaseType": "MANUAL"},
        "relationships": {"build": {"data": {"type": "builds", "id": build["id"]}}}}})
    print(f"Version {version}: build {number} attached, release set to manual")

    status, phased = call("GET", f"/appStoreVersions/{ver_id}/appStoreVersionPhasedRelease")
    if status == 200 and phased.get("data"):
        print("Phased release: already on")
    else:
        must("POST", "/appStoreVersionPhasedReleases", {"data": {
            "type": "appStoreVersionPhasedReleases",
            "attributes": {"phasedReleaseState": "INACTIVE"},
            "relationships": {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": ver_id}}}}})
        print("Phased release: on (starts when you release)")

    # 3. App Review Information
    given = {
        "contactFirstName": env("CONTACT_FIRST_NAME"), "contactLastName": env("CONTACT_LAST_NAME"),
        "contactPhone": env("CONTACT_PHONE"), "contactEmail": env("CONTACT_EMAIL"),
        "demoAccountName": env("DEMO_ACCOUNT_NAME"), "notes": env("REVIEW_NOTES"),
    }
    attrs = {k: v for k, v in given.items() if v}
    if attrs.get("demoAccountName"):
        attrs["demoAccountRequired"] = True
    _, detail = call("GET", f"/appStoreVersions/{ver_id}/appStoreReviewDetail")
    rd = detail.get("data") or {}
    if attrs:
        if rd.get("id"):
            must("PATCH", f"/appStoreReviewDetails/{rd['id']}", {"data": {
                "type": "appStoreReviewDetails", "id": rd["id"], "attributes": attrs}})
        else:
            rd = must("POST", "/appStoreReviewDetails", {"data": {
                "type": "appStoreReviewDetails", "attributes": attrs,
                "relationships": {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": ver_id}}}}})["data"]
    shown = {k: (mask(v) if k in ("contactPhone", "contactEmail") else "set" if k == "notes" else v)
             for k, v in attrs.items()}
    print("App Review Information:", shown or "nothing given")
    _, detail = call("GET", f"/appStoreVersions/{ver_id}/appStoreReviewDetail")
    review = (detail.get("data") or {}).get("attributes") or {}

    # 4. What is still missing
    todo = []
    if review.get("demoAccountRequired") and not review.get("demoAccountPassword"):
        todo.append("App Review Information: type the demo password (the Firebase test code)")
    locs = must("GET", f"/appStoreVersions/{ver_id}/appStoreVersionLocalizations")["data"]
    if not locs:
        todo.append("No listing language yet: add the description, keywords and support URL")
    for loc in locs:
        a, name = loc["attributes"], loc["attributes"]["locale"]
        for field in ("description", "keywords", "supportUrl"):
            if not a.get(field):
                todo.append(f"{name}: {field} is empty")
        sets = must("GET", f"/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")["data"]
        counts = {}
        for s in sets:
            shots = must("GET", f"/appScreenshotSets/{s['id']}/appScreenshots")["data"]
            counts[s["attributes"]["screenshotDisplayType"]] = len(shots)
        print(f"{name} screenshots: {counts or 'none'}")
        if not any(k.startswith("APP_IPHONE_6") and n for k, n in counts.items()):
            todo.append(f"{name}: iPhone 6.9\"/6.7\" screenshots missing")
        if not any(k.startswith("APP_IPAD_PRO") and "129" in k and n for k, n in counts.items()):
            todo.append(f"{name}: iPad 13\" screenshots missing (the app runs on iPad)")

    # The app info being edited: the one not yet live, else the only one.
    infos = must("GET", f"/apps/{app_id}/appInfos")["data"]
    live_states = {"READY_FOR_SALE", "READY_FOR_DISTRIBUTION"}
    info = next((i for i in infos if (i["attributes"].get("state") or i["attributes"].get("appStoreState"))
                 not in live_states), infos[0] if infos else None)
    if info:
        _, cat = call("GET", f"/appInfos/{info['id']}/primaryCategory")
        print("Primary category:", (cat.get("data") or {}).get("id") or "not set")
        if not cat.get("data"):
            todo.append("App Information: primary category is not set")
        _, age = call("GET", f"/appInfos/{info['id']}/ageRatingDeclaration")
        aa = (age.get("data") or {}).get("attributes") or {}
        answered = any(v not in (None, "") for v in aa.values())
        print("Age rating questionnaire:", "answered" if answered else "not answered")
        if not answered:
            todo.append("App Information: age rating questionnaire not answered")

    print("\nStill to do in App Store Connect before 'Add for Review':")
    for t in todo or ["nothing the API can see"]:
        print(" -", t)
    print(" - App Privacy labels, pricing and availability: check by hand (not readable through this API)")


if __name__ == "__main__":
    main()
