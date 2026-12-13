# Common objective-git developer commands. Run `make help` for the list.
#
# Targets deliberately mirror the steps in .github/workflows/BuildPR.yml so the
# two stay in sync; the CI step each one matches is named below.
# Changing a command here means changing it there too, and the other way round.
#
#   deps      "script/bootstrap" and "script/update_libgit2"
#   test      "Test project" (commented out in CI for now)
#   check-headers  "Check public headers"
#   check-headers-ios  "Check iOS public headers" (the ios-headers job)
#   archive   "Archive project"
#
# Override the architecture on an Intel Mac or for a cross build:
#   make build ARCH=x86_64

ARCH ?= $(shell uname -m)

WORKSPACE := ObjectiveGitFramework.xcworkspace
SCHEME := ObjectiveGit Mac
DESTINATION := platform=macOS,arch=$(ARCH)

LIBGIT2_ARCHIVE := External/libgit2.a
LIBGIT2_BUILD_DIR := External/libgit2/build

# Set to a path to have xcodebuild write an .xcresult bundle, which is where CI
# reads failed unit test results back out of a test run.
RESULT_BUNDLE ?=
RESULT_BUNDLE_ARG := $(if $(RESULT_BUNDLE),-resultBundlePath $(RESULT_BUNDLE))

# The test dependencies (Nimble, Quick, ZipArchive) declare macOS 10.15, which
# Xcode 27 refuses to build ("supported deployment target versions is 12.0 to
# ..."), and Quick has no newer release. Building every target in the
# workspace for the framework's own minimum, macOS 13.0, gets past that and
# changes nothing for ObjectiveGit itself. Drop this once the dependencies
# raise their own targets.
DEPLOYMENT_TARGET_OVERRIDES := MACOSX_DEPLOYMENT_TARGET=13.0

XCODEBUILD := xcodebuild -workspace $(WORKSPACE) -scheme "$(SCHEME)" ARCHS="$(ARCH)" $(DEPLOYMENT_TARGET_OVERRIDES)

# The iOS framework, built for arm64 devices and the arm64 simulator without
# signing: check-headers-ios only needs what the build stages, not an app to
# run. The iOS test dependencies need iOS 15.0 for the same reason as the
# macOS override above.
#
# deps-ios and xcodebuild both get IOS_DEPLOYMENT_TARGET, so the libraries
# Xcode links are built for the same iOS as the framework. Override it with
#   make check-headers-ios IPHONEOS_DEPLOYMENT_TARGET=16.0
# An empty value counts as unset, as it does in the dependency scripts.
IOS_DEPLOYMENT_TARGET := $(or $(IPHONEOS_DEPLOYMENT_TARGET),15.0)
IOS_SCHEME := ObjectiveGit iOS
IOS_DESTINATIONS := "generic/platform=iOS Simulator" "generic/platform=iOS"
IOS_XCODEBUILD := xcodebuild -workspace $(WORKSPACE) -scheme "$(IOS_SCHEME)" ARCHS=arm64 \
	CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=$(IOS_DEPLOYMENT_TARGET)

MAKEFILE := $(firstword $(MAKEFILE_LIST))

# Column the map target lines its descriptions up in.
MAP_WIDTH := 24

.PHONY: help map git-submodule-sync git-submodule-check deps bootstrap \
	libgit2-clean build test check-headers deps-ios check-headers-ios archive clean \
	git-clean-dry-run

help: ## Show this help
	@grep -hE '^[A-Za-z][A-Za-z0-9_.-]*:.*## ' $(MAKEFILE_LIST) \
		| awk -F':.*## ' '{printf "  %-20s %s\n", $$1, $$2}'

# Reads the edges out of make's own rule database, so a target that gains a
# prerequisite appears here without anyone maintaining a second copy of the
# graph. The descriptions alongside are the help text above, in a column.
map: ## Show which targets pull in which, with the help text
	@{ make -pnr -f $(MAKEFILE) 2>/dev/null \
	   | sed -n 's/^\([a-zA-Z][A-Za-z0-9_.-]*\):\([^=]*\)$$/EDGE \1\2/p' \
	   | grep -v '^EDGE $(MAKEFILE)' | sort -u; \
	   sed -n 's/^\([a-zA-Z][A-Za-z0-9_.-]*\):.*## \(.*\)$$/DESC \1 \2/p' $(MAKEFILE_LIST); } \
	| awk -v width=$(MAP_WIDTH) '$$1 == "EDGE" { target = $$2; $$1 = ""; $$2 = ""; sub(/^ +/, ""); prerequisites[target] = $$0; order[++found] = target; next } \
	       $$1 == "DESC" { target = $$2; $$1 = ""; $$2 = ""; sub(/^ +/, ""); description[target] = $$0; next } \
	       function label(indent, name,   left) { \
	           left = indent name; \
	           return (name in description ? sprintf("%-" width "s - %s", left, description[name]) : left) \
	       } \
	       function walk(name, indent,   i, count, needs) { \
	           count = split(prerequisites[name], needs, " "); \
	           for (i = 1; i <= count; i++) { print label(indent "\\_ ", needs[i]); walk(needs[i], indent "   ") } \
	       } \
	       END { \
	           if (found == 0) exit 1; \
	           print "Make Targets Map _______________________________________________________________"; print ""; \
	           print "Targets that pull something in _________"; print ""; \
	           for (i = 1; i <= found; i++) if (prerequisites[order[i]] != "") { print label("", order[i]); walk(order[i], ""); print "" } \
	           print "Targets that stand alone _______________"; print ""; \
	           for (i = 1; i <= found; i++) if (prerequisites[order[i]] == "") print label("", order[i]) \
	       }' \
	|| { echo "map: no targets found in $(MAKEFILE)" >&2; exit 1; }

git-submodule-sync: ## Check out the submodules at the revisions this tree wants
	git submodule sync --recursive
	git submodule update --init --recursive

# Locally this warns and carries on, since parking a submodule on a commit of
# your own is a normal thing to be doing. On CI the checkout step is the only
# thing that puts submodules in place, so there drift fails the build.
#
# GitHub reads its annotations from stdout, and %0A is how one carries a
# newline.
git-submodule-check: ## Report a submodule that is not at the revision this tree wants
	@drifted=$$(git submodule status --recursive 2>/dev/null | grep '^[+-]'); \
	test -n "$$drifted" || exit 0; \
	list=$$(echo "$$drifted" | awk '/^-/ { print $$2 " is not checked out"; next } \
		{ print $$2 " is at " substr($$1, 2, 8) }'); \
	if [ -n "$$GITHUB_ACTIONS" ]; then \
		summary="the checkout left submodules that are not at the recorded revisions"; \
		echo "::error title=Submodule drift::$$(printf '%s\n%s\n' "$$summary" "$$list" \
			| awk '{ printf "%s%s", separator, $$0; separator = "%0A" }')"; \
		{ echo "error: $$summary:"; echo "$$list" | sed 's/^/  /'; } >&2; \
		exit 1; \
	fi; \
	{ echo "warning: submodules are not at the revisions this tree wants:"; \
	  echo "$$list" | sed 's/^/  /'; \
	  echo 'run `make git-submodule-sync` to check them out'; } >&2

deps: ## Install the Homebrew tools and build libgit2
	script/bootstrap
	script/update_libgit2

bootstrap: deps ## (alias)

libgit2-clean: ## Drop the built libgit2 so the next deps or build rebuilds it
	rm -rf $(LIBGIT2_ARCHIVE) $(LIBGIT2_ARCHIVE).stamp $(LIBGIT2_BUILD_DIR)

build: git-submodule-check ## Build the macOS framework
	$(XCODEBUILD) -destination "$(DESTINATION)" build

test: git-submodule-check ## Run the macOS framework specs
	$(XCODEBUILD) -destination "$(DESTINATION)" $(RESULT_BUNDLE_ARG) test

# Builds the framework, then compiles its public headers with only -F, as an
# app linking the built framework would.
check-headers: build ## Compile the public headers against the built framework alone
	@products=$$($(XCODEBUILD) -destination "$(DESTINATION)" -showBuildSettings 2>/dev/null \
		| sed -n 's/^ *BUILT_PRODUCTS_DIR = //p' | head -n 1); \
	if [ -z "$$products" ]; then echo "check-headers: xcodebuild reported no BUILT_PRODUCTS_DIR" >&2; exit 1; fi; \
	script/check_framework_headers "$$products/ObjectiveGit.framework"

# OpenSSL, libssh2 and libgit2 for iOS, built into External/build as the iOS
# target's script phases would build them. Xcode reads the XCFrameworks when
# it plans a build, before any phase runs, so in a fresh checkout an iOS
# build fails until they exist. Each script skips a build that is current.
# script/update_libgit2_ios brings OpenSSL and libssh2 up to date before
# libgit2, so it alone builds all three.
deps-ios: git-submodule-check ## Build OpenSSL, libssh2 and libgit2 for iOS
	IPHONEOS_DEPLOYMENT_TARGET=$(IOS_DEPLOYMENT_TARGET) script/update_libgit2_ios

# The same check for the iOS framework, built for the simulator and for
# devices in turn.
check-headers-ios: deps-ios ## Build the iOS framework for simulator and device, and check its public headers
	@for destination in $(IOS_DESTINATIONS); do \
		echo "check-headers-ios: building for $$destination"; \
		$(IOS_XCODEBUILD) -destination "$$destination" build || exit 1; \
		products=$$($(IOS_XCODEBUILD) -destination "$$destination" -showBuildSettings 2>/dev/null \
			| sed -n 's/^ *BUILT_PRODUCTS_DIR = //p' | head -n 1); \
		if [ -z "$$products" ]; then echo "check-headers-ios: xcodebuild reported no BUILT_PRODUCTS_DIR for $$destination" >&2; exit 1; fi; \
		script/check_framework_headers "$$products/ObjectiveGit.framework" || exit 1; \
	done

archive: git-submodule-check ## Build a release archive of the macOS framework
	$(XCODEBUILD) archive

clean: ## Remove the libgit2 build and Xcode's build products
	$(MAKE) --no-print-directory libgit2-clean
	$(XCODEBUILD) clean

# Lists only, and nothing depends on it: the real `git clean -Xdf` throws away
# every ignored file in the tree, not just the ones a build made, so deciding
# to run it is left to you.
git-clean-dry-run: ## List the ignored files a `git clean -Xdf` would remove
	git clean -Xdn
