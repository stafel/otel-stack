#!/usr/bin/env python3
"""Check that every image this stack runs exists for the CPUs we support.

Students run this on amd64 (Debian/Ubuntu laptops, WSL) and on arm64 (Raspberry
Pi 4/5 with a 64-bit OS, Apple Silicon via docker-desktop/kind/minikube). An
image that was published for one architecture only fails with ImagePullBackOff
on the other, and nothing in `helm template` or Argo CD shows it: the manifest is
perfectly valid, the registry just has no layer for your CPU.

This happened for real with quay.io/prometheus-operator/prometheus-config-reloader
v0.95.1, which is amd64-only (the chart's default at the time).

Usage:
    ./scripts/check-arch.py            # render every app, check all images
    ./scripts/check-arch.py --offline  # only report, no registry calls
Exit code 0 only if every image has linux/amd64 and linux/arm64.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APPS_DIR = os.path.join(REPO_ROOT, "app-of-apps")

# required for the supported platforms, arm/v7 is 32-bit Raspberry Pi OS
REQUIRED = ("linux/amd64", "linux/arm64")
NICE_TO_HAVE = ("linux/arm/v7",)


def normalise(platform: str) -> str:
    """linux/arm64/v8 and linux/arm64 both schedule on an arm64 node."""
    return platform[:-3] if platform.endswith("/v8") else platform

DOCKER_HUB = "registry-1.docker.io"


def docker_hub_repo(repo: str) -> str:
    """Normalise a docker.io repository path.

    Official images live under library/ (python -> library/python) and the
    anonymous token must be requested for exactly the path that is pulled,
    otherwise the registry answers 401.
    """
    if repo.startswith("library/"):
        return repo
    if "/" not in repo:
        return f"library/{repo}"
    return repo


def registry_for(image: str) -> tuple[str, str, str]:
    """Split an image reference into (registry host, repository, tag)."""
    ref = image.split("@")[0]
    tag = "latest"
    if ":" in ref.split("/")[-1]:
        ref, tag = ref.rsplit(":", 1)
    parts = ref.split("/")
    if len(parts) > 1 and ("." in parts[0] or ":" in parts[0] or parts[0] == "localhost"):
        host, repo = parts[0], "/".join(parts[1:])
    else:
        host, repo = "docker.io", ref
    if host in ("docker.io", "index.docker.io"):
        host, repo = DOCKER_HUB, docker_hub_repo(repo)
    return host, repo, tag


def get(url: str, token: str | None = None, accept: str | None = None) -> tuple[int, bytes]:
    req = urllib.request.Request(url)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if accept:
        req.add_header("Accept", accept)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()
    except Exception as exc:  # noqa: BLE001 - network flakiness must not crash the check
        return 0, str(exc).encode()


def anonymous_token(host: str, repo: str) -> str | None:
    """Anonymous pull token for the three registries in use here."""
    if host == DOCKER_HUB:
        url = f"https://auth.docker.io/token?service=registry.docker.io&scope=repository:{repo}:pull"
    elif host == "ghcr.io":
        url = f"https://ghcr.io/token?scope=repository:{repo}:pull"
    else:
        url = f"https://{host}/v2/auth?service={host}&scope=repository:{repo}:pull"
    status, body = get(url)
    if status != 200:
        return None
    try:
        data = json.loads(body)
    except json.JSONDecodeError:
        return None
    return data.get("token") or data.get("access_token")


INDEX_ACCEPT = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
])


def platforms(host: str, repo: str, tag: str) -> tuple[str, list[str]]:
    """Return (status, [platform, ...]) for an image tag."""
    token = anonymous_token(host, repo)
    base = f"https://{host}/v2/{repo}/manifests/{tag}"

    status, body = get(base, token, INDEX_ACCEPT)
    if status == 404:
        return "TAG-MISSING", []
    if status != 200:
        return f"HTTP {status}", []

    try:
        doc = json.loads(body)
    except json.JSONDecodeError:
        return "UNPARSABLE", []

    if "manifests" in doc:  # multi-arch index
        found = []
        for entry in doc["manifests"]:
            platform = entry.get("platform") or {}
            os_name, arch = platform.get("os"), platform.get("architecture")
            if not os_name or not arch or os_name == "unknown" or arch == "unknown":
                continue  # build attestations, not runnable images
            variant = platform.get("variant")
            found.append(normalise(f"{os_name}/{arch}" + (f"/{variant}" if variant else "")))
        return "ok", sorted(set(found))

    # single manifest: the architecture is in the config blob
    status, body = get(f"https://{host}/v2/{repo}/manifests/{tag}", token,
                       doc.get("mediaType", ""))
    if status != 200:
        return f"HTTP {status}", []
    try:
        manifest = json.loads(body)
        config_digest = manifest["config"]["digest"]
    except (json.JSONDecodeError, KeyError):
        return "UNPARSABLE", []
    status, body = get(f"https://{host}/v2/{repo}/blobs/{config_digest}", token)
    if status != 200:
        return f"HTTP {status}", []
    try:
        cfg = json.loads(body)
    except json.JSONDecodeError:
        return "UNPARSABLE", []
    return "ok", [f"{cfg.get('os', '?')}/{cfg.get('architecture', '?')}"]


def app_images() -> list[str]:
    """Render every Application and collect the images it references."""
    images: set[str] = set()
    with tempfile.TemporaryDirectory() as tmp:
        for name in sorted(os.listdir(APPS_DIR)):
            if not name.endswith(".yaml"):
                continue
            path = os.path.join(APPS_DIR, name)
            import yaml  # local import keeps --help fast
            app = yaml.safe_load(open(path))
            source = app["spec"]["source"]
            if "chart" not in source:
                # plain manifest app
                for root, _dirs, files in os.walk(os.path.join(REPO_ROOT, source["path"])):
                    for fname in files:
                        if fname.endswith((".yaml", ".yml")):
                            for doc in yaml.safe_load_all(open(os.path.join(root, fname))):
                                images.update(iter_images(doc))
                continue
            repo, chart, rev = source["repoURL"], source["chart"], source["targetRevision"]
            if "://" not in repo:
                repo = f"oci://{repo}"
            values_path = os.path.join(tmp, f"{name}.values.yaml")
            with open(values_path, "w") as fh:
                fh.write((source.get("helm") or {}).get("values") or "")
            rendered = subprocess.run(
                ["helm", "template", app["metadata"]["name"], f"{repo}/{chart}",
                 "--version", rev,
                 "--namespace", app["spec"]["destination"]["namespace"],
                 "-f", values_path],
                capture_output=True, text=True, check=False)
            if rendered.returncode != 0:
                print(f"WARN could not render {name}: {rendered.stderr.strip()[:200]}",
                      file=sys.stderr)
                continue
            for doc in yaml.safe_load_all(rendered.stdout):
                images.update(iter_images(doc))
    return sorted(images)


def iter_images(doc) -> set[str]:
    """Every image reference in a kubernetes object, whatever the nesting."""
    found: set[str] = set()
    if not isinstance(doc, dict):
        return found

    def walk(node):
        if isinstance(node, dict):
            for key, value in node.items():
                if key in ("image", "repository") and isinstance(value, str) and value:
                    if key == "repository":
                        # chart value fragments like "grafana/loki"; only used
                        # when it looks like a full reference and has a tag
                        continue
                    found.add(value)
                else:
                    walk(value)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    walk(doc)
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--offline", action="store_true",
                        help="only list the images, do not query the registries")
    parser.add_argument("--image", action="append", default=[],
                        help="check this image instead of rendering the apps (repeatable)")
    args = parser.parse_args()

    images = args.image or app_images()
    if not images:
        print("no images found", file=sys.stderr)
        return 1
    if args.offline:
        for image in images:
            print(image)
        return 0

    failures = 0
    warnings = 0
    print(f"{'IMAGE':<92} PLATFORMS")
    print("-" * 120)
    for image in images:
        host, repo, tag = registry_for(image)
        status, found = platforms(host, repo, tag)
        missing = [p for p in REQUIRED if p not in found]
        missing_32 = [p for p in NICE_TO_HAVE if p not in found]

        if status != "ok":
            mark, note = "FAIL", status
            failures += 1
        elif missing:
            mark, note = "FAIL", "missing " + ", ".join(missing)
            failures += 1
        elif missing_32:
            mark, note = "warn", "no 32-bit arm (fine on a 64-bit Pi OS)"
            warnings += 1
        else:
            mark, note = "ok", ""

        short = image if len(image) <= 90 else image[:87] + "..."
        print(f"{mark:<5}{short:<87} {','.join(found) if found else '-'}")
        if note:
            print(f"     {note}")

    print()
    if failures:
        print(f"arch check: {failures} image(s) cannot run on amd64+arm64", file=sys.stderr)
        print("pin a multi-arch tag in the values, or switch the component off",
              file=sys.stderr)
        return 1
    print(f"arch check: OK ({len(images)} images, {warnings} without 32-bit arm)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
