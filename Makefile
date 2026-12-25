GO_SOURCES = $(shell find . -name '*.go' -not -path "./vendor/*" -not -path "./.git/*" -not -path "*/.git/*")
STATICCHECK_PACKAGES = $(shell go list ./... | grep -v github.com/MarkoPoloResearchLab/ledger/api/credit/v1)
UNIT_TEST_PACKAGES = $(shell go list ./... | grep -v github.com/MarkoPoloResearchLab/ledger/api/credit/v1 | grep -v github.com/MarkoPoloResearchLab/ledger/tests/locallifecycle)
PRODUCTION_PACKAGES = $(shell go list -f '{{if .GoFiles}}{{.ImportPath}}{{end}}' ./...)
INTEGRATION_TEST_PACKAGES := ./tests/locallifecycle
DEADCODE_ENTRYPOINT_PACKAGES := ./cmd/credit
NPM ?= npm
FRONTEND_DIRECTORY := web
PLAYWRIGHT_BROWSERS_PATH := $(CURDIR)/$(FRONTEND_DIRECTORY)/node_modules/.cache/ms-playwright
FRONTEND_DEPENDENCY_STAMP := $(PLAYWRIGHT_BROWSERS_PATH)/.ledger-frontend-dependencies
LEDGER_BROWSER_IMAGE_ID_FILE := $(CURDIR)/$(FRONTEND_DIRECTORY)/node_modules/.cache/ledger-browser-image-id

export PLAYWRIGHT_BROWSERS_PATH
export LEDGER_BROWSER_IMAGE_ID_FILE

.PHONY: fmt format check-format lint frontend-dependencies frontend-lint frontend-test test test-unit test-integration test-local-lifecycle test-pages ci tools check-unused-packages build-cgo-off up down

fmt: check-format

format:
	@if [ -z "$(GO_SOURCES)" ]; then exit 0; fi; \
	gofmt -w $(GO_SOURCES)

check-format:
	@if [ -z "$(GO_SOURCES)" ]; then exit 0; fi; \
	fmt_out="$$(gofmt -l $(GO_SOURCES))"; \
	if [ -n "$$fmt_out" ]; then \
		echo "Go files need formatting:"; \
		echo "$$fmt_out"; \
		exit 1; \
	fi

lint: tools frontend-lint
	go vet $(UNIT_TEST_PACKAGES)
	staticcheck -tests=false $(STATICCHECK_PACKAGES)
	ineffassign $(UNIT_TEST_PACKAGES)
	errcheck -ignoretests $(UNIT_TEST_PACKAGES)
	deadcode $(DEADCODE_ENTRYPOINT_PACKAGES)
	$(MAKE) check-unused-packages
	$(MAKE) build-cgo-off

check-unused-packages:
	@set -eu; \
	module_path="$$(go list -m -f '{{.Path}}')"; \
	deps_file="$$(mktemp)"; \
	unused_file="$$(mktemp)"; \
	trap 'rm -f "$$deps_file" "$$unused_file"' EXIT; \
	go list -deps $(DEADCODE_ENTRYPOINT_PACKAGES) | grep "^$$module_path" | sort -u > "$$deps_file"; \
	for pkg in $(PRODUCTION_PACKAGES); do \
		if ! grep -Fxq "$$pkg" "$$deps_file"; then \
			echo "$$pkg" >> "$$unused_file"; \
		fi; \
	done; \
	if [ -s "$$unused_file" ]; then \
		echo "Packages not reachable from entrypoints ($(DEADCODE_ENTRYPOINT_PACKAGES)):"; \
		cat "$$unused_file"; \
		exit 1; \
	fi

build-cgo-off:
	@set -eu; \
	out_dir="$$(mktemp -d)"; \
	trap 'rm -rf "$$out_dir"' EXIT; \
	CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o "$$out_dir/ledgerd" ./cmd/credit

frontend-dependencies: $(FRONTEND_DEPENDENCY_STAMP)

$(FRONTEND_DEPENDENCY_STAMP): $(FRONTEND_DIRECTORY)/package.json $(FRONTEND_DIRECTORY)/package-lock.json
	cd $(FRONTEND_DIRECTORY) && $(NPM) ci
	cd $(FRONTEND_DIRECTORY) && ./node_modules/.bin/playwright install chromium --only-shell
	@mkdir -p "$(PLAYWRIGHT_BROWSERS_PATH)"
	@touch "$@"

frontend-lint: frontend-dependencies
	cd $(FRONTEND_DIRECTORY) && $(NPM) run lint

frontend-test: frontend-dependencies prepare-shared-ui prepare-browser-server
	cd $(FRONTEND_DIRECTORY) && $(NPM) test -- $(FRONTEND_TEST_ARGS)

test: test-unit test-integration

test-unit:
	go test $(UNIT_TEST_PACKAGES) -coverprofile=coverage.out -covermode=count
	go tool cover -func=coverage.out | awk 'END { if ($$3+0 < 100.0) { print "coverage below 100%"; exit 1 } }'

test-integration: test-go-analyzers test-installed-gateway frontend-test test-local-lifecycle test-pages

test-local-lifecycle:
	bash -n demo/up.sh demo/down.sh
	LEDGER_LOCAL_LEDGER_ENV_FILE=/dev/null LEDGER_LOCAL_TAUTH_ENV_FILE=/dev/null docker compose --file demo/docker-compose.yml --project-name ledger-local config --quiet
	go test $(INTEGRATION_TEST_PACKAGES) -count=1

test-pages:
	@set -eu; \
	pages_output="$$(mktemp -d)"; \
	trap 'rm -rf "$$pages_output"' EXIT; \
	docker build --target pages --output "type=local,dest=$$pages_output" .; \
	test -f "$$pages_output/index.html"; \
	test -f "$$pages_output/config-ui.yaml"; \
	test -f "$$pages_output/assets/ledger/icon.svg"; \
	test -f "$$pages_output/assets/ledger/apple-touch-icon.png"; \
	test -f "$$pages_output/assets/ledger/styles.css"; \
	test -f "$$pages_output/assets/ledger/js/app.js"; \
	grep -F 'https://ledger-api.mprlab.com' "$$pages_output/config-ui.yaml" "$$pages_output/assets/ledger/js/profile.js" >/dev/null

up:
	@./demo/up.sh

down:
	@./demo/down.sh

ci: check-format lint test

tools:
	@bash scripts/ensure-go-analyzers.sh \
		staticcheck=honnef.co/go/tools/cmd/staticcheck@latest \
		ineffassign=github.com/gordonklaus/ineffassign@latest \
		errcheck=github.com/kisielk/errcheck@latest \
		deadcode=golang.org/x/tools/cmd/deadcode@latest

FWD_EXECUTABLE ?= fwd

.PHONY: release publish deploy

.PHONY: validate
validate:
	@"$(FWD_EXECUTABLE)" app-validate --app-root "$(CURDIR)" </dev/null

release publish deploy:
	@application_root="$$(git rev-parse --show-toplevel)"; \
	if ! command -v "$(FWD_EXECUTABLE)" >/dev/null 2>&1; then \
		printf 'Gateway runtime is unavailable: %s. Install a released runtime and add its command directory to PATH.\n' \
			"$(FWD_EXECUTABLE)" >&2; \
		exit 2; \
	fi; \
	exec "$(FWD_EXECUTABLE)" "$@" --app-root "$${application_root}"

.PHONY: prepare-shared-ui prepare-browser-server test-shared-ui
prepare-browser-server: frontend-dependencies
	@mkdir -p "$(dir $(LEDGER_BROWSER_IMAGE_ID_FILE))"
	docker build --iidfile "$(LEDGER_BROWSER_IMAGE_ID_FILE)" .

prepare-shared-ui:
	cd $(FRONTEND_DIRECTORY) && node --input-type=module -e 'import { prepareSharedUI } from "./shared-ui-candidate.js"; await prepareSharedUI();'

test-shared-ui: frontend-dependencies prepare-shared-ui prepare-browser-server
	cd $(FRONTEND_DIRECTORY) && $(NPM) test -- shared-ui.spec.js $(SHARED_UI_TEST_ARGS)

.PHONY: test-installed-gateway
test-installed-gateway:
	bash tests/installed-gateway.sh

.PHONY: test-deployment-policy
test-deployment-policy:
	go test ./tests/lifecyclecontract -run '^TestAPIRouteUsesSharedCaddyExecutionPolicy$$' -count=1

.PHONY: test-gateway-plan
test-gateway-plan:
	bash tests/gateway-plan.sh

.PHONY: test-removed-migration
test-removed-migration:
	go test ./tests/locallifecycle -run '^TestRemovedMigrationCommand$$' -count=1

.PHONY: test-embedded-store
test-embedded-store:
	go test ./tests/embeddedstore -count=1

.PHONY: test-go-analyzers
test-go-analyzers:
	bash tests/go-analyzers.sh
