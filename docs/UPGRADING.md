# Upgrading from the previous fork

This guide covers migrating from the previous fork of ObjectiveGit (the
`gitx/objective-git` lineage, up to commit `85e73a6a`) to this fork. This
fork is now rebased onto current `gitx/objective-git` master, so it
includes upstream's own work since `85e73a6a` as well as the fork's
changes. The headline change is the upgrade of the bundled libgit2 from
**0.28.5 to 2.0.0-rc.1** (which brings native reftable support), plus the
security fixes libgit2 has made on `main` since, along
with a move to Apple Silicon–only builds, XCFramework packaging for the iOS
dependencies, and a round of defensive hardening at the libgit2 boundary.

At a glance:

| Area | Before (`85e73a6a`) | Now |
| --- | --- | --- |
| libgit2 | 0.28.5 | 2.0.0-rc.1 and 74 later `main` commits (`afcf10523`) |
| Architectures | x86_64 + arm64 | arm64 only |
| iOS dependencies | fat static libraries | XCFrameworks (device + simulator slices) |
| libgit2 init failure | silently ignored | logged, then `abort()` |
| Deployment targets | iOS 12.0 / macOS 13.0 | iOS 15.0 / macOS 13.0 |

## 1. Platform and packaging changes

### Apple Silicon only

All targets now build exclusively for arm64 (`VALID_ARCHS = arm64`, with
`ARCHS` pinned to arm64 for the macOS and iOS Simulator SDKs). This means:

- Intel Macs are no longer supported, and an x86_64 host app (including one
  running under Rosetta) cannot link or load the Mac framework.
- The iOS Simulator is supported only on Apple Silicon.
- Building the framework from source requires an Apple Silicon host;
  `script/update_libgit2` fails fast with an error on Intel machines.

If your app still ships a universal (x86_64 + arm64) binary, you will need
to either drop the Intel slice or stay on the previous fork for that
configuration.

### iOS 15.0 minimum

The iOS framework and its prebuilt dependencies now target iOS 15.0 (was
12.0), the oldest version Xcode 27 can build for. Apps that still support
iOS 12–14 need to stay on an older release. The macOS minimum is unchanged
at 13.0.

### iOS dependencies are XCFrameworks

libgit2, libssh2, and OpenSSL (libssl/libcrypto) for iOS are now built as
XCFrameworks under `External/build/` instead of fat static libraries.
Because XCFrameworks keep device and simulator slices separate:

- No simulator-slice stripping is needed before App Store submission. If
  your build pipeline runs a strip-frameworks script (e.g. Realm's
  `strip-frameworks.sh`) against ObjectiveGit's dependencies, remove that
  step.
- If you build the dependencies yourself, the `IOS_ARCHS` environment
  variable is no longer used. Use `IOS_SLICES` instead, with
  `<platform>:<arch>` pairs, e.g.
  `IOS_SLICES="iphoneos:arm64 iphonesimulator:arm64"` (that value is the
  default).

### Public headers need only the framework search path

The built framework's headers, its own and the libgit2 headers copied into
it, include each other as framework headers (`#import
<ObjectiveGit/git2/oid.h>`): a build phase rewrites their quoted includes in
the built copies. So an app that links the macOS or iOS framework compiles
`#import <ObjectiveGit/ObjectiveGit.h>`, `@import ObjectiveGit`, Swift's
`import ObjectiveGit` or any single header with nothing more than the
framework search path, and without tripping
`-Wquoted-include-in-framework-header` (`CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER`),
even with libgit2's include folder on the header search path. If you added
`ObjectiveGit.framework/Headers` to your header search paths to work around
`'git2/...' file not found` errors, you can remove it. The source headers
keep their quoted includes, which resolve from the project's own search
paths.

`make check-headers` checks this against a fresh macOS build, and
`make check-headers-ios` against fresh iOS device and simulator builds,
with the quoted-include warning as an error.

## 2. Compile-time API changes

### Transfer-progress blocks use `git_indexer_progress`

libgit2 renamed `git_transfer_progress` to `git_indexer_progress` (the
struct layout is identical). Every ObjectiveGit progress block that took a
`const git_transfer_progress *` now takes a `const git_indexer_progress *`:

- `+[GTRepository cloneFromURL:toWorkingDirectory:options:error:transferProgressBlock:]`
- `-[GTRepository fetchRemote:withOptions:error:progress:]`
- `GTRemoteFetchTransferProgressBlock` (used by `-[GTRepository pullBranch:fromRemote:withOptions:error:progress:]`)

In Objective-C, update explicitly typed blocks:

```objc
// Before
^(const git_transfer_progress *progress, BOOL *stop) { ... }

// After
^(const git_indexer_progress *progress, BOOL *stop) { ... }
```

The field names (`total_objects`, `received_objects`, `received_bytes`,
etc.) are unchanged, so only the type name needs to change.

In Swift, closures with inferred parameter types keep compiling as-is; you
only need changes where you spelled out `UnsafePointer<git_transfer_progress>`
(replace with `UnsafePointer<git_indexer_progress>`).

### Conflict enumeration entries are now nullable

`-[GTIndex enumerateConflictedFilesWithError:usingBlock:]` now declares its
block parameters as `GTIndexEntry * _Nullable`. This reflects reality: in
add/add or modify/delete conflicts, one or more sides (including the
ancestor) genuinely have no entry, and the previous fork could hand your
block an invalid object in those cases.

```objc
[index enumerateConflictedFilesWithError:&error
                              usingBlock:^(GTIndexEntry * _Nullable ancestor,
                                           GTIndexEntry * _Nullable ours,
                                           GTIndexEntry * _Nullable theirs,
                                           BOOL *stop) {
    NSString *path = ours.path ?: theirs.path ?: ancestor.path;
    ...
}];
```

This is a source break for Swift callers: the closure parameters become
optionals (`GTIndexEntry?`), so member access needs `?`/`!` or an unwrap.

Relatedly, `-[GTRepository contentsOfDiffWithAncestor:ourSide:theirSide:error:]`
now accepts nil for any of the three entries (so you can pass through
whatever the enumeration block gave you), but asserts that at least one is
non-nil.

### `GTCredential` uses `git_credential`

libgit2 renamed `git_cred` to `git_credential` and `git_credtype_t` to
`git_credential_t`. Accordingly:

- `-[GTCredential git_cred]` now returns `git_credential *`. It is deprecated
  in favour of `-[GTCredential git_credential]`, which returns the same
  handle, but keeps working.
- `GTCredentialAcquireCallback` takes `git_credential **`.
- The `GTCredentialType` enum cases keep their names and raw values; only
  the underlying constants changed (`GIT_CREDTYPE_*` → `GIT_CREDENTIAL_*`).

Code that only uses the `GTCredential` / `GTCredentialProvider` Objective-C
API needs no changes; code touching the raw handle must rename the
`git_cred` type to `git_credential`, and should move to the
`-git_credential` selector to silence the deprecation warning.

### Smaller signature changes

- `-[GTDiffPatch patchData]` is now `NSData * _Nullable` and returns nil if
  generating the patch fails (previously it could return garbage data built
  from an error result).
- `+[GTReference isValidReferenceName:]` accepts a nullable name and
  returns `NO` for nil.
- `-[NSData git_buf]` documents that the returned buffer *borrows* the
  receiver's storage and must never be passed to `git_buf_dispose()`.
  `+[NSData git_dataWithBuffer:]` now copies the buffer's contents and
  disposes/resets the source buffer for you.
- `GTTransportFlags`, `GTTransportFlagsNone` and the
  `GTRepositoryCloneOptionsTransportFlags` clone option are deprecated:
  libgit2 removed transport flags (`GIT_TRANSPORTFLAGS_NONE` is gone from its
  headers), and the option was already ignored. They still compile; delete
  the option from your clone options dictionary to silence the warning.
- Repository initialization keeps its old layout rules even though libgit2
  2.0 changed them. With `GTRepositoryInitOptionsWorkingDirectoryPath` set,
  the git directory is still created at `<fileURL>/.git` (bare libgit2 2.0
  would use `<fileURL>` itself), and `GTRepositoryInitWithoutDotGit` still
  opts out of the `.git` suffix. libgit2 2.0 removed the underlying
  `GIT_REPOSITORY_INIT_NO_DOTGIT_DIR` flag, so ObjectiveGit implements it
  itself; as before, a non-bare repository with that flag but no working
  directory fails to initialize. Because the git directory stays at
  `<fileURL>/.git`, a relative working directory still resolves from there,
  and `GTRepositoryInitWithoutReinitializing` still refuses a repository that
  already exists at `<fileURL>/.git`. If `<fileURL>` already *is* a git
  directory (from `git init --separate-git-dir`,
  `GTRepositoryInitWithoutDotGit`, or ObjectiveGit built against libgit2 2.0
  without these rules), it is reinitialized in place, or refused with
  `GTRepositoryInitWithoutReinitializing`. libgit2 1.9 instead created a
  second, empty repository inside it at `<fileURL>/.git` and pointed the
  working directory there.
- Reinitializing an existing repository, whether at `<fileURL>/.git` or at
  `<fileURL>` itself, now checks it before libgit2 writes anything:
  - The working directory has to be the repository's own already: its `.git`
    leads to the repository, and the repository's working directory is it.
    Otherwise initialization fails with `GIT_EEXISTS`. libgit2 used to point
    `core.worktree` at the new directory without giving it a `.git` link, so
    git couldn't find the repository from there, and the old checkout's `.git`
    then led to the new directory.
  - If both `<fileURL>` and `<fileURL>/.git` are repositories (the layout the
    libgit2 1.9 rules left behind), it fails with `GIT_EAMBIGUOUS`. libgit2
    used to rewrite the outer one's config and return the empty inner one.
  - A SHA-256 repository is refused before its config or HEAD changes.
- SHA-256 repositories are refused. libgit2 2.0 can open them, but
  ObjectiveGit still treats object IDs as SHA-1, so opening or initializing
  one fails with a `GIT_ENOTSUPPORTED` error, much as libgit2 1.9 refused
  them. Cloning one fails too:
  - A clone from a remote, or with `GTRepositoryCloneOptionsCloneLocal`, is
    refused at libgit2's first transfer progress report, before the transfer
    progress block runs. A small pack may have arrived in full by then; a
    larger one stops partway.
  - A default local clone copies the objects without reporting progress, and
    is refused as it copies the repository's refs.
  - A clone of an empty repository transfers nothing and copies no refs, so
    it is refused after libgit2 finishes it.

  For a repository with a branch or tag, each of these fails with
  `GIT_ENOTSUPPORTED` before checkout, so checkout callbacks don't run. A
  repository whose only ref is a detached `HEAD` is not refused early. A
  default local clone of one checks it out, if checkout is enabled and the
  clone isn't bare, and is then refused, or fails with the error a checkout
  callback returns to cancel it. Other clones of one fail with libgit2's own
  error, such as `GIT_ENOTFOUND`, before checkout.

  A destination that isn't empty is refused with `GIT_EEXISTS` before
  anything is written. Once a clone has started writing, what it wrote is
  removed on a best-effort basis, as libgit2 does for any failed or cancelled
  clone: the destination if the clone created it, otherwise everything in it,
  including files something else wrote there meanwhile. Errors while
  removing are ignored. Parent folders the clone created stay, and so do
  files a detached `HEAD` checkout wrote to a `target_directory` outside the
  destination.

  `-initWithGitRepository:` frees a SHA-256 repository it is handed and returns
  nil. `GTOID` itself now handles both kinds of ID: `-SHA` returns all 64
  characters of a SHA-256 ID, and a 64-character string parses as SHA-256.

## 3. Runtime behavior changes

### Failed libgit2 initialization aborts the process

The framework constructor previously ignored the result of
`git_libgit2_init()`; a failure would surface later as crashes or undefined
behavior deep inside libgit2. It now logs the failure and calls `abort()`,
because no ObjectiveGit call is safe after a failed initialization.

On success, one default-level line is written to the unified log with the
libgit2 version and enabled features. Both messages use the log subsystem
`org.libgit2.objective-git` (category `init`), which you can filter in
Console.app or with `log stream` for support diagnostics.

### Cloning

- `GTRepositoryCloneOptionsPerformCheckout: @NO` now skips checkout even when
  `GTRepositoryCloneOptionsCheckoutOptions` is also given. The checkout options
  used to win.
- `+cloneFromURL:toWorkingDirectory:options:error:transferProgressBlock:`
  refuses a working directory URL with a non-file scheme, a host other than
  `localhost`, or no path, with `NSFileWriteUnsupportedSchemeError` in
  `NSCocoaErrorDomain`. It used to clone into the URL's path, so
  `https://example.com/repo`, `//example.com/repo` and
  `file://example.com/repo` all cloned into `/repo`. A URL with no scheme,
  such as `[NSURL URLWithString:@"/path"]`, is still taken as a path.

### Credential callback error reporting

The credential-acquisition path validates its inputs and reports failures
with libgit2 1.x error classes (`GIT_ERROR_CALLBACK`, `GIT_ERROR_INVALID`)
instead of the removed `GIT_EUSER` class. If you match on the error strings
or classes surfaced from failed fetch/push/clone authentication, re-test
those paths.

### Merge conflict reporting

When `-[GTRepository mergeBranchIntoCurrentBranch:withError:]` fails with
conflicts, the file list attached to the error (`GTPullMergeConflictedFiles`)
now handles one-sided conflicts: each path is taken from "ours", falling
back to "theirs", then to the ancestor. Previously the code assumed "ours"
always existed, which is not true for delete conflicts.

### `NSData` helpers

The `git_buf` helpers these methods relied on were removed from libgit2's
public surface. `-[NSData git_isBinary]` now calls libgit2's public
`git_blob_data_is_binary` (the same heuristic), and
`-[NSData git_containsNUL]` scans the bytes locally. Results are unchanged,
including for empty data.

### libgit2 security fixes since 2.0.0-rc.1

The bundled libgit2 is `main` at `afcf10523`, 74 commits past 2.0.0-rc.1.
Those commits carry the fixes released for the 1.9 line as libgit2 1.9.8,
and they change no public header. Operations that were unsafe now fail
instead:

- **Checkout** no longer writes through a symlinked leading directory or
  removes files beneath one. It names conflict files without reusing
  existing entries or indexed paths and with their labels flattened.
- **Apply** refuses a patch that reaches beyond a symbolic link, validates
  paths before it reads the preimage, and reads symlink targets rather than
  their contents.
- **URLs** with control characters are rejected. User information is encoded
  when a URL is formatted, and queries and fragments are no longer
  percent-decoded.
- **Objects and trees.** A tree with duplicate names fails to load. Objects
  over the maximum object size are rejected when indexed or read from a
  pack. Object ids of the wrong type are rejected.
- **Push** checks that the remote uses the repository's object format.

The next `main` commit, `a0dac33f` (libgit2 #7546), rewrites the status API.
It was left out because it makes index-to-working-directory diffs and
status refresh the index by default, best effort, where they used to leave
it untouched. Its compatibility header also gives
`GIT_STATUS_OPT_UPDATE_INDEX` the same bit as
`GIT_STATUS_OPT_INCLUDE_UNREADABLE`, so a status that asks for unreadable
files would also update the index.

## 4. If you call libgit2 directly

ObjectiveGit deliberately exposes raw libgit2 handles
(`-[GTRepository git_repository]`, `-[GTObject git_object]`, etc.) and its
headers import libgit2's. Any code of yours using those handles is now
compiled against **libgit2 2.0.0-rc.1 plus `main` through `afcf10523`**,
whose public headers match rc.1; the 1.x series renamed a large
part of the API after 0.28. Renames you are most likely to hit:

| libgit2 0.28 | libgit2 1.x |
| --- | --- |
| `git_strarray_free` | `git_strarray_dispose` |
| `git_cred_*`, `git_credtype_t` | `git_credential_*`, `git_credential_t` |
| `git_transfer_progress` | `git_indexer_progress` |
| `git_blob_create_frombuffer` / `_fromdisk` | `git_blob_create_from_buffer` / `_from_disk` |
| `git_blob_filtered_content` | `git_blob_filter` |
| `git_index_add_frombuffer` | `git_index_add_from_buffer` |
| `git_oid_iszero` | `git_oid_is_zero` |
| `GIT_OID_HEXSZ` / `GIT_OID_RAWSZ` | `GIT_OID_SHA1_HEXSIZE` / `GIT_OID_SHA1_SIZE` |
| `git_reference_is_valid_name` | `git_reference_name_is_valid` (out-parameter) |
| `git_remote_is_valid_name` | `git_remote_name_is_valid` (out-parameter) |
| `git_*_init_options` | `git_*_options_init` |
| `GITERR_*` error classes | `GIT_ERROR_*` |

The bundled libgit2 is built with deprecated APIs still available (the old
names live in `git2/deprecated.h`, and `GIT_DEPRECATE_HARD` is not
defined), so much legacy code will keep compiling — but the old names are
gone from the primary headers and can be removed upstream at any time, so
migrate as you touch each call site. For the full story, see the upstream
release notes in the libgit2 repository (`docs/changelog.md`, versions
1.0 through 2.0).

## 5. Building from source and running tests

If you build the framework from source, run the setup commands from the
ObjectiveGit checkout.

- On macOS, run `make deps` or `script/bootstrap && script/update_libgit2`.
- For iOS, run `script/bootstrap && make deps-ios` or
  `script/bootstrap && script/update_libgit2_ios`.
- The macOS cache key covers the libgit2 submodule revision and the
  content of every local change in it, the host architecture, the build
  scripts, the cmake, C compiler (the one `$CC` names), macOS SDK and
  Homebrew libssh2 versions, and the `CC`, `CFLAGS`, `CPPFLAGS`, `LDFLAGS`
  and `CMAKE_*` environment variables cmake and the compiler read, so stale
  artifacts from the previous fork are rebuilt automatically, and so is an
  archive built with other compiler settings.
- For macOS, `script/bootstrap` copies Homebrew's `libssh2.a` into
  `External/`, along with the `libcrypto.a` of the OpenSSL that libssh2
  links (openssl@4 at the time of writing), since the framework links the
  two together. It used to take the first OpenSSL it found by name, which
  could be another version, and it failed silently to replace an earlier
  copy of `libcrypto.a`. Run it again after `brew upgrade` changes libssh2
  or its OpenSSL.
- The iOS OpenSSL, libssh2 and libgit2 builds are cached the same way, in
  `External/build/<library>.stamp`. Each key covers the library's submodule
  revision and the content of every local change in it, the build scripts,
  the slices, the deployment target, the iOS SDK, the Xcode build and cmake,
  plus the recorded build of the libraries it links, so rebuilding OpenSSL
  also rebuilds libssh2 and libgit2. libgit2's key also covers
  `script/pkg-config-static` and the pkg-config version, since they decide
  which libssh2 it finds. The first run after upgrading rebuilds all three.
  The scripts look for cmake and pkg-config in Homebrew's folders first, so
  Xcode started from the Dock finds the same tools as Terminal. See
  [Prepare iOS dependencies](../README.md#prepare-ios-dependencies) for when
  to refresh the dependencies before building in Xcode.
- Because the keys hash the content of local changes rather than listing
  the changed files, every edit to a dependency's checkout triggers a
  rebuild, including another edit to a file that was already modified. They
  hash the bytes on disk, so a line-ending change that `.gitattributes`
  would normalize away still counts, and they record file modes, including
  an untracked file's executable bit. The first run after upgrading
  rebuilds everything once, because the key scripts changed.
- The macOS static libgit2 is built with pthreads, SecureTransport HTTPS,
  and libssh2 SSH (`-DUSE_SSH=libssh2`); Homebrew `libssh2` is required on
  the host.
- On Xcode 27, run the tests with `make test` (or pass
  `MACOSX_DEPLOYMENT_TARGET=13.0` to `xcodebuild`). The test dependencies
  Nimble, Quick and ZipArchive still declare macOS 10.15, below Xcode 27's
  12.0 minimum, so running the tests from the Xcode IDE fails until they
  publish releases with a newer target.
- The test-fixture archive (`ObjectiveGitTests/fixtures/fixtures.zip`) no
  longer contains symlinks that point outside the archive; keep it that way
  if you modify it, or the upgraded SSZipArchive used by the test suite will
  refuse to extract it.
