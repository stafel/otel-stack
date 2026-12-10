# OpenTelemetry observability stack

A batteries-included, laptop-sized observability stack for the DevOps course:
**Grafana** for dashboards and alerts, **Prometheus**, **Loki** and **Tempo** for
metrics, logs and traces, and an **OpenTelemetry collector** that is the single
ingress for all three signals.

Everything is preconfigured: the datasources are wired to each other, retention
is aligned, dashboards and alert rules are provisioned from this repository, and
`make smoke` proves that telemetry actually arrives. You get an empty stack only
in the sense that no workloads have reported yet.

```
                 +---------------------+
  your app  ---> |  otel collector     | ---> Prometheus  (metrics, 7d)
  (OTLP/HTTP,    |  otlp 4317/4318     | ---> Loki        (logs,    7d)
   OTLP/gRPC)    |                     | ---> Tempo       (traces,  7d)
                 +---------------------+            |
                                       +-------------+----> Grafana (dashboards + alerts)
```

## Prerequisites

| Tool | Why | Check |
| ---- | --- | ----- |
| A local Kubernetes cluster | kind, minikube or docker-desktop all work | `kubectl version` |
| Argo CD | this repo is an app-of-apps | `kubectl -n argocd get pods` |
| Helm 3.14+ | used by `make verify` | `helm version` |
| python3 (+ PyYAML) | used by the scripts | `python3 -c 'import yaml'` |
| ~2 GB of free memory (4 GB for a Pi) | the five workloads, with limits set | `kubectl top nodes` |

### Supported platforms

Everything runs on **linux/amd64** and **linux/arm64**: Debian/Ubuntu laptops and
WSL (amd64), Raspberry Pi 4/5 and Apple Silicon Macs via docker-desktop, kind or
minikube (arm64). No `nodeSelector` pins an architecture.

Two hardware notes:

- **Raspberry Pi needs a 64-bit OS** (Raspberry Pi OS 64-bit or Ubuntu for Pi).
  Tempo publishes no 32-bit ARM image, so a 32-bit userspace cannot run it.
- 4 GB of RAM is comfortable. The workloads request 928 MiB together and are
  capped at 2.5 GiB, so a 2 GB board will get the backends OOM-killed under
  load; 4 GB or more is the sensible minimum for a Pi.

Verify for your machine before installing:

```bash
make arch     # every image must exist for linux/amd64 and linux/arm64
```

An ingress controller is only needed if you want to reach Grafana by hostname
(see below); the port-forward works without one. No StorageClass and no
mail/Slack account are needed, by design. All persistent volumes are switched
off: a fresh cluster has no default StorageClass, a Pending PVC would keep a pod
from ever starting, and the simulated source re-emits its data anyway.

## Install

```bash
# 1. fork this repo, then point at your fork
$EDITOR app_of_apps.yaml       # repoURL + targetRevision

# 2. hand it to argocd
make install                   # kubectl apply -f app_of_apps.yaml

# 3. watch it come up (about two minutes)
kubectl -n argocd get applications -w
```

Argo CD syncs the applications in `app-of-apps/` in wave order: backends
(`tempo`, `loki`, `prometheus`) → collector → grafana, with the alert sink ahead
of everything. `Synced / Healthy` on all of them is the expected end state.

Verify the installation is functional, not just green:

```bash
make smoke
```

It pushes one metric, one log and one trace through the collector and then
queries all three backends for exactly those values. **If a dashboard ever looks
empty, run this first**: it separates "the stack is broken" from "my query is
wrong".

## Interfaces

```bash
make ui
```

| UI | URL | Login |
| -- | --- | ----- |
| Grafana | http://localhost:3000 | `admin` / `admin` (`make login`) |
| Prometheus | http://localhost:9090 | - |
| Tempo | http://localhost:3200 | - |
| Loki | http://localhost:3100 | - |

**Login: `admin` / `admin`.** They are set as `adminUser`/`adminPassword` in
`app-of-apps/grafana.yaml` - course credentials in a throwaway single-user
stack, with nobody to protect them from. They also land in the Secret
`otelo11y-grafana` (`admin-user`/`admin-password`); `make login` prints whichever
values the cluster is actually using.

Two gotchas worth knowing, because both waste an afternoon:

- The chart key is the top level `adminUser`/`adminPassword`. The nested
  `admin.user`/`admin.password` look plausible, are not part of this chart
  version, and are silently ignored - the chart then generates a random password
  with `randAlphaNum`, which Argo CD re-generates on every sync (`lookup` does
  not resolve offline). The password you copy out of the secret is stale before
  you paste it. `make verify` now fails the build if any render is
  non-deterministic, so this cannot silently come back.
- Grafana only applies the admin password when it initialises its database. The
  stack runs without persistence, so a pod restart re-initialises it and the
  values apply. If you changed the credentials on a running install, restart the
  pod: `kubectl -n otelo11y-grafana rollout restart deploy/otelo11y-grafana`.

Alert notifications do not go to mail or chat, they go to a small in-cluster
sink:

```bash
kubectl -n otelo11y-alert-sink logs -f deploy/alert-sink
```

### Grafana via ingress

Grafana also ships an Ingress (`traefik` ingress class, host
`o11y.maus.home.arpa` in `app-of-apps/grafana.yaml`). Set the host for your
environment, point it at the ingress controller in `/etc/hosts`, and open
`http://<host>`:

```bash
kubectl -n otelo11y-grafana get ingress otelo11y-grafana
```

This is the only component with an ingress. Telemetry stays inside the cluster
and is reached with a port-forward, so the OTLP ports are not exposed. Without
an ingress controller the Ingress object is created but never routes - use the
port-forward until the host resolves. Also note that the ingress host is not
pinned as `server.root_url`: if your controller does not forward the `Host`
header, login redirects break and you should set `grafana.ini.server.root_url`
to the same host.

## Sending telemetry

The collector is the only way telemetry enters the stack. Send OTLP to `:4317`
(gRPC) or `:4318` (HTTP). To reach it from a laptop:

```bash
kubectl -n otelo11y-otel-collector port-forward \
  svc/otelo11y-otel-collector-opentelemetry-collector 4317:4317 4318:4318
```

Then, for a quick check:

```bash
curl -X POST -H 'Content-Type: application/json' \
  -d '{"resourceLogs":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"curl-test"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"'$(date +%s)000000000'","severityText":"INFO","body":{"stringValue":"hello from curl"}}]}]}]}' \
  localhost:4318/v1/logs
```

The response for logs, metrics and traces is `{"partialSuccess":{}}`. Note what
it means: the collector accepted the payload, *not* that it was stored. Check
`kubectl -n otelo11y-otel-collector logs deploy/otelo11y-otel-collector-opentelemetry-collector`
for exporter errors, or run `make smoke`.

**The names, attributes and labels that dashboards and alerts rely on are
specified in [docs/contract.md](docs/contract.md).** Read it before changing the
telemetry source: a renamed attribute produces an empty panel, not an error.

## Dashboards and alerts as code

Both live in this repository and are reconciled by Argo CD.

| What | Where | How it reaches Grafana |
| ---- | ----- | ---------------------- |
| Dashboards | `manifests/dashboards/*.yaml` (ConfigMaps) | k8s-sidecar watches for `grafana_dashboard: "1"` |
| Alert rules, contact point, policies | `app-of-apps/grafana.yaml`, key `alerting` | file provisioning into `/etc/grafana/provisioning/alerting` |

Starter dashboards: **Service overview (RED)**, **Logs**, **Traces**,
**Stack health**. The first three are meant to be copied and extended; the last
one answers "is the stack itself healthy" before you debug your own query.

Adding a dashboard:

1. Build it in the Grafana UI.
2. *Share → Export → Save to file* (tick *Export for sharing externally* off).
3. Paste the json into a new ConfigMap in `manifests/dashboards/` (copy the
   shape of an existing one, keep the `grafana_folder` annotation).
4. `make verify && git commit && git push` — Argo CD applies it, the sidecar
   loads it within seconds.

Alerts follow the same idea: edit `alerting` in the Grafana Application. Note
that the chart runs those values through Helm's `tpl`, so Grafana's own
`{{ $labels }}`/`{{ $values }}` templating must not appear there.

## Ports

| Component | Port | Purpose |
| --------- | ---- | ------- |
| collector | 4317 / 4318 | OTLP gRPC / HTTP ingress |
| collector | 13133 | health check (readiness) |
| Prometheus | 9090 (service port 80) | query API, remote write receiver |
| Loki | 3100 | push + query, OTLP at `/otlp/v1/logs` |
| Tempo | 3200 / 4318 | query API / OTLP HTTP |
| Grafana | 3000 (service port 80) | UI |

## Development

```bash
make verify   # render every chart with its embedded values, lint manifests
              # and dashboards, no cluster required
make arch     # every image must exist for linux/amd64 and linux/arm64
make smoke    # end to end check against a running stack
make ui       # port-forward the UIs
make login    # print the grafana admin credentials from the cluster
make uninstall
```

`make verify` is the cheap gate: it renders each Application exactly as Argo CD
would and fails on chart errors, endpoints without a scheme, unlabelled
dashboards, unroutable ingresses and PVCs without a storage class. It catches the
class of mistake that Argo CD reports as `Synced / Healthy` while a pipeline is
dead.

`make arch` covers what a render cannot: whether the images exist for the CPU you
are on. It asks the registries for the platform list of every image the stack
runs and fails if one lacks `linux/amd64` or `linux/arm64`. This is not
hypothetical - the prometheus chart defaulted to a config-reloader tag that was
published for amd64 only, which put the Prometheus pod into `ImagePullBackOff` on
every Pi and Mac. Run it whenever a chart or image tag changes.

## Troubleshooting

| Symptom | Check |
| ------- | ----- |
| Dashboard panel is empty | `make smoke`. If it passes, the query or the time range is off (see the contract for names) |
| No traces in the search view | traces are searchable only after Tempo flushed a block (tens of seconds). Looking up by trace id works immediately |
| A metric has no `service_name` label | the source did not set the `service.name` resource attribute |
| Collector logs exporter errors | the backend pods may not be ready yet; the queue retries, re-run `make smoke` |
| Alert never fires | check `kubectl -n otelo11y-grafana port-forward svc/otelo11y-grafana 3000:80`, then *Alerting → Alert rules* for the evaluation state |
| `Application` stuck out of sync | `kubectl -n argocd describe application <name>`; the collector and grafana wait for the backends by sync wave |
| `ImagePullBackOff` on a Pi or Mac | the image has no arm64 build. `make arch` names it; pin a multi-arch tag |
| Grafana host does not open | `kubectl -n otelo11y-grafana get ingress` — is there an ingress controller? Does the host resolve? Fall back to the port-forward |
| Login bounces or redirects to a wrong host | the ingress controller is not forwarding `Host`; set `grafana.ini.server.root_url` to the ingress host |
| `admin`/`admin` rejected | `make login` shows the values the cluster really uses. If they differ, Argo CD has not synced the current values yet |
| Logged in before with another password | the admin password is applied at database init only; `kubectl -n otelo11y-grafana rollout restart deploy/otelo11y-grafana` |

## Repository layout

```
app_of_apps.yaml          the only file you apply
app-of-apps/              one Argo CD Application per component
  tempo.yaml loki.yaml prom.yaml otel-collector.yaml
  grafana.yaml dashboards.yaml alert-sink.yaml
manifests/
  dashboards/             dashboard ConfigMaps (provisioned by the sidecar)
  alert-sink/             webhook receiver for alert notifications
docs/contract.md          telemetry contract: names, labels, ports, retention
scripts/verify.sh         render + lint, no cluster needed
scripts/check-arch.py     image platform check (amd64/arm64)
scripts/smoke-test.sh     end to end delivery check
```
