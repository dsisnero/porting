CRYSTAL ?= crystal
SHARDS ?= shards
TARGET := porting
BIN := bin/$(TARGET)
BACKEND_FLAGS := -Dporting_native -Dporting_sqlite -Dporting_process

.PHONY: install update sidecars format format-check docs-lint lint build \
	build-full grammars test test-full clean

install:
	$(SHARDS) install --skip-postinstall --skip-executables

update:
	$(SHARDS) update

# This checkout lives on an exFAT volume, which leaves AppleDouble ._* sidecars
# that can confuse format/test discovery. Strip them before reading the tree.
sidecars:
	@find src spec docs skills scripts grammars -name '._*' -delete 2>/dev/null || true

format: sidecars
	$(CRYSTAL) tool format src spec

format-check: sidecars
	$(CRYSTAL) tool format --check src spec

docs-lint:
	rumdl check .

lint: format-check docs-lint
	ameba src spec

build: sidecars
	$(SHARDS) build $(TARGET)

build-full: sidecars
	$(SHARDS) build $(TARGET) $(BACKEND_FLAGS)

GRAMMAR_LANGS ?= go,rust,java,crystal,ruby,python,typescript,tsx,javascript,csharp,sml
grammars:
	$(CRYSTAL) run scripts/build_grammars.cr -- --out grammars \
	  --source-dir temp/grammars-src --languages $(GRAMMAR_LANGS)

# The specs execute bin/porting, so build it first.
test: build
	$(CRYSTAL) spec

# Keep the full-backend binary in place while running the matching specs.
test-full: build-full
	$(CRYSTAL) spec $(BACKEND_FLAGS)

clean:
	rm -rf ./temp
	mkdir -p ./temp
	rm -f $(BIN) $(BIN).dwarf
	rm -f grammars/libtree-sitter-*
