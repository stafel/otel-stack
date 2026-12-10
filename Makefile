# Developer entry points for the observability stack.
#
#   make verify   render the charts and lint the manifests (no cluster needed)
#   make arch     check every image exists for amd64 and arm64 (needs network)
#   make smoke    send telemetry through a running stack and assert it arrives
#   make ui       port-forward grafana, prometheus, tempo and loki
#   make login    print the grafana admin credentials from the cluster
#   make install  create the app-of-apps (everything else is then synced by argocd)

SHELL := /usr/bin/env bash
NAMESPACE_PREFIX ?= otelo11y-

.DEFAULT_GOAL := help

.PHONY: help verify arch smoke ui login install uninstall

help: ## show this help
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | sed 's/:.*## /\t/'

verify: ## render all apps and lint manifests and dashboards
	./scripts/verify.sh

arch: ## check that every image runs on amd64 and arm64 (Debian/Pi/Apple)
	./scripts/check-arch.py

login: ## print the grafana admin credentials that the cluster actually uses
	@printf 'user:     %s\n' "$$(kubectl -n $(NAMESPACE_PREFIX)grafana get secret $(NAMESPACE_PREFIX)grafana -o jsonpath='{.data.admin-user}' 2>/dev/null | base64 -d)"
	@printf 'password: %s\n' "$$(kubectl -n $(NAMESPACE_PREFIX)grafana get secret $(NAMESPACE_PREFIX)grafana -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d)"

smoke: ## end to end check against a running stack
	./scripts/smoke-test.sh

ui: ## port-forward the user interfaces (ctrl-c stops all)
	@echo "grafana    http://localhost:3000"
	@echo "prometheus http://localhost:9090"
	@echo "tempo      http://localhost:3200"
	@echo "loki       http://localhost:3100"
	@echo "alert-sink log: kubectl -n $(NAMESPACE_PREFIX)alert-sink logs -f deploy/alert-sink"
	@trap 'kill 0' EXIT INT TERM; \
	kubectl -n $(NAMESPACE_PREFIX)grafana port-forward svc/$(NAMESPACE_PREFIX)grafana 3000:80 & \
	kubectl -n $(NAMESPACE_PREFIX)prometheus port-forward svc/$(NAMESPACE_PREFIX)prometheus-server 9090:80 & \
	kubectl -n $(NAMESPACE_PREFIX)tempo port-forward svc/$(NAMESPACE_PREFIX)tempo 3200:3200 & \
	kubectl -n $(NAMESPACE_PREFIX)loki port-forward svc/$(NAMESPACE_PREFIX)loki 3100:3100 & \
	wait

install: ## apply the app-of-apps (argocd does the rest)
	kubectl apply -f app_of_apps.yaml

uninstall: ## remove the app-of-apps and the namespaces it created
	kubectl delete -f app_of_apps.yaml --ignore-not-found
	kubectl delete namespace --ignore-not-found \
		$(NAMESPACE_PREFIX)grafana $(NAMESPACE_PREFIX)loki $(NAMESPACE_PREFIX)prometheus \
		$(NAMESPACE_PREFIX)tempo $(NAMESPACE_PREFIX)otel-collector \
		$(NAMESPACE_PREFIX)dashboards $(NAMESPACE_PREFIX)alert-sink
