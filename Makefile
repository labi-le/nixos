.DEFAULT_GOAL := switch

HOSTNAME := $(shell hostname)
MAX_JOBS ?= $(shell c=$$(nproc); q=$$((c / 4)); echo $$((q > 0 ? q : 1)))
CPUS ?= 1
HARDWARE_FILE := hosts/hardware-$(HOSTNAME).nix
MEMORY_HIGH ?= 25%
MEMORY_MAX ?= 31.25%
SCOPE := systemd-run --user --scope --quiet -p MemoryHigh=$(MEMORY_HIGH) -p MemoryMax=$(MEMORY_MAX) -p MemorySwapMax=0 --
BUILD_FLAGS := --max-jobs $(MAX_JOBS) --cores $(CPUS)
HOST ?= $(HOSTNAME)
ROOT ?= /mnt

disko:
	sudo nix --experimental-features "nix-command flakes" run github:nix-community/disko -- --mode disko ./disko.nix

fix-flake:
	@git add --intent-to-add .

dry-run:
	@$(SCOPE) nix build .#nixosConfigurations.$(HOSTNAME).config.system.build.toplevel --dry-run $(BUILD_FLAGS)

switch:
	$(SCOPE) sudo nixos-rebuild switch --flake ./#$(HOSTNAME) --impure $(BUILD_FLAGS) --show-trace

generate-hardware: 
	@echo "Generating hardware configuration for $(HOSTNAME)"
	@sudo nixos-generate-config --show-hardware-config > $(HARDWARE_FILE)
	@echo "Hardware configuration saved to $(HARDWARE_FILE)"

fmt:
	nix-shell -p nixfmt deadnix --command 'nixfmt . && deadnix --edit modules hosts/configuration.nix hosts/configuration-fx516.nix hosts/configuration-notebook.nix hosts/configuration-server.nix home-manager pkgs flake.nix overlays.nix settings.nix agenix-rules.nix disko.nix shell.nix'

gate-matrix:
	@python3 modules/jcode/gate-matrix.py

routes-check:
	@python3 .omp/nix-control-mcp/routes_test.py

upgrade:
	nix flake update && $(SCOPE) sudo nixos-rebuild switch --flake ./#$(HOSTNAME) --impure $(BUILD_FLAGS)

boot:
	$(SCOPE) sudo nixos-rebuild boot --flake ./#$(HOSTNAME) --impure $(BUILD_FLAGS) --install-bootloader

cleanup: boot
	sudo nix-collect-garbage -d && make switch

optimise:
	nix-store --optimise

.PHONY: test lint dump gate-matrix routes-check bootstrap-livecd

test:
	@bun test modules/omp
	@nix run nixpkgs#lua5_4 -- modules/maki/tests/commit_gate_test.lua
	@nix run nixpkgs#lua5_4 -- modules/maki/tests/snapcompact_test.lua
	@bash modules/tmux/test-naming.sh
	@python3 modules/monitoring/openwrt-murmur-collector-test.py
	@python3 .omp/nix-control-mcp/routes_test.py

lint:
	@nix run nixpkgs#deadnix -- -f modules hosts/configuration.nix hosts/configuration-fx516.nix hosts/configuration-notebook.nix hosts/configuration-server.nix home-manager pkgs flake.nix overlays.nix settings.nix agenix-rules.nix disko.nix shell.nix
	@nix run nixpkgs#statix -- check .
dump:
	@{ \
		echo "=== START PROJECT CODE DUMP ==="; \
		echo ""; \
		echo "=== PROJECT TREE ==="; \
		nix run nixpkgs#tree -- . || echo "(tree failed)"; \
		echo ""; \
		find modules/nixvim -type f \( \
			-name "*.go" -o \
			-name "*.yml" -o \
			-name "*.yaml" -o \
			-name "*.proto" -o \
			-name "*.mod" -o \
			-name "*.sum" -o \
			-name "*.nix" -o \
			-name "Makefile" \
		\) | sort | while read file; do \
			echo "=== FILE: $$file ==="; \
			cat "$$file"; \
			echo ""; \
		done; \
	} | wl-copy


agenix-rekey:
	@echo "Rekeying agenix secrets accessible from $(HOSTNAME)..."
	@AGENIX=$$(command -v agenix); \
	AGE=$$(command -v age); \
	PQ="$$HOME/.ssh/age_pq_identity"; \
	failed=0; \
	for secret in $$(find secrets -name '*.age' -type f ! -path 'secrets/keys/*' | sort); do \
		if [ -f "$$PQ" ] && "$$AGE" -d -i "$$PQ" "$$secret" >/dev/null 2>&1; then \
			if EDITOR=: "$$AGENIX" -e "$$secret" -i "$$PQ"; then \
				echo "Rekeyed $$secret"; \
			else \
				failed=1; \
				echo "$$secret:" >&2; \
			fi; \
			continue; \
		fi; \
		if ! sudo "$$AGE" -d -i /etc/ssh/ssh_host_ed25519_key "$$secret" >/dev/null 2>&1; then \
			echo "Skipping $$secret (not accessible from $(HOSTNAME))"; \
			continue; \
		fi; \
		if sudo env EDITOR=: "$$AGENIX" -e "$$secret" -i /etc/ssh/ssh_host_ed25519_key; then \
			sudo chown "$$(id -u):$$(id -g)" "$$secret"; \
			echo "Rekeyed $$secret"; \
		else \
			failed=1; \
			echo "$$secret:" >&2; \
		fi; \
	done; \
	exit $$failed


restore-keys:
	@echo "decrypt ssh key for $(HOSTNAME)..."
	@if [ ! -f "secrets/keys/$(HOSTNAME)_ssh_host_ed25519_key.age" ]; then \
		echo "key not found for $(HOSTNAME) in secrets/keys/"; \
		exit 1; \
	fi
	@if ! age -d secrets/keys/$(HOSTNAME)_ssh_host_ed25519_key.age > /tmp/ssh_key_restored; then \
		echo "Decryption failed! Host key NOT restored."; \
		rm -f /tmp/ssh_key_restored; \
		exit 1; \
	fi
	@sudo mv /tmp/ssh_key_restored /etc/ssh/ssh_host_ed25519_key
	@sudo ssh-keygen -y -f /etc/ssh/ssh_host_ed25519_key | sudo tee /etc/ssh/ssh_host_ed25519_key.pub > /dev/null
	@sudo chmod 600 /etc/ssh/ssh_host_ed25519_key
	@sudo chmod 644 /etc/ssh/ssh_host_ed25519_key.pub
	@sudo chown root:root /etc/ssh/ssh_host_ed25519_key*
	@if [ -f "secrets/keys/$(HOSTNAME)_age_pq_identity.age" ]; then \
		mkdir -p "$$HOME/.ssh"; \
		chmod 700 "$$HOME/.ssh"; \
		tmp=$$(mktemp); \
		if age -d "secrets/keys/$(HOSTNAME)_age_pq_identity.age" > "$$tmp"; then \
			install -m 0600 "$$tmp" "$$HOME/.ssh/age_pq_identity"; \
			rm -f "$$tmp"; \
			echo "age pq identity restored for $(HOSTNAME)"; \
		else \
			rm -f "$$tmp"; \
			echo "Decryption failed! age pq identity NOT restored." >&2; \
			exit 1; \
		fi; \
	fi
	@echo "key restored for $(HOSTNAME)"

backup-keys:
	@echo "backup ssh key from $(HOSTNAME)..."
	@if [ ! -f "/etc/ssh/ssh_host_ed25519_key" ]; then \
		echo "ed25519 key not found in /etc/ssh/"; \
		exit 1; \
	fi
	@mkdir -p secrets/keys
	@sudo cat /etc/ssh/ssh_host_ed25519_key | age -p > secrets/keys/$(HOSTNAME)_ssh_host_ed25519_key.age
	@echo "key for $(HOSTNAME) encrypted and saved"
	@if [ -f "$$HOME/.ssh/age_pq_identity" ]; then \
		tmp=$$(mktemp); \
		if age -p < "$$HOME/.ssh/age_pq_identity" > "$$tmp"; then \
			install -m 0644 "$$tmp" secrets/keys/$(HOSTNAME)_age_pq_identity.age; \
			rm -f "$$tmp"; \
			echo "age pq identity for $(HOSTNAME) encrypted and saved"; \
		else \
			rm -f "$$tmp"; \
			echo "Encryption failed! age pq identity backup NOT updated." >&2; \
			exit 1; \
		fi; \
	fi
	@echo "commit: git add secrets/keys/ && git commit -m 'Backup key for $(HOSTNAME)'"

backup-root-keys:
	@echo "backing up root ssh key from /root/.ssh/id_rsa..."
	@if ! sudo test -f "/root/.ssh/id_rsa"; then \
		echo "root key not found in /root/.ssh/id_rsa"; \
		exit 1; \
	fi
	@mkdir -p secrets/keys
	@sudo cat /root/.ssh/id_rsa | age -p > secrets/keys/$(HOSTNAME)_root_id_rsa.age
	@echo "root key for $(HOSTNAME) encrypted and saved"

restore-root-keys:
	@echo "decrypting root ssh key for $(HOSTNAME)..."
	@if [ ! -f "secrets/keys/$(HOSTNAME)_root_id_rsa.age" ]; then \
		echo "root key not found in secrets/keys/"; \
		exit 1; \
	fi
	@sudo mkdir -p /root/.ssh
	@sudo chmod 700 /root/.ssh
	@age -d secrets/keys/$(HOSTNAME)_root_id_rsa.age | sudo tee /root/.ssh/id_rsa > /dev/null
	@sudo ssh-keygen -y -f /root/.ssh/id_rsa | sudo tee /root/.ssh/id_rsa.pub > /dev/null
	@sudo chmod 600 /root/.ssh/id_rsa
	@sudo chmod 644 /root/.ssh/id_rsa.pub
	@sudo chown -R root:root /root/.ssh
	@echo "root key restored for $(HOSTNAME)"

bootstrap-livecd:
	@if [ ! -d "hosts" ] || { [ ! -f "hosts/configuration-$(HOST).nix" ] && [ "$(HOST)" != "pc" ]; }; then \
		echo "Run from the repository root (/mnt/home/labile/nix) with HOST=<pc|fx516|notebook|server>"; \
		exit 1; \
	fi
	@if ! mountpoint -q "$(ROOT)"; then \
		echo "$(ROOT) is not a mountpoint; mount target / and /boot under $(ROOT) first"; \
		exit 1; \
	fi
	@if [ ! -f "secrets/keys/$(HOST)_ssh_host_ed25519_key.age" ]; then \
		echo "key not found: secrets/keys/$(HOST)_ssh_host_ed25519_key.age"; \
		exit 1; \
	fi
	@echo "Decrypting SSH key for $(HOST)..."
	@if ! age -d "secrets/keys/$(HOST)_ssh_host_ed25519_key.age" > /tmp/bootstrap_ssh_key; then \
		rm -f /tmp/bootstrap_ssh_key; \
		exit 1; \
	fi
	@chmod 600 /tmp/bootstrap_ssh_key
	@ssh-keygen -y -f /tmp/bootstrap_ssh_key > /tmp/bootstrap_ssh_key.pub
	@sudo install -d -m 0755 "$(ROOT)/etc/ssh"
	@sudo install -m 0600 -o 0 -g 0 /tmp/bootstrap_ssh_key "$(ROOT)/etc/ssh/ssh_host_ed25519_key"
	@sudo install -m 0644 -o 0 -g 0 /tmp/bootstrap_ssh_key.pub "$(ROOT)/etc/ssh/ssh_host_ed25519_key.pub"
	@sudo install -d -m 0700 -o 1000 -g 100 "$(ROOT)/home/labile/.ssh"
	@sudo install -m 0600 -o 1000 -g 100 /tmp/bootstrap_ssh_key "$(ROOT)/home/labile/.ssh/id_ed25519"
	@sudo install -m 0644 -o 1000 -g 100 /tmp/bootstrap_ssh_key.pub "$(ROOT)/home/labile/.ssh/id_ed25519.pub"
	@sudo install -d -m 0700 -o 0 -g 0 /root/.ssh
	@sudo install -m 0600 -o 0 -g 0 /tmp/bootstrap_ssh_key /root/.ssh/id_ed25519
	@sudo install -m 0644 -o 0 -g 0 /tmp/bootstrap_ssh_key.pub /root/.ssh/id_ed25519.pub
	@rm -f /tmp/bootstrap_ssh_key /tmp/bootstrap_ssh_key.pub
	@if [ ! -f "secrets/keys/$(HOST)_age_pq_identity.age" ]; then \
		echo "age pq identity not found: secrets/keys/$(HOST)_age_pq_identity.age"; \
		exit 1; \
	fi
	@if ! age -d "secrets/keys/$(HOST)_age_pq_identity.age" > /tmp/bootstrap_age_pq_identity; then \
		rm -f /tmp/bootstrap_age_pq_identity; \
		exit 1; \
	fi
	@chmod 600 /tmp/bootstrap_age_pq_identity
	@sudo install -d -m 0700 -o 1000 -g 100 "$(ROOT)/home/labile/.ssh"
	@sudo install -m 0600 -o 1000 -g 100 /tmp/bootstrap_age_pq_identity "$(ROOT)/home/labile/.ssh/age_pq_identity"
	@rm -f /tmp/bootstrap_age_pq_identity
	@echo "Generating hosts/hardware-$(HOST).nix from $(ROOT)..."
	@sudo nixos-generate-config --root "$(ROOT)" --show-hardware-config > "hosts/hardware-$(HOST).nix"
	@sudo chown -R 1000:100 "$(ROOT)/home/labile"
	@echo "Installing NixOS configuration .#$(HOST) into $(ROOT)..."
	@sudo nixos-install --root "$(ROOT)" --flake ".#$(HOST)" --impure --no-root-passwd $(BUILD_FLAGS)

