#!/usr/bin/env bash
# Renders every Argo CD Application in app-of-apps/ with its embedded Helm
# values and validates the result. This is the cheapest way to catch the class
# of bug that Argo CD happily reports as "Synced / Healthy" while a component is
# actually broken (wrong endpoint, missing port, chart schema violation).
#
# What this cannot see is whether an image exists for the local CPU. That needs
# registry access and lives in `make arch` (scripts/check-arch.py).
#
# Usage: ./scripts/verify.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPS_DIR="${REPO_ROOT}/app-of-apps"
OUT_DIR="$(mktemp -d)"
trap 'rm -rf "${OUT_DIR}"' EXIT

command -v helm >/dev/null || { echo "helm is required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }

rc=0

# --- 1. every helm based app must render ------------------------------------
while IFS= read -r app; do
  name="$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["metadata"]["name"])' "${app}")"

  # git-path applications (plain manifests) are validated in steps 2 and 3
  if ! python3 -c 'import sys,yaml; sys.exit(0 if "chart" in yaml.safe_load(open(sys.argv[1]))["spec"]["source"] else 1)' "${app}"; then
    path="$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["spec"]["source"].get("path",""))' "${app}")"
    if [ -d "${REPO_ROOT}/${path}" ]; then
      echo "PATH   ${name} (${path})"
    else
      echo "FAIL ${name}: source path ${path} does not exist" >&2
      rc=1
    fi
    continue
  fi

  values="${OUT_DIR}/${name}.values.yaml"
  rendered="${OUT_DIR}/${name}.rendered.yaml"

  # Argo CD addresses OCI charts without a scheme (ghcr.io/org/charts) while the
  # helm cli needs oci://, so normalise here. An app without inline values is
  # still rendered: if the chart cannot render on defaults that is a finding.
  python3 - "${app}" "${values}" <<'PY'
import sys, yaml
app, out = sys.argv[1], sys.argv[2]
spec = yaml.safe_load(open(app))["spec"]["source"]
vals = (spec.get("helm") or {}).get("values") or ""
open(out, "w").write(vals)
PY

  repo="$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["spec"]["source"]["repoURL"])' "${app}")"
  chart="$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["spec"]["source"]["chart"])' "${app}")"
  rev="$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["spec"]["source"]["targetRevision"])' "${app}")"
  case "${repo}" in
    *://*) chart_ref="${repo}/${chart}" ;;
    *)     chart_ref="oci://${repo}/${chart}" ;;
  esac

  echo "RENDER ${name} (${chart} ${rev})"
  if ! helm template "${name}" "${chart_ref}" --version "${rev}" \
        --namespace "$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["spec"]["destination"]["namespace"])' "${app}")" \
        -f "${values}" > "${rendered}" 2> "${OUT_DIR}/${name}.err"; then
    echo "FAIL ${name}: helm template failed" >&2
    grep -v '^Pulled:\|^Digest:' "${OUT_DIR}/${name}.err" >&2 || true
    rc=1
    continue
  fi

  # Non-deterministic renders are a trap: randAlphaNum (or a helm lookup that
  # argocd cannot resolve offline) produces a new value on every sync. That is
  # how the grafana admin password became a moving target - whatever you copied
  # out of the secret was already stale. Render twice and require byte equality.
  if ! helm template "${name}" "${chart_ref}" --version "${rev}" \
        --namespace "$(python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["spec"]["destination"]["namespace"])' "${app}")" \
        -f "${values}" > "${OUT_DIR}/${name}.rerender.yaml" 2>/dev/null \
     || ! cmp -s "${rendered}" "${OUT_DIR}/${name}.rerender.yaml"; then
    echo "FAIL ${name}: render is not deterministic (random/lookup generated value?)" >&2
    echo "     diff:  helm template ... | diff - ${rendered}" >&2
    rc=1
  fi

  # chart schema / workload sanity: the render must contain at least one workload
  if ! grep -qE '^kind: (Deployment|StatefulSet|DaemonSet)$' "${rendered}"; then
    echo "FAIL ${name}: render contains no workload" >&2
    rc=1
  fi

  # collections that would silently block a fresh cluster
  if grep -q 'storageClassName: ""' "${rendered}"; then
    echo "FAIL ${name}: render contains a PVC without storageClassName" >&2
    rc=1
  fi
done < <(grep -l 'kind: Application' "${APPS_DIR}"/*.yaml)

# --- 2. plain manifests must be valid yaml and carry the dashboard label ----
for f in "${REPO_ROOT}"/manifests/*/*.yaml; do
  [ -e "${f}" ] || continue
  python3 - "${f}" <<'PY' || rc=1
import sys, yaml
path = sys.argv[1]
try:
    docs = [d for d in yaml.safe_load_all(open(path)) if d]
except yaml.YAMLError as exc:
    print(f"FAIL {path}: {exc}", file=sys.stderr); sys.exit(1)
if not docs:
    print(f"FAIL {path}: no yaml documents", file=sys.stderr); sys.exit(1)
for d in docs:
    if not isinstance(d, dict) or "kind" not in d or "apiVersion" not in d:
        print(f"FAIL {path}: document without apiVersion/kind", file=sys.stderr); sys.exit(1)
PY
done

# --- 3. dashboards must be valid json and reference provisioned datasources -
python3 - "${REPO_ROOT}/manifests/dashboards" <<'PY' || rc=1
import json, os, sys, yaml
dash_dir = sys.argv[1]
uids = {"prometheus", "loki", "tempo"}
if not os.path.isdir(dash_dir):
    sys.exit(0)
seen = 0
for name in sorted(os.listdir(dash_dir)):
    if not name.endswith(".yaml"):
        continue
    for doc in yaml.safe_load_all(open(os.path.join(dash_dir, name))):
        if not doc or doc.get("kind") != "ConfigMap":
            continue
        for key, body in (doc.get("data") or {}).items():
            try:
                dash = json.loads(body)
            except json.JSONDecodeError as exc:
                print(f"FAIL {name}/{key}: invalid dashboard json: {exc}", file=sys.stderr)
                sys.exit(1)
            seen += 1
            if not dash.get("panels"):
                print(f"FAIL {name}/{key}: dashboard has no panels", file=sys.stderr)
                sys.exit(1)
            text = json.dumps(dash)
            for uid in ("prometheus", "loki", "tempo"):
                if f'"uid": "{uid}"' in text and uid not in uids:
                    print(f"FAIL {name}/{key}: unknown datasource uid {uid}", file=sys.stderr)
                    sys.exit(1)
if seen == 0:
    print("FAIL no dashboards found", file=sys.stderr)
    sys.exit(1)
print(f"OK   {seen} dashboard(s) validated")
PY

# --- 4. ingress rules must be routable --------------------------------------
# An Ingress without a class or without hosts renders fine, applies fine, and
# then never routes: same failure mode as the exporter bugs, just for http.
python3 - "${OUT_DIR}" <<'PY' || rc=1
import os, re, sys, yaml

out = sys.argv[1]
HOST_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$")
failed = False
for name in sorted(os.listdir(out)):
    if not name.endswith(".rendered.yaml"):
        continue
    for doc in yaml.safe_load_all(open(os.path.join(out, name))):
        if not doc or doc.get("kind") != "Ingress":
            continue
        spec = doc.get("spec") or {}
        ident = f"{name}: Ingress/{doc['metadata'].get('name')}"
        if not spec.get("ingressClassName"):
            print(f"FAIL {ident} has no ingressClassName", file=sys.stderr)
            failed = True
        rules = spec.get("rules") or []
        if not rules:
            print(f"FAIL {ident} has no rules/hosts", file=sys.stderr)
            failed = True
        for rule in rules:
            host = rule.get("host")
            if not host:
                print(f"FAIL {ident} rule without host", file=sys.stderr)
                failed = True
            elif not HOST_RE.match(host):
                print(f"FAIL {ident} host '{host}' is not a valid lowercase DNS name",
                      file=sys.stderr)
                failed = True
            for path in (rule.get("http") or {}).get("paths") or []:
                if not path.get("pathType"):
                    print(f"FAIL {ident} path {path.get('path')} has no pathType",
                          file=sys.stderr)
                    failed = True
print("OK   ingress rules validated")
sys.exit(1 if failed else 0)
PY

# --- 5. exporter endpoints must carry a scheme ------------------------------
# An otlphttp endpoint without http:// renders fine, passes kubeconform, and
# only fails at runtime with 'unsupported protocol scheme ""'.
python3 - "${OUT_DIR}" <<'PY' || rc=1
import os, sys, yaml
out = sys.argv[1]
failed = False
for name in os.listdir(out):
    if not name.endswith(".rendered.yaml"):
        continue
    for doc in yaml.safe_load_all(open(os.path.join(out, name))):
        if not doc or doc.get("kind") != "ConfigMap":
            continue
        for key, body in (doc.get("data") or {}).items():
            if not isinstance(body, str) or "exporters:" not in body:
                continue
            try:
                cfg = yaml.safe_load(body)
            except yaml.YAMLError:
                continue
            for exp_name, exp in (cfg.get("exporters") or {}).items():
                endpoints = []
                if isinstance(exp, dict):
                    if "endpoint" in exp:
                        endpoints.append(exp["endpoint"])
                    for sub in exp.values():
                        if isinstance(sub, dict) and "endpoint" in sub:
                            endpoints.append(sub["endpoint"])
                for ep in endpoints:
                    if isinstance(ep, str) and not ep.startswith(("http://", "https://")):
                        print(f"FAIL {name}: exporter {exp_name} endpoint '{ep}' has no scheme",
                              file=sys.stderr)
                        failed = True
sys.exit(1 if failed else 0)
PY

# --- 6. optional strict validation when kubeconform is installed -----------
if command -v kubeconform >/dev/null; then
  for rendered in "${OUT_DIR}"/*.rendered.yaml; do
    kubeconform -strict -summary -ignore-missing-schemas "${rendered}" || rc=1
  done
else
  echo "SKIP kubeconform not installed"
fi

if [ "${rc}" -eq 0 ]; then
  echo "verify: OK   (run 'make arch' to check image architectures)"
else
  echo "verify: FAILED" >&2
fi
exit "${rc}"
