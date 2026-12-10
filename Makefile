# rpi-kiosk — reproducible Chromium kiosk image for Raspberry Pi 5
#
#   make setup    # clone pi-gen, create .env from the example
#   make image    # render config + build the .img.xz in pi-gen/deploy
#   make verify   # assert the built image contains what it should
#   make flash DEVICE=/dev/rdiskN
#
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

VERSION   := $(shell cat VERSION)
ENV_FILE  ?= .env
PIGEN_DIR := pi-gen
DEPLOY    := $(PIGEN_DIR)/deploy
IMG_XZ    := $(shell ls -t $(DEPLOY)/*.img.xz 2>/dev/null | head -n1)

.PHONY: help setup config stage image verify flash release clean distclean

help:
	@echo "rpi-kiosk $(VERSION)"
	@echo
	@grep -hE '^[a-z]+:.*## ' $(MAKEFILE_LIST) \
		| sed -E 's/:.*## /|/' | awk -F'|' '{printf "  %-10s %s\n", $$1, $$2}'

# ---------------------------------------------------------------------------
setup: ## One-time: fetch pi-gen, create .env, check Docker
	@if [ ! -f $(ENV_FILE) ]; then \
		cp .env.example $(ENV_FILE); \
		echo "created $(ENV_FILE) from .env.example — fill in WIFI_SSID, WIFI_PSK, KIOSK_URL"; \
	fi
	@if [ ! -d $(PIGEN_DIR)/.git ] && [ ! -f $(PIGEN_DIR)/build.sh ]; then \
		echo ">> fetching pi-gen (arm64 branch)"; \
		git submodule update --init --depth 1 $(PIGEN_DIR); \
	fi
	@docker info >/dev/null 2>&1 || { echo "error: Docker is not running (start Docker Desktop)"; exit 1; }
	@echo "setup ok"

config: ## Render pi-gen config and stage-kiosk/files from .env
	@ENV_FILE=$(ENV_FILE) ./scripts/gen-config.sh

stage: config ## Copy stage-kiosk into the pi-gen tree
	@rsync -a --delete stage-kiosk/ $(PIGEN_DIR)/stage-kiosk/
	@# Only the kiosk stage should be exported; skip the stock "-lite" image.
	@touch $(PIGEN_DIR)/stage2/SKIP_IMAGES
	@# pi-gen replaces /etc/resolv.conf after every stage; our resolver policy
	@# (tailnet resolver first) must win, so that sub-stage is skipped.
	@touch $(PIGEN_DIR)/export-image/03-network/SKIP
	@echo "staged $(PIGEN_DIR)/stage-kiosk"

image: stage ## Build the image (45-70 min cold, ~15 min incremental)
	@# Keep the build container so a failed build can be resumed instead of
	@# re-running debootstrap: `make image` continues an existing container.
	@cd $(PIGEN_DIR) && if docker ps -a --format '{{.Names}}' | grep -qx pigen_work; then \
		echo ">> continuing the existing build container"; \
		CONTINUE=1 PRESERVE_CONTAINER=1 ./build-docker.sh; \
	else \
		PRESERVE_CONTAINER=1 ./build-docker.sh; \
	fi
	@echo
	@ls -lh $(DEPLOY)/*.img.xz 2>/dev/null || ls -lh $(DEPLOY)/

verify: ## Mount the built image and assert its contents
	@./scripts/verify-image.sh

flash: ## Write the built image to an SD card: make flash DEVICE=/dev/rdiskn
	@test -n "$(DEVICE)" || { echo "usage: make flash DEVICE=/dev/rdiskN (see: diskutil list)"; exit 1; }
	@test -n "$(IMG_XZ)" || { echo "no image in $(DEPLOY) — run make image"; exit 1; }
	@echo "About to write $(IMG_XZ) to $(DEVICE)."
	@echo "This ERASES the device. Ctrl-C to abort."; read -r _;
	diskutil unmountDisk "$(DEVICE)"
	xz -dc "$(IMG_XZ)" | sudo dd of="$(DEVICE)" bs=4m
	sync
	@echo "done — eject with: diskutil eject $(DEVICE)"

release: ## Tag a release: make release NEW_VERSION=0.2.0
	@test -n "$(NEW_VERSION)" || { echo "usage: make release NEW_VERSION=0.2.0"; exit 1; }
	@echo "$(NEW_VERSION)" > VERSION
	git add VERSION
	git commit -m "chore(release): v$(NEW_VERSION)"
	git tag -a "v$(NEW_VERSION)" -m "v$(NEW_VERSION)"
	@echo "tagged v$(NEW_VERSION) — push with: git push --follow-tags"

clean: ## Remove build output (keeps the apt package cache)
	rm -rf $(PIGEN_DIR)/deploy build/verify.img
distclean: clean ## Also drop work dirs, the build container and rendered config
	docker rm -fv pigen_work 2>/dev/null || true
	rm -rf $(PIGEN_DIR)/work $(PIGEN_DIR)/stage-kiosk $(PIGEN_DIR)/config stage-kiosk/files/*
