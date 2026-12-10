GUILE ?= guile
GUILD ?= guild

SOURCES = module/sandy/bindings.scm module/sandy/repl.scm
OBJECTS = $(SOURCES:module/%.scm=build/%.go)

all: $(OBJECTS)

build/%.go: module/%.scm
	@mkdir -p $(dir $@)
	$(GUILD) compile -L module -o $@ $<

build/sandy/repl.go: build/sandy/bindings.go

check: all
	$(GUILE) --no-auto-compile -L module -C build tests/sandbox-tests.scm
	sh tests/launcher-tests.sh

clean:
	rm -rf build

.PHONY: all check clean
