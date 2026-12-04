PYTHON ?= sh bootstrap/buildlib-run --
TARGET ?= aarch64-apple-darwin
CASE ?= all
CACHE ?= off

.PHONY: fetch doctor configure build package verify update-tip test lint clean

fetch:
	$(PYTHON) build.py fetch --target $(TARGET)

doctor: fetch
	$(PYTHON) build.py doctor --target $(TARGET)

configure: fetch
	$(PYTHON) build.py configure --target $(TARGET)

build: fetch
	$(PYTHON) build.py build --target $(TARGET) --jobs $(or $(JOBS),2) --cache $(CACHE)

package:
	$(PYTHON) build.py package --target $(TARGET)

verify:
	$(PYTHON) build.py verify --target $(TARGET)

update-tip:
	$(PYTHON) build.py update-tip

test:
	TARGET=$(TARGET) JOBS=$(or $(JOBS),2) $(PYTHON) build.py controller-test --case $(CASE)

lint:
	uv run --frozen ruff check build.py buildsys tests .github/actions
	uv run --frozen ty check build.py buildsys tests .github/actions

clean:
	@for artifact in ./build ./dist ./.work/inputs ./.work/tools ./.ruff_cache; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./build ./dist ./.work/inputs ./.work/tools ./.ruff_cache
