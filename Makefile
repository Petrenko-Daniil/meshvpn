# MeshVPN workspace Makefile. Run `make help`.

SHELL     := bash
MODULES   := spec core engine client server lab api
TOOLS_DIR := $(CURDIR)/.tools
BIN_DIR   := $(CURDIR)/bin
DIST_DIR  := $(CURDIR)/dist
GO        ?= go

GITLEAKS_VERSION      ?= v8.30.1
GOLANGCI_LINT_VERSION ?= v2.16.0
BUF_VERSION           ?= v1.76.0

# Build tags per profile of the meshbox engine (engine/README.md, ADR-0023).
# The client carries AWG as a userspace WireGuard endpoint hop (gVisor
# netstack, issue #16); a build without AWG_TAGS rejects awg entries.
AWG_TAGS    := with_wireguard,with_awg,with_gvisor
CLIENT_TAGS := with_utls,with_quic,with_xhttp,$(AWG_TAGS)
SERVER_TAGS := with_utls,with_quic,with_xhttp,with_wireguard,with_awg,with_gvisor
FULL_TAGS   := with_utls,with_quic,with_xhttp,with_wireguard,with_awg,with_gvisor,with_lx_chain
ENGINE_TAGS := $(FULL_TAGS)

VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
COMMIT  ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
LDFLAGS := -s -w -X meshvpn.local/core/internal/version.Version=$(VERSION) \
           -X meshvpn.local/core/internal/version.Commit=$(COMMIT)
SERVER_LDFLAGS := $(LDFLAGS) -X main.Version=$(VERSION) -X main.Commit=$(COMMIT)

export PATH := $(TOOLS_DIR):$(PATH)


.PHONY: vectors-check hooks-test engine-src
.PHONY: help hooks tools check fmt fmt-check vet lint test secrets build dist build-windows-check check-windows check-android clean \
        test-compat $(addprefix test-,$(MODULES))

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  %-12s %s\n",$$1,$$2}'

hooks: ## Enable repository git hooks (umbrella and submodules)
	git config core.hooksPath .githooks
	git submodule foreach --quiet 'git config core.hooksPath .githooks'
	@echo "hooks enabled: $$(git config core.hooksPath)"

tools: ## Install dev tools into ./.tools
	GOBIN=$(TOOLS_DIR) $(GO) install github.com/zricethezav/gitleaks/v8@$(GITLEAKS_VERSION)
	GOBIN=$(TOOLS_DIR) $(GO) install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@$(GOLANGCI_LINT_VERSION)
	GOBIN=$(TOOLS_DIR) $(GO) install github.com/bufbuild/buf/cmd/buf@$(BUF_VERSION)

check: fmt-check vet lint test secrets vectors-check hooks-test ## Everything CI would run

check-quick: ## Like check, but tests run with -short (pathsim at 1/10 of the seeds): for iterations
	@$(MAKE) --no-print-directory check TESTFLAGS=-short

# Test runs from all worktrees queue on one lock instead of competing for the CPU:
# five parallel `pathsim -race` runs made each one several times slower.
TEST_LOCK ?= /tmp/meshvpn-test.lock
LOCKED = flock $(TEST_LOCK)
TESTFLAGS ?=

engine-src: ## Fetch the pinned engine sources (sing-box-lx) once
	@engine/third_party/fetch.sh

hooks-test: ## Test git hook rules in a temporary repository
	@tools/test-hooks.sh

vectors-check: ## Regenerate reference vectors and fail if any differ
	@tools/vectors-check.sh

# Build tags per module: sets `tags` inside the per-module shell loops.
MODTAGS = tags=; if [ "$$m" = client ]; then tags='$(CLIENT_TAGS)'; elif [ "$$m" = engine ]; then tags='$(ENGINE_TAGS)'; elif [ "$$m" = server ]; then tags='$(SERVER_TAGS)'; fi

# Go files of a module, without fetched third-party sources.
GOFILES = find . -path ./third_party -prune -o -name '*.go' -print0

fmt: ## Format Go code
	@for m in $(MODULES); do (cd $$m && $(GOFILES) | xargs -0 -r gofmt -s -w); done

fmt-check:
	@out=$$(for m in $(MODULES); do (cd $$m && $(GOFILES) | xargs -0 -r gofmt -s -l); done); \
	if [ -n "$$out" ]; then echo "gofmt needed:"; echo "$$out"; exit 1; fi

vet: engine-src ## go vet all modules
	@for m in $(MODULES); do echo "vet $$m"; $(MODTAGS); (cd $$m && $(GO) vet -tags "$$tags" ./...) || exit 1; done

# staticcheck SA4023 panics on api/internal/.../dbstore; drop the exception once fixed upstream.
lint: engine-src ## golangci-lint (skipped if not installed)
	@if command -v golangci-lint >/dev/null; then \
	  for m in $(MODULES); do echo "lint $$m"; $(MODTAGS); extra=""; [ $$m = api ] && extra="--disable staticcheck"; (cd $$m && golangci-lint run --config $(CURDIR)/.golangci.yml --build-tags "$$tags" $$extra ./...) || exit 1; done; \
	else echo "lint: golangci-lint not installed (make tools), skipped"; fi

test: $(addprefix test-,$(MODULES)) ## Run all tests

$(addprefix test-,$(filter-out client engine server lab,$(MODULES))): test-%:
	@echo "test $*"; cd $* && $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) ./...

test-server: engine-src
	@echo "test server"; cd server && $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) -tags '$(SERVER_TAGS)' ./...

# Lab tests include tagged e2e tests (extsub, awg) and compat tests.
# Vision inside sing-vmess trips Go's -race checkptr on unsafe slice->bytes.Reader
# conversion, so checkptr is disabled here (like engine TestVision*/TestXray* and
# client TestXray*).
test-lab: engine-src
	@echo "test lab"; cd lab && $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) -tags '$(CLIENT_TAGS)' -gcflags=all=-d=checkptr=0 ./...

# Vision inside sing-vmess trips Go's -race checkptr on unsafe slice->bytes.Reader
# conversion, so TestVision* and TestXray* run separately with checkptr disabled.
test-engine: engine-src
	@echo "test engine"; cd engine && $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) -tags '$(ENGINE_TAGS)' -skip '^(TestVision|TestXray)' ./...
	@echo "test engine: Vision/Xray"; cd engine && $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) -tags '$(ENGINE_TAGS)' -gcflags=all=-d=checkptr=0 -run '^(TestVision|TestXray)' ./meshbox/

# Client tests run with the engine tags. The Xray conformance tests
# (client/engine/xray*_test.go) run separately against a pinned local Xray
# (tools/fetch-xray.sh) and skip, with a message, only when it cannot be
# fetched. Vision trips checkptr inside sing-vmess, so only that run turns
# checkptr off.
test-client: engine-src
	@echo "test client"; cd client && $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) -tags '$(CLIENT_TAGS)' -skip '^TestXray' ./...
	@echo "test client: Xray conformance"; \
	if [ -n "$$MESHVPN_XRAY" ]; then :; \
	elif xray=$$(tools/fetch-xray.sh); then export MESHVPN_XRAY="$$xray"; \
	elif [ "$$MESHVPN_REQUIRE_XRAY" = 1 ]; then echo "test client: ERROR: Xray unavailable (MESHVPN_REQUIRE_XRAY=1)"; exit 1; \
	else echo "test client: WARNING: Xray unavailable (offline?), the Xray conformance tests skip"; fi; \
	cd client && $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) -tags '$(CLIENT_TAGS)' -gcflags=all=-d=checkptr=0 -run '^TestXray' -v ./engine/

test-compat: engine-src ## Run headless third-party client compatibility matrix (lab/compat)
	@echo "test compat"; \
	if xray=$$(tools/fetch-xray.sh); then export MESHVPN_XRAY="$$xray"; \
	else echo "test compat: WARNING: Xray unavailable (offline?)"; fi; \
	if sb=$$(lab/compat/fetch-singbox.sh); then export MESHVPN_SINGBOX="$$sb"; \
	else echo "test compat: WARNING: sing-box unavailable (offline?)"; fi; \
	if hy=$$(lab/compat/fetch-hysteria.sh); then export MESHVPN_HYSTERIA="$$hy"; \
	else echo "test compat: WARNING: hysteria unavailable (offline?)"; fi; \
	if mh=$$(lab/compat/fetch-mihomo.sh); then export MESHVPN_MIHOMO="$$mh"; \
	else echo "test compat: WARNING: mihomo unavailable (offline?)"; fi; \
	cd lab && MESHVPN_COMPAT=1 $(LOCKED) $(GO) test -race -count=1 $(TESTFLAGS) -tags '$(CLIENT_TAGS)' -gcflags=all=-d=checkptr=0 -run '^TestCompat' -v ./compat/...

secrets: ## Scan git history (gitleaks) and tracked files (private denylist)
	@if command -v gitleaks >/dev/null; then gitleaks git --no-banner --redact --config .gitleaks.toml . ; \
	else echo "secrets: gitleaks not installed (make tools), skipped"; fi
	@if [ -f .private/denylist.txt ]; then \
	  if git ls-files -z | xargs -0 grep -F -l -f <(grep -vE '^\s*(#|$$)' .private/denylist.txt) 2>/dev/null; then \
	    echo "secrets: tracked files contain private literals (see above)"; exit 1; fi; fi

build: engine-src ## Build binaries for linux/amd64 and windows/amd64 into ./bin
	@mkdir -p $(BIN_DIR)
	cd core   && GOOS=linux   GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -ldflags '$(LDFLAGS)' -o $(BIN_DIR)/linux-amd64/   ./cmd/...
	cd client && GOOS=linux   GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -tags '$(CLIENT_TAGS)' -ldflags '$(LDFLAGS)' -o $(BIN_DIR)/linux-amd64/   ./cmd/...
	cd server && GOOS=linux   GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -tags '$(SERVER_TAGS)' -ldflags '$(SERVER_LDFLAGS)' -o $(BIN_DIR)/linux-amd64/   ./cmd/meshd
	cd core   && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -ldflags '$(LDFLAGS)' -o $(BIN_DIR)/windows-amd64/ ./cmd/meshctl
	cd client && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 $(GO) build -trimpath -tags '$(CLIENT_TAGS)' -ldflags '$(LDFLAGS)' -o $(BIN_DIR)/windows-amd64/ ./cmd/...

dist: build ## Package ./bin into reproducible archives and SHA256SUMS under ./dist
	@python3 tools/dist.py --version '$(VERSION)' --bin-dir '$(BIN_DIR)' --dist-dir '$(DIST_DIR)'

check-windows: engine-src ## Vet and compile tests for Windows (GOOS=windows GOARCH=amd64)
	@for m in core server client; do \
	  echo "check-windows $$m"; \
	  $(MODTAGS); \
	  (cd $$m && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 $(GO) vet -tags "$$tags" ./... && \
	   GOOS=windows GOARCH=amd64 CGO_ENABLED=0 $(GO) test -exec /bin/true -tags "$$tags" ./...) || exit 1; \
	done

build-windows-check: check-windows

check-android: engine-src ## Vet and compile tests for Android (GOOS=android GOARCH=arm64)
	@echo "check-android client"; \
	(cd client && GOOS=android GOARCH=arm64 CGO_ENABLED=0 $(GO) vet -tags '$(CLIENT_TAGS)' ./... && \
	 GOOS=android GOARCH=arm64 CGO_ENABLED=0 $(GO) test -exec /bin/true -tags '$(CLIENT_TAGS)' ./...)

clean: ## Remove build output
	rm -rf $(BIN_DIR) $(DIST_DIR)
