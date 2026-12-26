BUILD_DIR ?= .build
SWIFTFLAGS ?= -O
SOURCES := $(sort $(shell find src -type f -name '*.swift'))

$(BUILD_DIR)/capslock-pro: $(SOURCES) THIRD_PARTY_NOTICES.md Makefile
	mkdir -p "$(@D)"
	swiftc $(SWIFTFLAGS) $(SOURCES) -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __notices -Xlinker THIRD_PARTY_NOTICES.md -o "$@.tmp"
	mv -f "$@.tmp" "$@"

.PHONY: test
test:
	python3 tests/test_macos.py
