
SHELL := /bin/sh

VERSION := $(shell cat VERSION)
PREFIX ?= $(HOME)/.local
DESTDIR ?=
FORCE ?=

bindir     := $(DESTDIR)$(PREFIX)/bin
libexecdir := $(DESTDIR)$(PREFIX)/libexec/colloquy
docdir     := $(DESTDIR)$(PREFIX)/share/doc/colloquy
assetsdir  := $(DESTDIR)$(PREFIX)/share/colloquy-agent-assets

.PHONY: release-check installed-check help dist mcpb mcpb-sc lint-packaging check-packaging lint-secrets surface export-check verify-install install uninstall link

.DEFAULT_GOAL := help

help:
	@echo "colloquy $(VERSION) — make targets:"
	@echo "  make install          install under PREFIX (default \$$HOME/.local); only bin/colloquy goes on PATH"
	@echo "  make uninstall        remove what install placed; never state or config"
	@echo "  make link             contributor install: symlink this checkout's bin/colloquy"
	@echo "  make dist             build dist/colloquy-$(VERSION).tar.gz + .sha256 from packaging/manifest.txt"
	@echo "  make mcpb             build dist/colloquy-$(VERSION)-unsigned.mcpb, a thin Claude Desktop extension (local use)"
	@echo "  make mcpb-sc          build dist/colloquy-$(VERSION).mcpb, a self-contained Desktop extension (python3 only)"
	@echo "  make check-packaging  make dist, then lint-packaging --require-clean on the tarball"
	@echo "  make lint-secrets     make dist, then gitleaks over the tracked tree and the tarball (skips without gitleaks)"
	@echo "  make surface          first-contact gate: front screen, help width, first touch, error messages, MCP parity"
	@echo "  make export-check HANDLES=<file>  public-export gate: lint-private self-test, then --worktree --handles <file>"
	@echo "  make verify-install   make dist, then the clean-machine install/serve/uninstall proof"
	@echo "  make installed-check  after an upgrade: installed CLI, daemon and Claude plugin all at $(VERSION)"
	@echo "  make check            core regression gates plus mod lint/tests"
	@echo "  make claude-plugin    build the offline candidate marketplace"
	@echo "  make lint-mod test-mod  host capability gate and native mod tests"
	@echo "  make lint-comments    comment ratchet: no shipped file above packaging/comment-baseline.tsv"
	@echo "  make lint-comments-update  lower the baseline after removing comments (never raises it)"
	@echo "  make test-plugin-native  configured native request-boundary probe"
	@echo "  make test-plugin-health  real minute-poll and UI-token probe"
	@echo "  make test-plugin-default  defaults-only installation acceptance"
	@echo "  make help             this list"
	@echo "knobs: PREFIX=$(PREFIX)  DESTDIR=<staging root>  FORCE=1 (override dependency preflight after Python selection)"

dist: claude-plugin
	./hooks/colloquy-python --exec scripts/build-dist.py --manifest packaging/manifest.txt \
	  --exclude packaging/public-export.exclude --exclude packaging/private-export.exclude \
	  --version-file VERSION --out dist

mcpb:
	./hooks/colloquy-python --exec scripts/build-mcpb.py --out dist

mcpb-sc:
	./hooks/colloquy-python --exec scripts/build-mcpb-sc.py --out dist

lint-packaging: dist
	./scripts/lint-packaging.sh --require-clean "dist/colloquy-$(VERSION).tar.gz"

check-packaging: lint-packaging

surface:
	./scripts/probe-surface.sh
	./scripts/probe-help-width.sh
	./scripts/probe-first-touch.sh
	./scripts/probe-error-messages.sh
	./scripts/probe-agents-snippet.sh
	./scripts/probe-mcp-parity.sh

release-check:
	HANDLES="$(HANDLES)" ./scripts/release-check.sh

installed-check:
	./scripts/check-install-skew.sh

export-check:
	@if [ -z "$(HANDLES)" ]; then \
	  echo "export-check: HANDLES=<file> is required (one live handle per line; never commit it)" >&2; \
	  exit 2; \
	fi
	./scripts/lint-private.sh --self-test
	./scripts/lint-private.sh --worktree --handles "$(HANDLES)"

lint-secrets: dist
	./scripts/lint-secrets.sh $(SECRETS_ARGS)

verify-install: dist
	./scripts/verify-install.sh --tarball "dist/colloquy-$(VERSION).tar.gz" $(VERIFY_ARGS)

# Remove a tree install may have left read-only. A tree copied with cp -R
# from a read-only source (an extracted tarball under chmod a-w, a package
# build root) keeps its modes, and as a non-root user neither cp nor rm can
# then replace it. A symlink is removed, never followed.
rmtree = if [ -L "$(1)" ]; then rm -f "$(1)"; \
  elif [ -e "$(1)" ]; then chmod -R u+w "$(1)" && rm -rf "$(1)"; fi

prunepyc = find "$(1)" \( -name __pycache__ -type d -prune -exec rm -rf {} + \) \
  -o \( -name '*.pyc' -type f -exec rm -f {} + \)

install:
	@./bin/colloquy --resolve-python >/dev/null
	@echo "== dependency preflight (colloquy doctor --preflight) =="
	@if ./bin/colloquy doctor --preflight; then \
	  : ; \
	elif [ "$(FORCE)" = "1" ]; then \
	  echo "install: *** WARNING: preflight FAILED — proceeding under FORCE=1; the installed tool may not work ***" >&2; \
	else \
	  echo "install: ABORTING before any write — preflight reported a missing hard dependency (FORCE=1 overrides)" >&2; \
	  exit 1; \
	fi
	@$(call rmtree,$(libexecdir).new)
	mkdir -p "$(bindir)" "$(libexecdir).new/lib/colloquy"
	install -m 0755 bin/colloquy bin/colloquyd "$(libexecdir).new/"
	install -m 0644 VERSION "$(libexecdir).new/VERSION"
	for f in lib/colloquy/*.py; do \
	  install -m 0644 "$$f" "$(libexecdir).new/lib/colloquy/" || exit 1; \
	done
	if [ -d hooks ]; then \
	  cp -R hooks "$(libexecdir).new/hooks" \
	  && chmod -R u+w "$(libexecdir).new/hooks" \
	  && $(call prunepyc,$(libexecdir).new/hooks) \
	  && chmod 0755 "$(libexecdir).new/hooks/colloquy-hook-render"; \
	fi
	@$(call rmtree,$(libexecdir).old)
	@if [ -e "$(libexecdir)" ]; then \
	  chmod -R u+w "$(libexecdir)" && mv "$(libexecdir)" "$(libexecdir).old"; \
	fi
	mv "$(libexecdir).new" "$(libexecdir)"
	@$(call rmtree,$(libexecdir).old)
	@$(call rmtree,$(docdir))
	mkdir -p "$(docdir)"
	install -m 0644 README.md LICENSE CHANGELOG.md "$(docdir)/"
	if [ -d deploy ]; then \
	  cp -R deploy "$(docdir)/deploy" && chmod -R u+w "$(docdir)/deploy" \
	  && $(call prunepyc,$(docdir)/deploy); \
	fi
	@# the docs keep their artifact-relative layout here
	@# (docs/AUDIT.md, not AUDIT.md), and every file they link to or cite
	@# is placed beside them at the same relative path, 0644, as reading
	@# material. Flattened, AUDIT's ../scripts/ evidence links and README's
	@# links into docs/, hooks/ and deploy/ pointed at nothing (67 dead on
	@# v0.16.0). The list comes from the docs' own links, so it cannot drift
	@# from them; probe-doc-links.py --installed holds the result.
	@python=$$(./bin/colloquy --resolve-python) || exit 1; \
	targets=$$("$$python" -I scripts/probe-doc-links.py --list-targets .) || exit 1; \
	for f in $$targets; do \
	  mkdir -p "$(docdir)/$$(dirname "$$f")" \
	  && install -m 0644 "$$f" "$(docdir)/$$f" || exit 1; \
	done; \
	echo "installed $$(printf '%s\n' $$targets | wc -l | tr -d ' ') docs and cited files under $(docdir)"
	@$(call rmtree,$(assetsdir))
	if [ -d agent-assets ]; then \
	  cp -R agent-assets "$(assetsdir)" && chmod -R u+w "$(assetsdir)" \
	  && $(call prunepyc,$(assetsdir)); \
	fi
	mkdir -p "$(assetsdir)"
	@# The Claude Code plugin is added from this installed copy, never from
	@# the source tree: Claude Code reads a directory marketplace in place, so
	@# one added from an extracted tarball breaks when that is cleaned up.
	@# A clone has no dist/, so build straight into the install (the source
	@# tree is not written). probe-plugin-install-path.sh holds this.
	if [ -d dist/claude-plugin ]; then \
	  cp -R dist/claude-plugin "$(assetsdir)/claude-plugin"; \
	elif [ -f scripts/build-claude-plugin.py ]; then \
	  ./hooks/colloquy-python --exec scripts/build-claude-plugin.py --out "$(assetsdir)/claude-plugin" >/dev/null; \
	fi
	if [ -d "$(assetsdir)/claude-plugin" ]; then \
	  chmod -R u+w "$(assetsdir)/claude-plugin" \
	  && $(call prunepyc,$(assetsdir)/claude-plugin); \
	fi
	ln -sfn ../libexec/colloquy/colloquy "$(bindir)/colloquy"
	@echo "installed colloquy $(VERSION): $(bindir)/colloquy -> ../libexec/colloquy/colloquy"
	@if [ -z "$(DESTDIR)" ] && [ -d "$(assetsdir)/claude-plugin" ]; then \
	  echo "Claude Code plugin (optional): claude plugin marketplace add \"$(assetsdir)/claude-plugin\""; \
	  echo "  then: claude plugin install colloquy@colloquy-local"; \
	fi
	@# P2: say so when the one thing put on PATH is not on PATH. stderr, and
	@# the exit status is unchanged. A DESTDIR staging build is not a PATH
	@# the packager will run from, so it stays quiet there.
	@if [ -z "$(DESTDIR)" ]; then \
	  case ":$$PATH:" in \
	    *":$(PREFIX)/bin:"*|*":$(PREFIX)/bin/:"*) ;; \
	    *) echo "note: $(PREFIX)/bin is not on PATH; add: export PATH=\"$(PREFIX)/bin:\$$PATH\"" >&2 ;; \
	  esac; \
	fi
	@# the CLI is not the whole upgrade. Say so here, on stderr
	@# and without failing the install, when an installed colloquy Claude Code
	@# plugin is another version; `make installed-check` is the failing gate.
	@if [ -z "$(DESTDIR)" ] && ! ./scripts/check-install-skew.sh --plugin-only >/dev/null 2>&1; then \
	  echo "note: the Claude Code plugin is not $(VERSION):" >&2; \
	  ./scripts/check-install-skew.sh --plugin-only 2>&1 | sed -n 's/^  FAIL plugin  /  /p' >&2; \
	  echo "      then run: make installed-check" >&2; \
	fi

uninstall:
	rm -f "$(bindir)/colloquy"
	@$(call rmtree,$(libexecdir))
	@$(call rmtree,$(libexecdir).new)
	@$(call rmtree,$(libexecdir).old)
	@$(call rmtree,$(docdir))
	@$(call rmtree,$(assetsdir))
	@rmdir "$(bindir)" 2>/dev/null || true
	@rmdir "$(DESTDIR)$(PREFIX)/libexec" 2>/dev/null || true
	@rmdir "$(DESTDIR)$(PREFIX)/share/doc" 2>/dev/null || true
	@rmdir "$(DESTDIR)$(PREFIX)/share" 2>/dev/null || true
	@echo "uninstalled from $(DESTDIR)$(PREFIX)"
	@seen=" "; \
	for d in "$(DESTDIR)$(PREFIX)/share/colloquy" \
	         "$${XDG_DATA_HOME:-$$HOME/.local/share}/colloquy" \
	         "$${COLLOQUY_HOME:-}" "$${COLLOQUY_DB:-}"; do \
	  [ -n "$$d" ] && [ -e "$$d" ] || continue; \
	  case "$$seen" in *" $$d "*) continue ;; esac; \
	  seen="$$seen$$d "; \
	  echo "kept state: $$d (uninstall never removes state)"; \
	done; \
	c="$${XDG_CONFIG_HOME:-$$HOME/.config}/colloquy"; \
	if [ -e "$$c" ]; then echo "kept config: $$c (uninstall never removes config)"; fi

link:
	mkdir -p "$(bindir)"
	ln -sfn "$(CURDIR)/bin/colloquy" "$(bindir)/colloquy"
	@echo "linked: $(bindir)/colloquy -> $(CURDIR)/bin/colloquy"

.PHONY: check check-core lint-mod test-mod lint-comments lint-comments-update

lint-comments:
	./hooks/colloquy-python --exec scripts/lint-comments.py --self-test
	./hooks/colloquy-python --exec scripts/lint-comments.py

lint-comments-update:
	./hooks/colloquy-python --exec scripts/lint-comments.py --update-baseline
check: check-core lint-mod test-mod

check-core:
	scripts/regression-digest.sh
	scripts/regression-hostile.sh
	sh scripts/smoke-bash32.sh
	scripts/lint-shellcheck.sh
	$(MAKE) surface
	scripts/lint-doc-status.sh
	scripts/lint-dead-bash.sh
	$(MAKE) lint-comments
	scripts/lint-private.sh --worktree
	scripts/probe-doctor-matrix.sh
	hooks/conformance.sh
	scripts/probe-claude-hook.sh
	./hooks/colloquy-python --exec scripts/probe-daemon-logs.py

lint-mod:
	scripts/lint-mod-capabilities.sh

test-mod:
	scripts/test-mod.sh

.PHONY: claude-plugin
claude-plugin:
	./hooks/colloquy-python --exec scripts/build-claude-plugin.py

.PHONY: test-plugin-native test-plugin-default
test-plugin-native: claude-plugin
	./hooks/colloquy-python --exec scripts/probe-claude-plugin.py

test-plugin-default: claude-plugin
	./hooks/colloquy-python --exec scripts/probe-claude-plugin.py --defaults

.PHONY: test-plugin-health
test-plugin-health: claude-plugin
	./hooks/colloquy-python --exec scripts/probe-claude-plugin.py --health
