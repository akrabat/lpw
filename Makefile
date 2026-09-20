# lpw is built as a small app bundle rather than a bare executable, because only
# a bundle can carry an embedded provisioning profile. That profile is what
# grants the keychain-access-groups entitlement, without which the data
# protection keychain refuses Touch ID protected items with OSStatus -34018.

BUNDLE_ID ?= com.19ft.lpw
PROFILE ?= profile/lpw.provisionprofile
PREFIX ?= $(HOME)/Applications
LINK_DIR ?= $(HOME)/bin

# Which signing certificate to use. Left empty, it follows the profile. Use
# this for when that short name matches more than one certificate, such as an
# Apple Development one per team: set to a full common name or a SHA-1 from
# `security find-identity -v -p codesigning`.
IDENTITY ?=

# Only used for Developer ID signing, and it needs network access. Clear it
# with `make TIMESTAMP=` to build offline.
TIMESTAMP ?= --timestamp

# Where bash-completion 2 looks for per-user completions. Set it to something
# else, such as $(shell brew --prefix)/etc/bash_completion.d, to install
# elsewhere. Version 1 does not read this directory and needs a line in
# ~/.bashrc to source it.
COMPLETION_DIR ?= $(or $(XDG_DATA_HOME),$(HOME)/.local/share)/bash-completion/completions

# Copy a profile from somewhere else with
# `make fetch-profile PROFILE_SRC=~/Downloads/lpw.provisionprofile`.
PROFILE_SRC ?=

SRC := src/main.swift

# src/main.swift owns the version number. Read it back out so the bundle agrees.
VERSION := $(shell sed -n 's/^let version = "\(.*\)"$$/\1/p' src/main.swift)
BUILD := build
APP := $(BUILD)/lpw.app
EXEC := $(APP)/Contents/MacOS/lpw

.PHONY: all install install-completion uninstall fetch-profile profile-info clean

all: $(APP)

# The profile is checked inside the recipe rather than named as a prerequisite,
# because make splits target names on whitespace and Xcode's profile directory
# has a space in it.
# Makefile is a prerequisite so that changing BUNDLE_ID, IDENTITY or PROFILE
# rebuilds and re-signs rather than leaving a bundle built under the old ones.
$(APP): $(SRC) Info.plist.in lpw.entitlements.in Makefile
	@test -f "$(PROFILE)" || { \
		echo "Missing $(PROFILE)"; \
		echo "Get a profile as described in README.md, then run one of:"; \
		echo "    make fetch-profile PROFILE_SRC=~/Downloads/lpw.provisionprofile"; \
		echo "    make fetch-profile"; \
		exit 1; \
	}
	@test -n "$(VERSION)" || { \
		echo "No version in $(SRC). It must read: let version = \"x.y.z\""; \
		exit 1; \
	}
	@rm -rf $(APP)
	@mkdir -p $(APP)/Contents/MacOS
	swiftc -O -o $(EXEC) $(SRC)
	@sed -e 's|@BUNDLE_ID@|$(BUNDLE_ID)|g' -e 's|@VERSION@|$(VERSION)|g' \
		Info.plist.in > $(APP)/Contents/Info.plist
	@cp "$(PROFILE)" $(APP)/Contents/embedded.provisionprofile
	@security cms -D -i "$(PROFILE)" > $(BUILD)/profile.plist
	@team=$$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" $(BUILD)/profile.plist) && \
		identity="$(IDENTITY)" && \
		stamp="" && \
		if /usr/libexec/PlistBuddy -c "Print :ProvisionedDevices" \
			$(BUILD)/profile.plist >/dev/null 2>&1; then \
			[ -n "$$identity" ] || identity="Apple Development"; \
		else \
			[ -n "$$identity" ] || identity="Developer ID Application"; \
			stamp="$(TIMESTAMP)"; \
		fi && \
		sed -e "s|@APP_ID@|$$team.$(BUNDLE_ID)|g" -e "s|@TEAM@|$$team|g" \
			lpw.entitlements.in > $(BUILD)/lpw.entitlements && \
		echo "signing for team $$team as $$team.$(BUNDLE_ID) with \"$$identity\"" && \
		codesign --force --options runtime $$stamp \
			--entitlements $(BUILD)/lpw.entitlements \
			--sign "$$identity" $(APP)
	@codesign --verify --verbose=2 $(APP) 2>&1 | sed 's/^/  /'

# Copies a profile into the project, either the one named by PROFILE_SRC or the
# best match Xcode has on disk. A Developer ID profile downloaded from the
# portal has to be named explicitly, as nothing files it anywhere predictable.
# Rerun this whenever the profile is renewed. The built bundle is dropped on a
# successful copy, since it holds a copy of the old profile and was signed with
# whatever identity that one implied.
fetch-profile:
	@mkdir -p profile
	@if [ -n "$(PROFILE_SRC)" ]; then \
		security cms -D -i "$(PROFILE_SRC)" > /tmp/lpw-scan.plist 2>/dev/null || { \
			echo "$(PROFILE_SRC) is not a provisioning profile"; exit 1; }; \
		id=$$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" \
			/tmp/lpw-scan.plist 2>/dev/null); \
		case "$$id" in \
			*".$(BUNDLE_ID)"|*".*") ;; \
			*) echo "$(PROFILE_SRC) grants $$id, which does not cover $(BUNDLE_ID)"; \
				exit 1;; \
		esac; \
		cp "$(PROFILE_SRC)" profile/lpw.provisionprofile; \
		rm -rf $(APP); \
		echo "copied $(PROFILE_SRC)"; \
		/usr/libexec/PlistBuddy -c "Print :Name" /tmp/lpw-scan.plist; \
		exit 0; \
	fi; \
	devid=""; exact=""; wild=""; \
	for dir in "$(HOME)/Library/Developer/Xcode/UserData/Provisioning Profiles" \
			"$(HOME)/Library/MobileDevice/Provisioning Profiles"; do \
		[ -d "$$dir" ] || continue; \
		for p in "$$dir"/*.provisionprofile; do \
			[ -e "$$p" ] || continue; \
			security cms -D -i "$$p" > /tmp/lpw-scan.plist 2>/dev/null || continue; \
			id=$$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" \
				/tmp/lpw-scan.plist 2>/dev/null); \
			if /usr/libexec/PlistBuddy -c "Print :ProvisionedDevices" \
				/tmp/lpw-scan.plist >/dev/null 2>&1; then \
				devices=yes; \
			else \
				devices=no; \
			fi; \
			case "$$id:$$devices" in \
				*".$(BUNDLE_ID):no") devid="$$p";; \
				*".$(BUNDLE_ID):yes") exact="$$p";; \
				*".*:"*) wild="$$p";; \
			esac; \
		done; \
	done; \
	found="$${devid:-$${exact:-$$wild}}"; \
	if [ -n "$$found" ]; then \
		cp "$$found" profile/lpw.provisionprofile; \
		rm -rf $(APP); \
		echo "copied $$found"; \
		security cms -D -i "$$found" > /tmp/lpw-scan.plist; \
		/usr/libexec/PlistBuddy -c "Print :Name" /tmp/lpw-scan.plist; \
	else \
		echo "no provisioning profile found for $(BUNDLE_ID). See README.md."; \
		exit 1; \
	fi

# Shows what the provisioning profile actually grants, which is the first thing
# to check when signing starts failing.
profile-info:
	@test -f "$(PROFILE)" || { echo "Missing $(PROFILE)"; exit 1; }
	@security cms -D -i "$(PROFILE)" > /tmp/lpw-profile.plist
	@/usr/libexec/PlistBuddy -c "Print :Name" -c "Print :TeamIdentifier:0" \
		-c "Print :ExpirationDate" /tmp/lpw-profile.plist
	@/usr/libexec/PlistBuddy -c "Print :Entitlements:keychain-access-groups" /tmp/lpw-profile.plist
	@if /usr/libexec/PlistBuddy -c "Print :ProvisionedDevices" /tmp/lpw-profile.plist 2>/dev/null; then \
		echo "development profile, signs with \"Apple Development\""; \
	else \
		echo "(no device list) Developer ID profile, signs with \"Developer ID Application\""; \
	fi

install: $(APP) install-completion
	@mkdir -p $(PREFIX)
	rm -rf $(PREFIX)/lpw.app
	cp -R $(APP) $(PREFIX)/lpw.app
	ln -sf $(PREFIX)/lpw.app/Contents/MacOS/lpw $(LINK_DIR)/lpw
	@echo "installed $(PREFIX)/lpw.app, linked $(LINK_DIR)/lpw"

install-completion:
	@mkdir -p $(COMPLETION_DIR)
	cp completions/lpw.bash $(COMPLETION_DIR)/lpw
	@echo "installed $(COMPLETION_DIR)/lpw"

uninstall:
	rm -f $(LINK_DIR)/lpw
	rm -f $(COMPLETION_DIR)/lpw
	rm -rf $(PREFIX)/lpw.app

clean:
	rm -rf $(BUILD)
