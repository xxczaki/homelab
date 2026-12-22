#!/usr/bin/env python3
"""Finds known vulnerabilities in what this repository deploys.

scan    Lists the images of every app, scans them with Grype, reads the security
        advisories of the projects in security-scan.json, and writes findings.json.
notify  Posts the findings that weren't there on the last run to Discord.

Grype doesn't know about advisories that only exist in a project's own GitHub
repository, which is where Argo CD and Pi-hole publish most of theirs.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NIXOS = ROOT / "nixos"
FINDINGS = Path("findings.json")
SEEN = Path("seen/seen.json")

# Report a vulnerability if it has a fix and is either known to be exploited or
# at least this likely to be exploited in the next 30 days (EPSS).
MIN_EPSS = 0.1

# An image with a tag, a digest, or both
IMAGE = re.compile(
    r"(?:[a-z0-9.-]+/)*[a-z0-9._-]+(?=[:@])(?::[A-Za-z0-9][A-Za-z0-9._-]*)?(?:@sha256:[0-9a-f]{64})?"
)
# K3s images that are not turned off in nixos/hosts/raspberrypi/k3s.nix
K3S_IMAGES = ("klipper-helm", "coredns", "metrics-server", "pause")


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def fetch(url, body=None, headers=None):
    data = json.dumps(body).encode() if body else None
    headers = {"User-Agent": "homelab-security-scan", **(headers or {})}
    if data:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data, headers)
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read().decode()


def github(path):
    token = os.environ.get("GITHUB_TOKEN")
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    return json.loads(fetch(f"https://api.github.com/{path}", headers=headers))


def documents(text):
    output = subprocess.run(
        ["yq", "-o=json", "-I=0", "."], input=text, check=True, capture_output=True, text=True
    ).stdout
    return [doc for line in output.splitlines() if (doc := json.loads(line))]


def render(app):
    """Returns the manifests an Argo CD app deploys."""
    spec = app["spec"]
    source = spec.get("source") or spec["sources"][0]
    with tempfile.TemporaryDirectory() as tmp:
        values = Path(tmp, "values.json")
        values.write_text(json.dumps(source.get("helm", {}).get("valuesObject", {})))
        helm = ["helm", "template", app["metadata"]["name"], "-n", spec["destination"]["namespace"]]
        if "chart" in source:
            chart = [source["chart"], "--repo", source["repoURL"], "--version", source["targetRevision"]]
            return documents(run(*helm, *chart, "-f", str(values)))

        repo = Path(tmp, "repo")
        run("git", "clone", "-q", source["repoURL"], str(repo))
        run("git", "-C", str(repo), "checkout", "-q", source["targetRevision"])
        path = repo / source["path"]
        if not (path / "Chart.yaml").exists():
            return [doc for file in path.rglob("*.yaml") for doc in documents(file.read_text())]
        # Downloads the versions from Chart.lock, but only from repositories Helm knows.
        for index, dependency in enumerate(documents((path / "Chart.yaml").read_text())[0].get("dependencies", [])):
            if dependency["repository"].startswith("https://"):
                run("helm", "repo", "add", "--force-update", f"dependency-{index}", dependency["repository"])
        run("helm", "dependency", "build", str(path))
        return documents(run(*helm, str(path), "-f", str(values)))


def images_in(node, key=None):
    """Finds images in `image` fields, and in the arguments and variables of operators."""
    if isinstance(node, dict):
        for name, value in node.items():
            yield from images_in(value, name)
    elif isinstance(node, list):
        for value in node:
            yield from images_in(value, key)
    elif isinstance(node, str):
        if key == "image" and IMAGE.fullmatch(node):
            yield node
        elif key in ("value", "args", "command"):
            for word in re.split(r"[\s=]+", node):
                if "/" in word and IMAGE.fullmatch(word):
                    yield word


def host_versions():
    """Returns the versions of K3s and Kata Containers from the NixOS config."""
    package = re.search(r"unstable\.k3s_(\w+);", (NIXOS / "hosts/raspberrypi/k3s.nix").read_text())[1]
    lock = json.loads((NIXOS / "flake.lock").read_text())
    revision = lock["nodes"]["nixpkgs-unstable"]["locked"]["rev"]
    versions = fetch(
        f"https://raw.githubusercontent.com/NixOS/nixpkgs/{revision}"
        f"/pkgs/applications/networking/cluster/k3s/{package}/versions.nix"
    )
    kata = (NIXOS / "hosts/raspberrypi/kata.nix").read_text()
    return {
        "k3s": re.search(r'k3sVersion = "(.+?)"', versions)[1],
        "kata": re.search(r'version = "(.+?)"', kata)[1],
    }


def list_images(k3s_version):
    docs = [doc for file in sorted(ROOT.glob("apps/**/*.yaml")) for doc in documents(file.read_text())]
    apps = [doc for doc in docs if doc["kind"] == "Application"]
    with ThreadPoolExecutor(4) as pool:
        for manifests in pool.map(render, apps):
            docs += manifests

    images = {
        image
        for doc in docs
        if doc["kind"] not in ("Application", "CustomResourceDefinition")
        for image in images_in(doc)
    }
    release = k3s_version.replace("+", "%2B")
    bundled = fetch(f"https://github.com/k3s-io/k3s/releases/download/v{release}/k3s-images.txt")
    images |= {image for image in bundled.split() if any(name in image for name in K3S_IMAGES)}
    return sorted(images)


def repository(image):
    return re.sub(r"(:[^/:@]+)?(@.+)?$", "", image)


def scan_image(image):
    try:
        output = run("grype", f"registry:{image}", "--platform", "linux/arm64", "-o", "json")
    except subprocess.CalledProcessError as error:
        return [], f"{image}: {error.stderr.strip()[-300:]}"

    findings = {}
    for match in json.loads(output)["matches"]:
        vulnerability = match["vulnerability"]
        exploited = bool(vulnerability.get("knownExploited"))
        epss = max((entry["epss"] for entry in vulnerability.get("epss", [])), default=0)
        if vulnerability["fix"]["state"] != "fixed" or not (exploited or epss >= MIN_EPSS):
            continue
        reason = "known to be exploited" if exploited else f"{epss:.0%} chance of being exploited"
        key = f"{repository(image)} {vulnerability['id']}"
        findings[key] = {
            "id": key,
            "text": f"[{vulnerability['id']}](<{vulnerability['dataSource']}>) in `{match['artifact']['name']}` "
            f"({vulnerability['severity'].lower()}, {reason}) – `{image.split('@')[0]}`",
        }
    return list(findings.values()), None


def version(text):
    match = re.search(r"\d+(?:\.\d+)+", text)
    return tuple(int(part) for part in match[0].split(".")) if match else None


def bundled_version(repo, bundler, tag):
    """Returns the newest release of `repo` from before the image was released."""
    released = github(f"repos/{bundler}/releases/tags/{tag}")["published_at"]
    releases = github(f"repos/{repo}/releases?per_page=100")
    return next(
        release["tag_name"]
        for release in sorted(releases, key=lambda release: release["published_at"], reverse=True)
        if release["published_at"] <= released and not release["prerelease"]
    )


def check_project(project, versions):
    repo = project["repo"]
    try:
        # A project that is no longer deployed has no version. Remove it from the list then.
        current = versions[project["image"]]
        if "bundledBy" in project:
            current = bundled_version(repo, project["bundledBy"], current)
        advisories = github(f"repos/{repo}/security-advisories?state=published&per_page=100")
    except Exception as error:
        return [], f"{repo}: {error!r}"

    running, findings = version(current), []
    for advisory in advisories:
        patched = [
            parsed
            for affected in advisory["vulnerabilities"]
            for part in re.split(r"[,/|\s]+", affected["patched_versions"] or "")
            if (parsed := version(part))
        ]
        # Prefer a fix for the running minor version over one for a newer version.
        fixes = [fix for fix in patched if fix[:2] == running[:2]] or patched
        if fixes and max(fixes) > running:
            fixed = ".".join(map(str, max(fixes)))
            findings.append(
                {
                    "id": f"{repo} {advisory['ghsa_id']}",
                    "text": f"[{advisory['ghsa_id']}](<{advisory['html_url']}>) {advisory['summary']} "
                    f"({advisory['severity']}) – `{repo}` {current}, fixed in {fixed}",
                }
            )
    return findings, None


def scan():
    versions = host_versions()
    images = list_images(versions["k3s"])
    for image in images:
        name = "/".join(part for part in repository(image).split("/") if "." not in part)
        tag = re.search(r":([^/@]+)(@|$)", image)
        if tag:
            versions[name] = tag[1]

    projects = json.loads(Path(__file__).with_suffix(".json").read_text())
    with ThreadPoolExecutor(6) as pool:
        results = list(pool.map(scan_image, images))
        results += pool.map(lambda project: check_project(project, versions), projects)

    findings = [finding for found, _ in results for finding in found]
    errors = [error for _, error in results if error]
    FINDINGS.write_text(json.dumps({"findings": findings, "errors": errors}, indent=2))
    print(f"{len(images)} images, {len(projects)} projects, {len(findings)} findings, {len(errors)} errors")
    for line in [finding["text"] for finding in findings] + errors:
        print(f"- {line}")


def notify():
    result = json.loads(FINDINGS.read_text())
    seen = set(json.loads(SEEN.read_text())) if SEEN.exists() else set()
    lines = [f"- {finding['text']}" for finding in result["findings"] if finding["id"] not in seen]

    # Discord allows 2,000 characters per message.
    message = "**New vulnerabilities in the homelab**"
    messages = []
    for line in lines:
        if len(message) + len(line) >= 2000:
            messages.append(message)
            message = line
        else:
            message += f"\n{line}"
    for content in [*messages, message] if lines else []:
        fetch(os.environ["DISCORD_WEBHOOK_URL"], {"content": content, "allowed_mentions": {"parse": []}})

    current = {finding["id"] for finding in result["findings"]}
    # If something couldn't be checked, its old findings may still be there.
    SEEN.parent.mkdir(exist_ok=True)
    SEEN.write_text(json.dumps(sorted(current | seen if result["errors"] else current)))
    print(f"Sent {len(lines)} new findings")


if __name__ == "__main__":
    {"scan": scan, "notify": notify}[sys.argv[1]]()
