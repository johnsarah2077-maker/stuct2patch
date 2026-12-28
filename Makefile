# Keyhole - standalone arm64 iOS dylib
#
#   PerAppProxy hook layer (fishhook connect/getaddrinfo + NSURLSession swizzle
#   + two-finger long-press panel) + embedded sing-box core (gomobile bridge in
#   ./mobile) + Clash API for subscriptions, latency tests and node switching.
#
# Cross-compiled with Xcode's clang (no Theos / Logos / CydiaSubstrate), so it
# runs under LiveContainer TweakLoader, TrollFools, or any dylib injector.
# `make` itself has to run on macOS (CI: GitHub Actions macos runner).

SDKROOT           ?= $(shell xcrun --sdk iphoneos --show-sdk-path)
DEPLOYMENT_TARGET ?= 15.0
ARCH              ?= arm64

# Version is injected by CI (tag / run number + short sha).
VERSION           ?= 0.1.0-dev
BUILD_ID          ?= local

# 1 = link the embedded sing-box core (build/Keyholecore.xcframework required)
# 0 = hook layer only (fine for UI / panel iteration, shows "core unavailable")
WITH_CORE         ?= 1
CORE_XCFRAMEWORK  ?= build/Keyholecore.xcframework
CORE_FRAMEWORK_NAME ?= Keyholecore

CC      := xcrun --sdk iphoneos clang
SOURCES := $(wildcard src/*.m) src/fishhook.c
OUTPUT  := build/Keyhole.dylib
BUILDINFO := build/KHBuildInfo.h
GOMOBILE := $(shell command -v gomobile 2>/dev/null || echo "$(shell go env GOPATH 2>/dev/null)/bin/gomobile")
CORE_TAGS ?= with_quic,with_utls,with_wireguard,with_clash_api

CFLAGS := \
	-arch $(ARCH) \
	-dynamiclib \
	-isysroot "$(SDKROOT)" \
	-miphoneos-version-min=$(DEPLOYMENT_TARGET) \
	-Ibuild \
	-fobjc-arc \
	-fvisibility=hidden \
	-Wall -Wextra -Wno-unused-parameter -Wno-unused-command-line-argument \
	-framework Foundation -framework UIKit -framework CFNetwork \
	-framework AVFoundation -framework MobileCoreServices \
	-Wl,-install_name,@rpath/Keyhole.dylib \
	-Wl,-undefined,dynamic_lookup

CORE_SLICE := $(shell ls -d $(CORE_XCFRAMEWORK)/ios* 2>/dev/null | head -1)
ifeq ($(WITH_CORE),1)
# `make core` itself must be able to run before the xcframework exists.
ifneq ($(filter core,$(MAKECMDGOALS)),core)
ifeq ($(CORE_SLICE),)
$(error WITH_CORE=1 but $(CORE_XCFRAMEWORK) has no ios slice - run 'make core' first, or build with WITH_CORE=0)
endif
CORE_FRAMEWORK := $(CORE_SLICE)/$(CORE_FRAMEWORK_NAME).framework
CFLAGS += \
	-DKH_WITH_CORE=1 \
	-fmodules \
	-F"$(CORE_SLICE)" \
	-framework $(CORE_FRAMEWORK_NAME) \
	-Wl,-force_load,$(CORE_FRAMEWORK)/$(CORE_FRAMEWORK_NAME)
endif
endif

.PHONY: all core package verify clean

all: $(OUTPUT)

# Build the gomobile xcframework that embeds sing-box (needs Go + gomobile).
# Output name depends on gomobile's naming rules, so glob it and normalize to
# $(CORE_XCFRAMEWORK) (build/Keyholecore.xcframework).
core:
	@mkdir -p build
	GOFLAGS=-mod=mod go mod tidy
	$(GOMOBILE) bind -v -target ios -libname=keyholecore -tags "$(CORE_TAGS)" \
		-ldflags "-s -w -X github.com/sagernet/sing-box/constant.Version=v1.13.7" ./mobile
	@found=""; \
	for d in *.xcframework mobile/*.xcframework; do \
	  if [ -d "$$d" ]; then found="$$d"; break; fi; \
	done; \
	if [ -z "$$found" ]; then echo "ERROR: gomobile produced no xcframework"; ls -la; exit 1; fi; \
	rm -rf $(CORE_XCFRAMEWORK); \
	mv "$$found" $(CORE_XCFRAMEWORK); \
	echo "==> $(CORE_XCFRAMEWORK) (from $$found)"; \
	ls -la $(CORE_XCFRAMEWORK); \
	find $(CORE_XCFRAMEWORK) -maxdepth 3 | head -40

$(BUILDINFO):
	@mkdir -p build
	@printf '#define KH_BUILD_VERSION @"%s"\n#define KH_BUILD_ID @"%s"\n#define KH_BUILD_VERSION_C "%s"\n#define KH_BUILD_ID_C "%s"\n' \
		"$(VERSION)" "$(BUILD_ID)" "$(VERSION)" "$(BUILD_ID)" > $@
	@echo "==> version $(VERSION)+$(BUILD_ID)"

$(OUTPUT): $(SOURCES) $(BUILDINFO)
	@mkdir -p build
	$(CC) $(CFLAGS) $(SOURCES) -o $(OUTPUT)
	@if command -v codesign >/dev/null 2>&1; then \
		codesign --force --sign - "$(OUTPUT)" && echo "==> ad-hoc signed (codesign)"; \
		codesign --verify --verbose=2 "$(OUTPUT)"; \
	elif command -v ldid >/dev/null 2>&1; then \
		ldid -S "$(OUTPUT)" && echo "==> ad-hoc signed (ldid)"; \
	else \
		echo "==> WARNING: no signer (codesign/ldid) found - iOS dlopen rejects unsigned dylibs"; \
	fi

package: all
	@rm -rf build/pkg && mkdir -p build/pkg
	@cp "$(OUTPUT)" build/pkg/Keyhole.dylib
	@printf '%s\n' "$(VERSION)+$(BUILD_ID)" > build/pkg/VERSION.txt
	@(cd build/pkg && zip -qry ../Keyhole.zip .)
	@cp "$(OUTPUT)" "build/Keyhole-$(VERSION).dylib"
	@cp build/Keyhole.zip "build/Keyhole-$(VERSION).zip"
	@printf '%s\n' "$(VERSION)+$(BUILD_ID)" > build/VERSION.txt
	@echo "==> build/Keyhole.dylib  (stable name, import this)"
	@echo "==> build/Keyhole-$(VERSION).dylib"
	@echo "==> build/Keyhole.zip / build/Keyhole-$(VERSION).zip"
	@echo "==> build/VERSION.txt  ($(VERSION)+$(BUILD_ID))"

verify:
	@test -f "$(OUTPUT)" || { echo "ERROR: $(OUTPUT) missing - run 'make package' first"; exit 1; }
	@file "$(OUTPUT)"
	@ls -lh "$(OUTPUT)"
	@echo "==> code signature:"
	@(ldid -h "$(OUTPUT)" 2>/dev/null | head -5) || true
	@(codesign -dv "$(OUTPUT)" 2>&1 | head -5) || true
	@(codesign --verify --verbose=2 "$(OUTPUT)" 2>&1 | head -3) || true
	@xcrun --sdk iphoneos otool -L "$(OUTPUT)" || true
	@echo "==> embedded version string:"
	@strings "$(OUTPUT)" | grep -m1 'Keyhole/' || echo "WARNING: version string not found"

clean:
	rm -rf build
