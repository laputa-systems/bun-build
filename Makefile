export TMPDIR := $(CURDIR)/.work/tmp
XSH ?= sh bootstrap/buildlib-tasks
XSHT ?= sh bootstrap/xsht
HOST_OS := $(shell uname -s)
HOST_ARCH := $(shell uname -m)
ifeq ($(HOST_OS),Darwin)
TARGET ?= aarch64-apple-darwin
else ifeq ($(filter aarch64 arm64,$(HOST_ARCH)),$(HOST_ARCH))
TARGET ?= aarch64-unknown-linux-musl
else
TARGET ?= x86_64-unknown-linux-musl
endif
CASE ?= all
CACHE ?= off

.PHONY: fetch doctor configure build package verify update-tip test lint clean

fetch:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh fetch --target $(TARGET)

doctor: fetch
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh doctor --target $(TARGET)

configure: fetch
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh configure --target $(TARGET)

build: fetch
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh build --target $(TARGET) --jobs $(or $(JOBS),2) --cache $(CACHE)

package:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh package --target $(TARGET)

verify:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh verify --target $(TARGET)

update-tip:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh update-tip

test:
	mkdir -p "$(TMPDIR)"
	TARGET=$(TARGET) JOBS=$(or $(JOBS),2) $(XSH) build.xsh controller-test --case $(CASE)

lint:
	mkdir -p "$(TMPDIR)"
	$(XSHT) check build.xsh scripts tests .github/actions

clean:
	@for artifact in ./build ./dist ./.work/inputs ./.work/tools; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./build ./dist ./.work/inputs ./.work/tools
