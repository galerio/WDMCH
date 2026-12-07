# WDMCH Linux 6.18 Multi-Distro USB Installer Builder
SHELL := /bin/bash

BUILD_DIR ?= build
DIST_DIR  ?= dist
VENDOR_DIR ?= vendor-blobs
CONFIG_FILE ?= config/wdmch-install.conf.example

.PHONY: help lint test test-config test-layout test-safety test-direct test-clean-boot test-update test-usb-automount test-phase1-fixes test-audit-regressions test-gui gui \
        fetch fetch-kit clean-boot sataboot rescue rescue-tools rootfs-debian13 rootfs-alpine build-usb boot-update clean

help:
	@echo "WDMCH Linux 6.18 Multi-Distro Installer"
	@echo ""
	@echo "Desktop GUI Application (Windows, Linux, macOS):"
	@echo "  make gui             Launch the WDMCH Desktop GUI Installer (cd gui && npm start)"
	@echo ""
	@echo "Validation & Tests (safe, no hardware required):"
	@echo "  make lint            Run shellcheck on all shell scripts"
	@echo "  make test            Run full automated test suite (config, disk layout, OP, guards)"
	@echo "  make test-gui        Validate GUI locales, JS syntax, and run GUI unit tests"
	@echo ""
	@echo "Quick-start (download prebuilt kit from GitHub Releases):"
	@echo "  make fetch-kit       Download & SHA-256 verify prebuilt kit into $(DIST_DIR)/usb-tree/"
	@echo ""
	@echo "Build targets from scratch (run on Linux x86_64/arm64 host or CI):"
	@echo "  make fetch           Download & verify pinned kernel 6.18.59 + modules + build static verona-tool"
	@echo "  make sataboot        Build clean SATA boot initrd (sataboot-rootfs.bin)"
	@echo "  make rescue          Build USB rescue installer initrd (rescue.root.sata.cpio.gz_pad.img)"
	@echo "  make rootfs-debian13 Build minimal Debian 13 (Trixie) ARM64 rootfs tarball"
	@echo "  make rootfs-alpine   Build minimal Alpine 3.24 ARM64 rootfs tarball"
	@echo "  make rescue-tools    Stage ARM64 sfdisk/lsblk/mkfs payload/rescue-tools.tar.xz"
	@echo "  make build-usb       Assemble complete USB staging tree in $(DIST_DIR)/usb-tree/"
	@echo "  make boot-update     Build compact OTA/USB boot-update tarball in $(DIST_DIR)/"
	@echo "  make clean           Remove $(BUILD_DIR) and $(DIST_DIR)"

lint:
	@command -v shellcheck >/dev/null 2>&1 || { echo "ERROR: shellcheck not found"; exit 1; }
	shellcheck -S warning \
		builder/*.sh \
		installer/*.sh \
		installer/lib/*.sh \
		provisioning/*.sh \
		provisioning/debian/*.sh \
		provisioning/alpine/*.sh \
		tests/*.sh

test: test-config test-layout test-safety test-direct test-clean-boot test-update test-usb-automount test-phase1-fixes test-audit-regressions
	@echo "ALL TESTS PASSED."

test-config:
	bash tests/test-config-parser.sh

test-layout:
	bash tests/test-disk-layout.sh

test-safety:
	bash tests/test-safety-guards.sh

test-direct:
	bash tests/test-direct-flash.sh

test-clean-boot:
	bash tests/test-clean-boot.sh

test-update:
	bash tests/test-wdmch-update.sh

test-usb-automount:
	bash tests/test-usb-automount.sh

test-phase1-fixes:
	bash tests/test-phase1-fixes.sh

test-audit-regressions:
	bash tests/test-audit-regressions.sh

test-gui:
	cd gui && npm run lint && npm test

gui:
	cd gui && npm start

fetch:
	bash builder/fetch-upstream.sh "$(BUILD_DIR)"

fetch-kit:
	bash builder/fetch-kit.sh --dest "$(DIST_DIR)/usb-tree"

clean-boot:
	bash builder/build-clean-boot-parts.sh "$(BUILD_DIR)"

sataboot: fetch
	bash builder/build-sataboot-initrd.sh "$(BUILD_DIR)"

rescue: fetch
	bash builder/build-rescue-initrd.sh "$(BUILD_DIR)"

rootfs-debian13:
	bash builder/build-rootfs-debian13.sh "$(BUILD_DIR)"

rootfs-alpine:
	bash builder/build-rootfs-alpine.sh "$(BUILD_DIR)"

rescue-tools: rootfs-alpine
	bash builder/build-rescue-tools.sh "$(BUILD_DIR)"

build-usb: fetch clean-boot sataboot rescue rootfs-debian13 rootfs-alpine rescue-tools
	bash builder/assemble-usb-tree.sh "$(BUILD_DIR)" "$(DIST_DIR)" "$(VENDOR_DIR)"

boot-update:
	bash builder/build-boot-update.sh "$(DIST_DIR)/usb-tree" "$(DIST_DIR)" dev

clean:
	rm -rf "$(BUILD_DIR)" "$(DIST_DIR)"
