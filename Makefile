NAME := Feather
SCHEME := Feather
PLATFORMS := iphoneos maccatalyst

TMP := $(TMPDIR)/$(NAME)
PKG_CACHE ?= $(TMP)/pkgcache
CERT_JSON_URL := https://cert.appmaster.app/pack.json
CERT_JSON_FALLBACK := https://backloop.dev/pack.json

.PHONY: all clean deps $(PLATFORMS)

all: $(PLATFORMS)

clean:
	rm -rf $(TMP)
	rm -rf packages
	rm -rf Payload

deps:
	rm -rf deps || true
	mkdir -p deps

	curl -fsSL --retry 3 "$(CERT_JSON_URL)" -o cert.json || curl -fsSL --retry 3 "$(CERT_JSON_FALLBACK)" -o cert.json
	jq -r '.cert' cert.json > deps/server.crt
	jq -j '.key1, .key2' cert.json > deps/server.pem
	jq -r '.info.domains.commonName' cert.json > deps/commonName.txt

	# in-app updater tweak (injected into every app the store signs; its "Update now" opens appmaster://update/<bundle id>). A failure here must not
	# break the store build: the store simply skips the injection when the dylib is missing.
	xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=14.0 -dynamiclib -fobjc-arc -O2 \
		-Wno-deprecated-declarations -framework UIKit -framework Foundation \
		-install_name @rpath/AMUpdate.dylib -o deps/AMUpdate.dylib AMUpdate/AMUpdate.m \
		|| echo "WARNING: AMUpdate.dylib failed to build (the in-app updater will be missing)"


$(PLATFORMS): deps
	rm -rf _build

	@if [ "$@" = "iphoneos" ]; then \
		DEST="generic/platform=iOS"; \
	else \
		DEST="generic/platform=macOS,variant=Mac Catalyst"; \
	fi; \
	xcodebuild \
		-project Feather.xcodeproj \
		-scheme $(SCHEME) \
		-configuration Release \
		-destination "$$DEST" \
		-derivedDataPath $(TMP)/$@ \
		-skipPackagePluginValidation \
		-clonedSourcePackagesDirPath SourcePackages \
		-packageCachePath "$(PKG_CACHE)" \
		CODE_SIGNING_ALLOWED=NO \
		ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES=NO

	mkdir -p _build/Payload
	cp -R _build/Applications/*.app _build/Payload/AppMaster.app
	chmod -R 0755 _build/Payload/AppMaster.app

	@if [ "$@" = "iphoneos" ]; then \
		PLIST="_build/Payload/AppMaster.app/Info.plist"; \
		/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.appmaster.app" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Delete :BGTaskSchedulerPermittedIdentifiers" "$$PLIST" >/dev/null 2>&1 || true; \
		/usr/libexec/PlistBuddy -c "Add :BGTaskSchedulerPermittedIdentifiers array" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Add :BGTaskSchedulerPermittedIdentifiers:0 string com.appmaster.app.userTask.*" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Set :CFBundleName AppMaster" "$$PLIST" || /usr/libexec/PlistBuddy -c "Add :CFBundleName string AppMaster" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName AppMaster" "$$PLIST" || /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string AppMaster" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Print :CFBundleURLTypes" "$$PLIST" >/dev/null 2>&1 || /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" "$$PLIST"; \
		N=0; \
		while /usr/libexec/PlistBuddy -c "Print :CFBundleURLTypes:$$N" "$$PLIST" >/dev/null 2>&1; do N=$$((N+1)); done; \
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$$N dict" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$$N:CFBundleURLName string app.appmaster.update" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$$N:CFBundleURLSchemes array" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$$N:CFBundleURLSchemes:0 string appmaster" "$$PLIST"; \
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$$N:CFBundleURLSchemes:1 string appmasterstore" "$$PLIST"; \
	fi

	codesign --force --sign - --timestamp=none _build/Payload/AppMaster.app
	cp deps/* _build/Payload/AppMaster.app/ || true

	mkdir -p packages

	@if [ "$@" = "iphoneos" ]; then \
		ditto -c -k --sequesterRsrc --keepParent _build/Payload "packages/AppMaster.ipa"; \
	else \
		ditto -c -k --sequesterRsrc --keepParent _build/Payload/AppMaster.app "packages/AppMaster_Catalyst.zip"; \
	fi
