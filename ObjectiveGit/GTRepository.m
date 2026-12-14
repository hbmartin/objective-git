//
//  GTRepository.m
//  ObjectiveGitFramework
//
//  Created by Timothy Clem on 2/17/11.
//
//  The MIT License
//
//  Copyright (c) 2011 Tim Clem
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.
//

#import "GTRepository.h"

#import "GTRepository+Private.h"

#import "GTBlob.h"
#import "GTBranch.h"
#import "GTCheckoutOptions.h"
#import "GTCommit.h"
#import "GTConfiguration+Private.h"
#import "GTConfiguration.h"
#import "GTCredential+Private.h"
#import "GTCredential.h"
#import "GTDiffFile.h"
#import "GTEnumerator.h"
#import "GTFilterList.h"
#import "GTIndex.h"
#import "GTOID.h"
#import "GTObject.h"
#import "GTObjectDatabase.h"
#import "GTSignature.h"
#import "GTSubmodule.h"
#import "GTTag.h"
#import "GTTree.h"
#import "GTTreeBuilder.h"
#import "NSArray+StringArray.h"
#import "NSError+Git.h"
#import "NSString+Git.h"
#import "GTRepository+References.h"
#import "GTNote.h"

#import "EXTScope.h"

#import "git2.h"
#import "git2/sys/errors.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/acl.h>
#include <sys/stat.h>
#include <unistd.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
NSString * const GTRepositoryCloneOptionsTransportFlags = @"GTRepositoryCloneOptionsTransportFlags";
#pragma clang diagnostic pop
NSString * const GTRepositoryCloneOptionsBare = @"GTRepositoryCloneOptionsBare";
NSString * const GTRepositoryCloneOptionsPerformCheckout = @"GTRepositoryCloneOptionsPerformCheckout";
NSString * const GTRepositoryCloneOptionsCheckoutOptions = @"GTRepositoryCloneOptionsCheckoutOptions";
NSString * const GTRepositoryCloneOptionsCredentialProvider = @"GTRepositoryCloneOptionsCredentialProvider";
NSString * const GTRepositoryCloneOptionsCloneLocal = @"GTRepositoryCloneOptionsCloneLocal";
NSString * const GTRepositoryCloneOptionsServerCertificateURL = @"GTRepositoryCloneOptionsServerCertificateURL";
NSString * const GTRepositoryInitOptionsFlags = @"GTRepositoryInitOptionsFlags";
NSString * const GTRepositoryInitOptionsMode = @"GTRepositoryInitOptionsMode";
NSString * const GTRepositoryInitOptionsWorkingDirectoryPath = @"GTRepositoryInitOptionsWorkingDirectoryPath";
NSString * const GTRepositoryInitOptionsDescription = @"GTRepositoryInitOptionsDescription";
NSString * const GTRepositoryInitOptionsTemplateURL = @"GTRepositoryInitOptionsTemplateURL";
NSString * const GTRepositoryInitOptionsInitialHEAD = @"GTRepositoryInitOptionsInitialHEAD";
NSString * const GTRepositoryInitOptionsOriginURLString = @"GTRepositoryInitOptionsOriginURLString";

typedef void (^GTRepositorySubmoduleEnumerationBlock)(GTSubmodule *submodule, NSError *error, BOOL *stop);
typedef void (^GTRepositoryTagEnumerationBlock)(GTTag *tag, BOOL *stop);

// Used as a payload for submodule enumeration.
//
// recursive        - Whether submodule enumeration should recurse.
// parentRepository - The repository that the submodule is contained within.
// block            - The block to invoke for each submodule.
typedef struct {
	BOOL recursive;
	__unsafe_unretained GTRepository *parentRepository;
	__unsafe_unretained GTRepositorySubmoduleEnumerationBlock block;
} GTRepositorySubmoduleEnumerationInfo;


@interface GTRepository ()
@property (nonatomic, assign, readonly) git_repository *git_repository;
@end

static void GTSetUnsupportedObjectFormatError(NSString *description, NSError **error) {
	git_error_set_str(GIT_ERROR_REPOSITORY, "ObjectiveGit does not support SHA-256 repositories yet");
	if (error != NULL) *error = [NSError git_errorFor:GIT_ENOTSUPPORTED description:description failureReason:@"The repository uses SHA-256 object IDs, which ObjectiveGit does not support yet."];
}

BOOL GTRepositoryEnsureSupportedObjectFormat(git_repository *repository, NSError **error) {
	NSCParameterAssert(repository != NULL);

	if (git_repository_oid_type(repository) == GIT_OID_SHA1) return YES;

	NSString *path = @(git_repository_path(repository) ?: "");
	git_repository_free(repository);

	GTSetUnsupportedObjectFormatError([NSString stringWithFormat:@"Failed to open the repository at %@.", path], error);
	return NO;
}

@implementation GTRepository

- (NSString *)description {
	if (self.isBare) {
		return [NSString stringWithFormat:@"<%@: %p> (bare) gitDirectoryURL: %@", self.class, self, self.gitDirectoryURL];
	}
	return [NSString stringWithFormat:@"<%@: %p> fileURL: %@", self.class, self, self.fileURL];
}

- (BOOL)isEqual:(GTRepository *)repo {
	if (![repo isKindOfClass:GTRepository.class]) return NO;
	return [self.gitDirectoryURL isEqual:repo.gitDirectoryURL];
}

- (void)dealloc {
	if (_git_repository != NULL) {
		git_repository_free(_git_repository);
		_git_repository = NULL;
	}
}

#pragma mark API

// Whether path is itself a git directory, as opposed to a working directory
// that holds one. With a NULL out, libgit2 only checks the path; it skips
// loading config and ownership checks.
static BOOL GTPathIsGitDirectory(NSString *path) {
	int gitError = git_repository_open_ext(NULL, path.fileSystemRepresentation, GIT_REPOSITORY_OPEN_NO_SEARCH | GIT_REPOSITORY_OPEN_NO_DOTGIT, NULL);
	// Don't leave "could not find repository" behind for later errors.
	if (gitError != GIT_OK) git_error_clear();
	return gitError == GIT_OK;
}

// path with symlinks resolved, or nil if it doesn't exist.
static NSString *GTResolvedPath(const char *path) {
	if (path == NULL) return nil;
	char resolved[PATH_MAX];
	if (realpath(path, resolved) == NULL) return nil;
	return @(resolved);
}

// libgit2 reinitializes an existing repository by rewriting its config (and
// HEAD, if given an initial HEAD) before it opens it, so a check after
// git_repository_init_ext() returns comes too late. Before reinitializing the
// repository at gitDirectory, check that:
// - gitDirectory/.git isn't a repository as well (the layout left by the
//   libgit2 1.9 rules), since libgit2 would write to gitDirectory and then
//   open and return gitDirectory/.git;
// - it uses SHA-1 object IDs, which is all ObjectiveGit supports;
// - unless workingDirectory is nil (bare), the working directory already is
//   the repository's: its .git leads to gitDirectory and gitDirectory's
//   working directory is it. Otherwise libgit2 would point core.worktree at
//   it without writing it a .git link, and the old checkout's .git would then
//   follow core.worktree to the new directory.
// Writes nothing.
static BOOL GTRepositoryCheckReinitialization(NSString *gitDirectory, NSString *workingDirectory, NSError **error) {
	NSString *nestedGitDirectory = [gitDirectory stringByAppendingPathComponent:@".git"];
	if (GTPathIsGitDirectory(nestedGitDirectory)) {
		git_error_set_str(GIT_ERROR_REPOSITORY, [NSString stringWithFormat:@"both '%@' and '%@' are git repositories", gitDirectory, nestedGitDirectory].UTF8String);
		if (error != NULL) *error = [NSError git_errorFor:GIT_EAMBIGUOUS description:@"Failed to reinitialize the repository at %@.", gitDirectory];
		return NO;
	}

	git_repository *existing = NULL;
	int gitError = git_repository_open_ext(&existing, gitDirectory.fileSystemRepresentation, GIT_REPOSITORY_OPEN_NO_SEARCH | GIT_REPOSITORY_OPEN_NO_DOTGIT, NULL);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to open the repository at %@.", gitDirectory];
		return NO;
	}
	// Frees the repository if it refuses it.
	if (!GTRepositoryEnsureSupportedObjectFormat(existing, error)) return NO;
	NSString *resolvedGitDirectory = GTResolvedPath(git_repository_path(existing));
	git_repository_free(existing);

	if (workingDirectory == nil) return YES;

	BOOL belongsToRepository = NO;
	git_repository *linked = NULL;
	if (git_repository_open_ext(&linked, workingDirectory.fileSystemRepresentation, GIT_REPOSITORY_OPEN_NO_SEARCH, NULL) == GIT_OK) {
		NSString *linkedGitDirectory = GTResolvedPath(git_repository_path(linked));
		NSString *linkedWorkingDirectory = GTResolvedPath(git_repository_workdir(linked));
		NSString *resolvedWorkingDirectory = GTResolvedPath(workingDirectory.fileSystemRepresentation);
		belongsToRepository = resolvedGitDirectory != nil && [linkedGitDirectory isEqualToString:resolvedGitDirectory] &&
			resolvedWorkingDirectory != nil && [linkedWorkingDirectory isEqualToString:resolvedWorkingDirectory];
		git_repository_free(linked);
	}
	if (belongsToRepository) return YES;

	git_error_set_str(GIT_ERROR_REPOSITORY, [NSString stringWithFormat:@"'%@' is already a repository whose working directory is not '%@'", gitDirectory, workingDirectory].UTF8String);
	if (error != NULL) *error = [NSError git_errorFor:GIT_EEXISTS description:@"Failed to reinitialize the repository at %@.", gitDirectory];
	return NO;
}

// The hidden folder a clone is built in, inside its destination. Kept short,
// since every path in the checkout is this much longer while it is staged.
static const char GTCloneStageTemplate[] = ".gtclone-XXXXXX";

static NSError *GTCloneFilesystemError(NSString *path, NSError *cause) {
	cause = cause ?: [NSError errorWithDomain:NSPOSIXErrorDomain code:EIO userInfo:nil];
	BOOL occupied = [cause.domain isEqualToString:NSPOSIXErrorDomain] && (cause.code == EEXIST || cause.code == ENOTEMPTY);
	return [NSError errorWithDomain:GTGitErrorDomain code:occupied ? GIT_EEXISTS : GIT_ERROR userInfo:@{
		NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Failed to prepare or publish the clone at %@.", path],
		NSLocalizedFailureReasonErrorKey: cause.localizedDescription,
		NSUnderlyingErrorKey: cause,
	}];
}

static NSError *GTClonePOSIXError(NSString *path, int code) {
	return GTCloneFilesystemError(path, [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil]);
}

// Resolve symlinks in the existing part of the path without creating the
// destination or any of its missing parents.
static NSString *GTResolveClonePath(NSString *path, NSString **existingPath) {
	if (![path hasPrefix:@"/"]) {
		errno = EINVAL;
		return nil;
	}
	NSMutableArray<NSString *> *missing = [NSMutableArray array];
	NSString *ancestor = path;
	struct stat info;
	while (lstat(ancestor.fileSystemRepresentation, &info) != 0) {
		if (errno != ENOENT) return nil;
		NSString *component = ancestor.lastPathComponent;
		if ([component isEqualToString:@"/"] || [component isEqualToString:@"."] || [component isEqualToString:@".."]) {
			errno = EINVAL;
			return nil;
		}
		NSString *parent = ancestor.stringByDeletingLastPathComponent;
		if (parent.length == 0 || [parent isEqualToString:ancestor]) {
			errno = EINVAL;
			return nil;
		}
		[missing addObject:component];
		ancestor = parent;
	}

	NSString *resolved = GTResolvedPath(ancestor.fileSystemRepresentation);
	if (resolved == nil) return nil;
	if (existingPath != NULL) *existingPath = resolved;
	for (NSString *component in missing.reverseObjectEnumerator) {
		resolved = [resolved stringByAppendingPathComponent:component];
	}
	return resolved;
}

static BOOL GTCloneSameDirectory(struct stat first, struct stat second) {
	return S_ISDIR(second.st_mode) && first.st_dev == second.st_dev && first.st_ino == second.st_ino;
}

struct GTCloneParentDirectory {
	struct stat identity;
	BOOL created;
};

// Parents need search permission only. Keep identities for the original
// traversal so cleanup can walk it again with a bounded number of descriptors.
static int GTOpenCloneParents(int anchor, NSArray<NSString *> *components, NSMutableArray<NSValue *> *directories) {
	int directory = fcntl(anchor, F_DUPFD_CLOEXEC, 0);
	for (NSString *component in components) {
		if (directory < 0) break;
		const char *name = component.fileSystemRepresentation;
		struct GTCloneParentDirectory record = { 0 };
		record.created = mkdirat(directory, name, 0777 & ~(S_ISGID | S_IWOTH)) == 0;
		int next = -1;
		if ((record.created || errno == EEXIST) &&
			fstatat(directory, name, &record.identity, AT_SYMLINK_NOFOLLOW) == 0) {
			[directories addObject:[NSValue value:&record withObjCType:@encode(struct GTCloneParentDirectory)]];
			next = openat(directory, name, O_SEARCH | O_NOFOLLOW | O_CLOEXEC);
			struct stat opened;
			if (next >= 0 && (fstat(next, &opened) != 0 || !GTCloneSameDirectory(record.identity, opened))) {
				close(next);
				next = -1;
				errno = EEXIST;
			}
		}
		int savedError = errno;
		close(directory);
		directory = next;
		errno = savedError;
	}
	return directory;
}

static void GTRemoveCloneParents(int anchor, NSArray<NSString *> *components, NSArray<NSValue *> *directories) {
	for (NSUInteger count = directories.count; count > 0; count--) {
		struct GTCloneParentDirectory record;
		[directories[count - 1] getValue:&record size:sizeof(record)];
		if (!record.created) break;

		int parent = fcntl(anchor, F_DUPFD_CLOEXEC, 0);
		for (NSUInteger i = 0; i + 1 < count && parent >= 0; i++) {
			struct GTCloneParentDirectory ancestor;
			[directories[i] getValue:&ancestor size:sizeof(ancestor)];
			int child = openat(parent, components[i].fileSystemRepresentation, O_SEARCH | O_NOFOLLOW | O_CLOEXEC);
			close(parent);
			parent = child;
			struct stat opened;
			if (parent >= 0 && (fstat(parent, &opened) != 0 || !GTCloneSameDirectory(ancestor.identity, opened))) {
				close(parent);
				parent = -1;
			}
		}
		if (parent < 0) continue;
		const char *name = components[count - 1].fileSystemRepresentation;
		struct stat current;
		if (fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 && GTCloneSameDirectory(record.identity, current)) {
			// An empty-directory removal cannot discard a caller's files.
			unlinkat(parent, name, AT_REMOVEDIR);
		}
		close(parent);
	}
}

// The names in the directory open at fd, as NUL-terminated bytes, or nil with
// errno set. Bytes rather than strings, so that moving an entry can't change
// how its name is normalized.
static NSArray<NSData *> *GTDirectoryEntries(int fd) {
	int listing = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (listing < 0) return nil;
	DIR *directory = fdopendir(listing);
	if (directory == NULL) {
		int openError = errno;
		close(listing);
		errno = openError;
		return nil;
	}
	NSMutableArray<NSData *> *names = [NSMutableArray array];
	struct dirent *entry;
	errno = 0;
	while ((entry = readdir(directory)) != NULL) {
		if (strcmp(entry->d_name, ".") != 0 && strcmp(entry->d_name, "..") != 0) {
			[names addObject:[NSData dataWithBytes:entry->d_name length:strlen(entry->d_name) + 1]];
		}
		errno = 0;
	}
	int readError = errno;
	closedir(directory);
	errno = readError;
	return readError == 0 ? names : nil;
}

static BOOL GTCloneDirectoryAtPath(NSString *path, struct stat expected) {
	if (path.length == 0) return NO;
	struct stat current;
	return stat(path.fileSystemRepresentation, &current) == 0 && GTCloneSameDirectory(expected, current);
}

static BOOL GTCloneDirectoryAtName(int parent, const char *name, struct stat expected) {
	struct stat current;
	return fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 && GTCloneSameDirectory(expected, current);
}

static int GTCreateCloneStage(int parent, mode_t mode, const char *reservedName, char name[sizeof(GTCloneStageTemplate)]) {
	static const char alphabet[] = "abcdefghijklmnopqrstuvwxyz0123456789";
	for (NSUInteger attempt = 0; attempt < 32; attempt++) {
		memcpy(name, GTCloneStageTemplate, sizeof(GTCloneStageTemplate));
		for (size_t i = sizeof(GTCloneStageTemplate) - 7; i < sizeof(GTCloneStageTemplate) - 1; i++) {
			name[i] = alphabet[arc4random_uniform(sizeof(alphabet) - 1)];
		}
		if (reservedName != NULL && strcasecmp(name, reservedName) == 0) continue;
		if (mkdirat(parent, name, mode) == 0) return 0;
		if (errno != EEXIST) return -1;
	}
	errno = EEXIST;
	return -1;
}

// Recursion stays inside the held stage and does not follow symlinks or
// traverse a mounted filesystem. Recheck each directory entry before removing it.
static int GTDiscardCloneDirectory(int parent, const char *name, int directory, struct stat identity) {
	if (!GTCloneDirectoryAtName(parent, name, identity)) {
		errno = EEXIST;
		return -1;
	}
	NSArray<NSData *> *entries = GTDirectoryEntries(directory);
	if (entries == nil) return -1;
	for (NSData *entry in entries) {
		struct stat child;
		if (fstatat(directory, entry.bytes, &child, AT_SYMLINK_NOFOLLOW) != 0) {
			if (errno == ENOENT) continue;
			return -1;
		}
		if (!S_ISDIR(child.st_mode)) {
			if (unlinkat(directory, entry.bytes, 0) != 0 && errno != ENOENT) return -1;
			continue;
		}
		if (child.st_dev != identity.st_dev) {
			errno = EBUSY;
			return -1;
		}
		int fd = openat(directory, entry.bytes, O_SEARCH | O_NOFOLLOW | O_CLOEXEC);
		if (fd < 0) return -1;
		struct stat opened;
		int status = -1;
		if (fstat(fd, &opened) == 0) {
			if (GTCloneSameDirectory(child, opened)) {
				status = GTDiscardCloneDirectory(directory, entry.bytes, fd, child);
			} else {
				errno = EEXIST;
			}
		}
		int savedError = errno;
		close(fd);
		errno = savedError;
		if (status != 0) return -1;
	}
	if (!GTCloneDirectoryAtName(parent, name, identity)) {
		errno = EEXIST;
		return -1;
	}
	return unlinkat(parent, name, AT_REMOVEDIR);
}

// Use the destination's original inheritance flags on the stage. Making
// these entries inherit-only keeps them from authorizing operations on the
// stage itself, and lets the kernel apply limit_inherit at the right depth.
static int GTSetCloneStageInheritance(int destination, int stage) {
	acl_t inherited = acl_get_fd_np(destination, ACL_TYPE_EXTENDED);
	if (inherited == NULL) return errno == ENOENT || errno == ENOTSUP ? 0 : -1;
	@onExit { acl_free(inherited); };

	__block acl_t stageACL = acl_init(1);
	if (stageACL == NULL) return -1;
	@onExit { acl_free(stageACL); };

	BOOL hasInheritableEntries = NO;
	acl_entry_t entry;
	for (int index = ACL_FIRST_ENTRY; ; index = ACL_NEXT_ENTRY) {
		if (acl_get_entry(inherited, index, &entry) != 0) {
			if (errno != EINVAL) return -1;
			break;
		}
		acl_flagset_t flags;
		if (acl_get_flagset_np(entry, &flags) != 0) return -1;
		if (acl_get_flag_np(flags, ACL_ENTRY_FILE_INHERIT) != 1 &&
			acl_get_flag_np(flags, ACL_ENTRY_DIRECTORY_INHERIT) != 1) continue;

		acl_entry_t copy;
		if (acl_create_entry(&stageACL, &copy) != 0 || acl_copy_entry(copy, entry) != 0 ||
			acl_get_flagset_np(copy, &flags) != 0 || acl_add_flag_np(flags, ACL_ENTRY_ONLY_INHERIT) != 0) return -1;
		hasInheritableEntries = YES;
	}

	return hasInheritableEntries ? acl_set_fd_np(stage, stageACL, ACL_TYPE_EXTENDED) : 0;
}

static NSError *GTCloneErrorWithDetail(NSError *error, NSString *detail) {
	NSMutableDictionary *info = [error.userInfo mutableCopy];
	info[NSLocalizedFailureReasonErrorKey] = [NSString stringWithFormat:@"%@ %@", error.localizedFailureReason ?: error.localizedDescription, detail];
	return [NSError errorWithDomain:error.domain code:error.code userInfo:info];
}

static NSError *GTClonePublicationError(NSString *path, int code) {
	if (code == ENOTSUP || code == EINVAL || code == ENOSYS) {
		return [NSError git_errorFor:GIT_ENOTSUPPORTED
			description:[NSString stringWithFormat:@"Could not safely publish the clone at %@.", path]
			failureReason:@"The filesystem does not support an exclusive rename."];
	}
	return GTClonePOSIXError(path, code == ENOTDIR || code == EISDIR ? EEXIST : code);
}

// After a successful move, callers can write into that entry immediately.
// Leave published entries where they are even if a later move fails.
static int GTPublishCloneEntries(int stage, int destination, const char *marker, GTCloneRenameBlock renameEntry, BOOL *partial) {
	NSArray<NSData *> *names = GTDirectoryEntries(stage);
	if (names == nil) return -1;
	NSData *markerName = [NSData dataWithBytes:marker length:strlen(marker) + 1];
	if (![names containsObject:markerName]) {
		errno = ENOENT;
		return -1;
	}

	for (NSData *name in names) {
		struct stat existing;
		if (fstatat(destination, name.bytes, &existing, AT_SYMLINK_NOFOLLOW) == 0) {
			errno = EEXIST;
			return -1;
		}
		if (errno != ENOENT) return -1;
	}

	// Move ._ entries before their partners, including when they are ordinary
	// tracked files. A missing entry is an error for every name.
	NSMutableArray<NSData *> *ordered = [NSMutableArray arrayWithCapacity:names.count];
	for (NSData *name in names) {
		if (strncmp(name.bytes, "._", 2) == 0) [ordered addObject:name];
	}
	[ordered sortUsingComparator:^NSComparisonResult(NSData *left, NSData *right) {
		// A companion is always longer than its partner.
		return [@(right.length) compare:@(left.length)];
	}];
	for (NSData *name in names) {
		if (strncmp(name.bytes, "._", 2) != 0 && ![name isEqual:markerName]) [ordered addObject:name];
	}
	[ordered addObject:markerName];

	for (NSData *name in ordered) {
		if (renameEntry(stage, name.bytes, destination, name.bytes) != 0) return -1;
		*partial = YES;
	}
	return 0;
}

// A bare repository shares its top-level namespace with concurrent writers.
// Allow Finder's regular file and the stage created by this clone.
static int GTCheckBareCloneDestination(int destination, const char *stageName) {
	NSArray<NSData *> *names = GTDirectoryEntries(destination);
	if (names == nil) return -1;
	for (NSData *name in names) {
		if (strcmp(name.bytes, stageName) == 0) continue;
		struct stat entry;
		if (strcmp(name.bytes, ".DS_Store") == 0 &&
			fstatat(destination, name.bytes, &entry, AT_SYMLINK_NOFOLLOW) == 0 && S_ISREG(entry.st_mode)) continue;
		errno = EEXIST;
		return -1;
	}
	return 0;
}

static git_repository *GTOpenPublishedClone(NSString *path, BOOL bare, struct stat expected, struct stat expectedGitDirectory,
	NSError *__autoreleasing _Nullable * _Nonnull error) {
	git_repository *repository = NULL;
	int status = bare
		? git_repository_open_bare(&repository, path.fileSystemRepresentation)
		: git_repository_open_ext(&repository, path.fileSystemRepresentation, GIT_REPOSITORY_OPEN_NO_SEARCH, NULL);
	if (status != GIT_OK) {
		*error = [NSError git_errorFor:status description:@"The clone is in place at %@, but it could not be opened.", path];
		return NULL;
	}

	if (git_repository_oid_type(repository) != GIT_OID_SHA1) {
		git_repository_free(repository);
		GTSetUnsupportedObjectFormatError([NSString stringWithFormat:@"The clone is in place at %@, but its object format is unsupported.", path], error);
		return NULL;
	}

	if (!GTCloneDirectoryAtPath(@(git_repository_path(repository) ?: ""), expectedGitDirectory) ||
		!GTCloneDirectoryAtPath(@(git_repository_commondir(repository) ?: ""), expectedGitDirectory) ||
		(!bare && (git_repository_workdir(repository) == NULL ||
			!GTCloneDirectoryAtPath(@(git_repository_workdir(repository)), expected))) ||
		git_repository_is_bare(repository) != bare) {
		git_repository_free(repository);
		*error = [NSError git_errorFor:GIT_EEXISTS description:[NSString stringWithFormat:@"The clone is in place at %@, but it could not be verified.", path]
			failureReason:@"Git resolved the clone to a different directory."];
		return NULL;
	}
	return repository;
}

static BOOL GTClonePathHasPrefix(NSArray<NSString *> *path, NSArray<NSString *> *prefix, BOOL caseSensitive) {
	if (path.count < prefix.count) return NO;
	NSStringCompareOptions options = caseSensitive ? 0 : NSCaseInsensitiveSearch;
	for (NSUInteger i = 0; i < prefix.count; i++) {
		if ([path[i] compare:prefix[i] options:options] != NSOrderedSame) return NO;
	}
	return YES;
}

static int GTCheckoutStagedClone(git_repository *repository, git_checkout_options checkout, NSString *destination, NSString *container) {
	if (git_repository_is_bare(repository) || checkout.checkout_strategy == GIT_CHECKOUT_NONE) return GIT_OK;

	int unborn = git_repository_head_unborn(repository);
	if (unborn != 0) return unborn > 0 ? GIT_OK : unborn;
	if (checkout.target_directory == NULL) return git_checkout_head(repository, &checkout);

	NSString *target = @(checkout.target_directory);
	if (![target hasPrefix:@"/"]) target = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:target];
	__attribute__((objc_precise_lifetime)) NSString *checkoutPath = GTResolveClonePath(target, NULL);
	if (checkoutPath == nil) {
		git_error_set(GIT_ERROR_OS, "could not resolve checkout target '%s'", checkout.target_directory);
		return GIT_ERROR;
	}

	NSNumber *caseSensitive = nil;
	[[NSURL fileURLWithPath:container isDirectory:YES] getResourceValue:&caseSensitive forKey:NSURLVolumeSupportsCaseSensitiveNamesKey error:NULL];
	BOOL matchCase = caseSensitive == nil || caseSensitive.boolValue;
	NSArray<NSString *> *targetComponents = checkoutPath.pathComponents;
	NSArray<NSString *> *destinationComponents = destination.pathComponents;
	if (targetComponents.count < destinationComponents.count &&
		GTClonePathHasPrefix(destinationComponents, targetComponents, matchCase)) {
		git_error_set_str(GIT_ERROR_INVALID, "a clone's checkout target cannot be an ancestor of the destination");
		return GIT_EINVALID;
	}

	// Keep checkout into the destination or one of its descendants in the stage.
	if (GTClonePathHasPrefix(targetComponents, destinationComponents, matchCase)) {
		checkoutPath = @(git_repository_workdir(repository));
		for (NSUInteger i = destinationComponents.count; i < targetComponents.count; i++) {
			checkoutPath = [checkoutPath stringByAppendingPathComponent:targetComponents[i]];
		}
	}
	checkout.target_directory = checkoutPath.fileSystemRepresentation;
	return git_checkout_head(repository, &checkout);
}

struct GTCloneStage {
	int container;
	const char *name;
	int directory;
	struct stat containerIdentity;
	struct stat directoryIdentity;
	BOOL existingDestination;
	BOOL published;
};

static BOOL GTCloneContainerMatches(struct GTCloneStage stage, NSString *requestedPath, NSString *containerPath) {
	NSString *requestedContainer = stage.existingDestination ? requestedPath : requestedPath.stringByDeletingLastPathComponent;
	return GTCloneDirectoryAtPath(requestedContainer, stage.containerIdentity) &&
		GTCloneDirectoryAtPath(containerPath, stage.containerIdentity) &&
		GTCloneDirectoryAtName(stage.container, stage.name, stage.directoryIdentity);
}

static git_repository *GTCloneAndPublish(struct GTCloneStage *stage, NSURL *originURL, NSString *requestedPath, NSString *destination,
	NSString *containerPath, NSString *stagePath, const git_clone_options *cloneOptions, git_checkout_options checkout,
	GTCloneRenameBlock renameEntry, NSError *__autoreleasing _Nullable * _Nonnull error) {
	if (!GTCloneContainerMatches(*stage, requestedPath, containerPath)) {
		*error = GTClonePOSIXError(requestedPath, EEXIST);
		return NULL;
	}
	__attribute__((objc_precise_lifetime)) NSString *origin = originURL.isFileURL ? originURL.path : originURL.absoluteString;
	const char *remoteURL = originURL.isFileURL ? origin.fileSystemRepresentation : origin.UTF8String;
	git_repository *repository = NULL;
	int status = git_clone(&repository, remoteURL, stagePath.fileSystemRepresentation, cloneOptions);
	if (status != GIT_OK) {
		*error = [NSError git_errorFor:status description:@"Failed to clone repository from %@ to %@.", originURL, requestedPath];
		return NULL;
	}
	if (git_repository_oid_type(repository) != GIT_OID_SHA1) {
		git_repository_free(repository);
		GTSetUnsupportedObjectFormatError([NSString stringWithFormat:@"Failed to clone the repository to %@.", requestedPath], error);
		return NULL;
	}
	if (!GTCloneContainerMatches(*stage, requestedPath, containerPath)) {
		git_repository_free(repository);
		*error = GTClonePOSIXError(requestedPath, EEXIST);
		return NULL;
	}

	status = GTCheckoutStagedClone(repository, checkout, destination, containerPath);
	git_repository_free(repository);
	if (status != GIT_OK) {
		*error = [NSError git_errorFor:status description:@"Failed to check out the clone at %@.", requestedPath];
		return NULL;
	}
	if (!GTCloneContainerMatches(*stage, requestedPath, containerPath)) {
		*error = GTClonePOSIXError(requestedPath, EEXIST);
		return NULL;
	}

	struct stat gitDirectoryIdentity = stage->existingDestination ? stage->containerIdentity : stage->directoryIdentity;
	if (!cloneOptions->bare && (fstatat(stage->directory, ".git", &gitDirectoryIdentity, AT_SYMLINK_NOFOLLOW) != 0 ||
		!S_ISDIR(gitDirectoryIdentity.st_mode))) {
		*error = GTClonePOSIXError(requestedPath, EIO);
		return NULL;
	}

	BOOL partial = NO;
	if (!stage->existingDestination) {
		status = renameEntry(stage->container, stage->name, stage->container, destination.lastPathComponent.fileSystemRepresentation);
	} else if (cloneOptions->bare && GTCheckBareCloneDestination(stage->container, stage->name) != 0) {
		status = -1;
	} else {
		status = GTPublishCloneEntries(stage->directory, stage->container, cloneOptions->bare ? "HEAD" : ".git", renameEntry, &partial);
	}
	if (status != 0) {
		*error = GTClonePublicationError(requestedPath, errno);
		if (partial) *error = GTCloneErrorWithDetail(*error, [NSString stringWithFormat:@"Partially published clone files remain at %@.", destination]);
		return NULL;
	}

	stage->published = YES;
	struct stat expected = stage->existingDestination ? stage->containerIdentity : stage->directoryIdentity;
	if (GTCloneDirectoryAtPath(destination, expected) && GTCloneDirectoryAtPath(requestedPath, expected)) {
		repository = GTOpenPublishedClone(destination, cloneOptions->bare, expected, gitDirectoryIdentity, error);
		if (repository == NULL) return NULL;
		if (GTCloneDirectoryAtPath(destination, expected) && GTCloneDirectoryAtPath(requestedPath, expected)) return repository;
		git_repository_free(repository);
	}
	*error = GTCloneErrorWithDetail(GTClonePOSIXError(requestedPath, EEXIST),
		[NSString stringWithFormat:@"The clone was published at %@, but the destination path changed.", destination]);
	return NULL;
}

+ (instancetype)initializeEmptyRepositoryAtFileURL:(NSURL *)localFileURL options:(NSDictionary *)optionsDict error:(NSError **)error {
	if (!localFileURL.isFileURL || localFileURL.path == nil) {
		if (error != NULL) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnsupportedSchemeError userInfo:@{ NSLocalizedDescriptionKey: NSLocalizedString(@"Invalid file path URL to initialize repository.", @"") }];
		return nil;
	}

	git_repository_init_options options = GIT_REPOSITORY_INIT_OPTIONS_INIT;
	options.mode = (uint32_t)
	[optionsDict[GTRepositoryInitOptionsMode] unsignedIntegerValue];
	options.workdir_path = [optionsDict[GTRepositoryInitOptionsWorkingDirectoryPath] UTF8String];
	options.description = [optionsDict[GTRepositoryInitOptionsDescription] UTF8String];
	options.template_path = [optionsDict[GTRepositoryInitOptionsTemplateURL] path].UTF8String;
	options.initial_head = [optionsDict[GTRepositoryInitOptionsInitialHEAD] UTF8String];
	options.origin_url = [optionsDict[GTRepositoryInitOptionsOriginURLString] UTF8String];

	// This default mirrors git_repository_init().
	NSNumber *flags = optionsDict[GTRepositoryInitOptionsFlags];
	uint32_t initFlags = (flags == nil ? GIT_REPOSITORY_INIT_MKPATH : (uint32_t)flags.unsignedIntegerValue);
	BOOL withoutDotGit = (initFlags & GTRepositoryInitWithoutDotGit) != 0;
	BOOL bare = (initFlags & GIT_REPOSITORY_INIT_BARE) != 0;
	options.flags = initFlags & ~(uint32_t)GTRepositoryInitWithoutDotGit;

	// libgit2 2.0 removed GIT_REPOSITORY_INIT_NO_DOTGIT_DIR and stopped
	// appending ".git" whenever a working directory is given. Reproduce the
	// libgit2 1.9 rules here so callers keep getting the same layout:
	// - a working directory without GTRepositoryInitWithoutDotGit still puts
	//   the git directory at <path>/.git;
	// - GTRepositoryInitWithoutDotGit without a working directory cannot pick
	//   one for a non-bare repository, and fails as it used to.
	// Unlike libgit2 1.9, a <path> that already is a git directory (from
	// `git init --separate-git-dir`, GTRepositoryInitWithoutDotGit, or libgit2
	// 2.0 without these rules) is passed on unchanged. libgit2 then
	// reinitializes it in place, or refuses with GIT_EEXISTS under
	// GTRepositoryInitWithoutReinitializing, instead of creating a second
	// repository inside it and pointing the working directory there.
	// Either way, an existing repository is only reinitialized if the
	// working directory already is its own (see
	// GTRepositoryCheckReinitialization()).
	NSString *repositoryPath = localFileURL.path;
	BOOL hasDotGit = [repositoryPath.lastPathComponent isEqualToString:@".git"];
	if (!bare && !hasDotGit) {
		if (options.workdir_path != NULL && !withoutDotGit) {
			if (!GTPathIsGitDirectory(repositoryPath)) {
				repositoryPath = [repositoryPath stringByAppendingPathComponent:@".git"];
			}
		} else if (options.workdir_path == NULL && withoutDotGit) {
			git_error_set_str(GIT_ERROR_REPOSITORY, "cannot pick working directory for non-bare repository that isn't a '.git' directory");
			if (error != NULL) *error = [NSError git_errorFor:GIT_ERROR description:@"Failed to initialize empty repository at URL %@.", localFileURL];
			return nil;
		}
	}

	// Under GTRepositoryInitWithoutReinitializing libgit2 refuses an existing
	// repository before changing it, though with
	// GTRepositoryInitCreatingIntermediateDirectories it may first create a
	// missing working directory. Otherwise, work out the git directory and
	// working directory libgit2 will use, as repo_init_directories() does
	// from what we pass it, and check an existing repository there before
	// libgit2 rewrites it.
	if ((initFlags & GTRepositoryInitWithoutReinitializing) == 0) {
		NSString *givenWorkingDirectory = optionsDict[GTRepositoryInitOptionsWorkingDirectoryPath];
		NSString *gitDirectory = repositoryPath;
		if (!bare && givenWorkingDirectory == nil && !hasDotGit) {
			gitDirectory = [repositoryPath stringByAppendingPathComponent:@".git"];
		}

		if (GTPathIsGitDirectory(gitDirectory)) {
			NSString *workingDirectory = nil;
			if (!bare) {
				if (givenWorkingDirectory == nil) {
					workingDirectory = gitDirectory.stringByDeletingLastPathComponent;
				} else if ([givenWorkingDirectory hasPrefix:@"/"]) {
					// libgit2 roots only a path that starts with "/"
					// (git_fs_path_root); -isAbsolutePath would also take
					// one that starts with "~".
					workingDirectory = givenWorkingDirectory;
				} else {
					// libgit2 resolves a relative working directory from the
					// git directory.
					workingDirectory = [gitDirectory stringByAppendingPathComponent:givenWorkingDirectory];
				}
			}
			if (!GTRepositoryCheckReinitialization(gitDirectory, workingDirectory, error)) return nil;
		}
	}

	const char *path = repositoryPath.fileSystemRepresentation;
	git_repository *repository = NULL;
	int gitError = git_repository_init_ext(&repository, path, &options);
	if (gitError != GIT_OK || repository == NULL) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to initialize empty repository at URL %@.", localFileURL];
		return nil;
	}
	if (!GTRepositoryEnsureSupportedObjectFormat(repository, error)) return nil;

	return [[self alloc] initWithGitRepository:repository];
}

+ (instancetype)repositoryWithURL:(NSURL *)localFileURL error:(NSError **)error {
	return [[self alloc] initWithURL:localFileURL error:error];
}

- (instancetype)init {
	NSAssert(NO, @"Call to an unavailable initializer.");
	return nil;
}

- (instancetype)initWithGitRepository:(git_repository *)repository {
	NSParameterAssert(repository != nil);

	// The receiver owns the repository from here on, so it frees one it can't
	// wrap. Callers that can report an error check this before getting here.
	if (!GTRepositoryEnsureSupportedObjectFormat(repository, NULL)) return nil;

	self = [super init];
	if (self == nil) return nil;

	_git_repository = repository;

	return self;
}

- (instancetype)initWithURL:(NSURL *)localFileURL error:(NSError **)error {
	if (![localFileURL isFileURL] || localFileURL.path == nil) {
		if (error != NULL) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnsupportedSchemeError userInfo:@{ NSLocalizedDescriptionKey: NSLocalizedString(@"Invalid file path URL to open.", @"") }];
		return nil;
	}

	git_repository *r;
	int gitError = git_repository_open(&r, localFileURL.path.fileSystemRepresentation);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to open repository at URL %@.", localFileURL];
		return nil;
	}
	if (!GTRepositoryEnsureSupportedObjectFormat(r, error)) return nil;

	return [self initWithGitRepository:r];
}

- (instancetype)initWithURL:(NSURL *)localFileURL flags:(NSInteger)flags ceilingDirs:(NSArray<NSURL *> *)ceilingDirURLs error:(NSError **)error {
	if (!localFileURL.isFileURL || localFileURL.path == nil) {
		if (error != NULL) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnsupportedSchemeError userInfo:@{ NSLocalizedDescriptionKey: NSLocalizedString(@"Invalid file path URL to open.", @"") }];
		return nil;
	}

	// Concatenate URL paths.
	NSMutableString *ceilingDirsString;
	if (ceilingDirURLs.count > 0) {
		ceilingDirsString = [[NSMutableString alloc] init];
		[ceilingDirURLs enumerateObjectsUsingBlock:^(NSURL * _Nonnull url, NSUInteger idx, BOOL * _Nonnull stop) {
			if (idx < ceilingDirURLs.count - 1) {
				[ceilingDirsString appendString:[NSString stringWithFormat:@"%@%c", url.path, GIT_PATH_LIST_SEPARATOR]];
			} else {
				NSString *path = url.path;
				NSAssert(path != nil, @"Unexpected nil path component");
				[ceilingDirsString appendString:path];
			}
		}];
	}

	git_repository *r;
	int gitError = git_repository_open_ext(&r, localFileURL.path.fileSystemRepresentation, (unsigned int)flags, ceilingDirsString.fileSystemRepresentation);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to open repository at URL %@.", localFileURL];
		return nil;
	}
	if (!GTRepositoryEnsureSupportedObjectFormat(r, error)) return nil;

	return [self initWithGitRepository:r];
}


typedef void(^GTTransferProgressBlock)(const git_indexer_progress *progress, BOOL *stop);

static int transferProgressCallback(const git_indexer_progress *progress, void *payload) {
	if (payload == NULL) return 0;
	struct GTClonePayload *pld = payload;
	if (pld->transferProgressBlock == NULL) return 0;

	BOOL stop = NO;
	pld->transferProgressBlock(progress, &stop);
	return (stop ? GIT_EUSER : 0);
}

struct GTClonePayload {
	GTCredentialAcquireCallbackInfo credProvider;
	__unsafe_unretained GTTransferProgressBlock transferProgressBlock;
};

static int remoteCreate(git_remote **remote, git_repository *repo, const char *name, const char *url, void *payload)
{
	int error;
	if ((error = git_remote_create(remote, repo, name, url)) < 0)
		return error;

	return GIT_OK;
}

struct GTRemoteCreatePayload {
	git_remote_callbacks remoteCallbacks;
};

+ (instancetype _Nullable)cloneFromURL:(NSURL *)originURL toWorkingDirectory:(NSURL *)workdirURL options:(NSDictionary * _Nullable)options error:(NSError **)error transferProgressBlock:(void (^ _Nullable)(const git_indexer_progress *, BOOL *stop))transferProgressBlock {
	return [self gt_cloneFromURL:originURL toWorkingDirectory:workdirURL options:options error:error transferProgressBlock:transferProgressBlock
		renameEntry:^int(int source, const char *sourceName, int destination, const char *destinationName) {
			return renameatx_np(source, sourceName, destination, destinationName, RENAME_EXCL);
		}];
}

+ (instancetype _Nullable)gt_cloneFromURL:(NSURL *)originURL toWorkingDirectory:(NSURL *)workdirURL options:(NSDictionary * _Nullable)options error:(NSError **)error transferProgressBlock:(void (^ _Nullable)(const git_indexer_progress *, BOOL *stop))transferProgressBlock renameEntry:(GTCloneRenameBlock)renameEntry {

	git_clone_options cloneOptions = GIT_CLONE_OPTIONS_INIT;

	NSNumber *bare = options[GTRepositoryCloneOptionsBare];
	cloneOptions.bare = (bare == nil ? 0 : bare.boolValue);

	NSNumber *checkout = options[GTRepositoryCloneOptionsPerformCheckout];
	BOOL doCheckout = (checkout != nil ? checkout.boolValue : YES);
	__attribute__((objc_precise_lifetime)) GTCheckoutOptions *checkoutOptions = options[GTRepositoryCloneOptionsCheckoutOptions];
	git_checkout_options requestedCheckout = GIT_CHECKOUT_OPTIONS_INIT;
	requestedCheckout.checkout_strategy = doCheckout ? GIT_CHECKOUT_SAFE : GIT_CHECKOUT_NONE;
	if (checkoutOptions != nil) requestedCheckout = *(checkoutOptions.git_checkoutOptions);
	cloneOptions.checkout_opts.checkout_strategy = GIT_CHECKOUT_NONE;

	GTCredentialProvider *provider = options[GTRepositoryCloneOptionsCredentialProvider];
	struct GTClonePayload payload = {
		.credProvider = {provider},
	};

	git_fetch_options fetchOptions = GIT_FETCH_OPTIONS_INIT;
	fetchOptions.callbacks.version = GIT_REMOTE_CALLBACKS_VERSION;

	if (provider) {
		fetchOptions.callbacks.credentials = GTCredentialAcquireCallback;
	}

	payload.transferProgressBlock = transferProgressBlock;

	fetchOptions.callbacks.transfer_progress = transferProgressCallback;
	fetchOptions.callbacks.payload = &payload;
	cloneOptions.fetch_opts = fetchOptions;
	cloneOptions.remote_cb = remoteCreate;

	BOOL localClone = [options[GTRepositoryCloneOptionsCloneLocal] boolValue];
	if (localClone) {
		cloneOptions.local = GIT_CLONE_NO_LOCAL;
	}

	NSURL *serverCertificateURL = options[GTRepositoryCloneOptionsServerCertificateURL];
	if (serverCertificateURL) {
		int gitError = git_libgit2_opts(GIT_OPT_SET_SSL_CERT_LOCATIONS, serverCertificateURL.fileSystemRepresentation, NULL);
		if (gitError < GIT_OK) {
			if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to configure the server certificate at %@", serverCertificateURL];
			return nil;
		}
	}

	// Any URL with an absolute path will do, as it did when this went straight
	// to git_clone.
	NSString *requestedPath = workdirURL.path;
	if (requestedPath == nil) {
		if (error != NULL) *error = GTClonePOSIXError(workdirURL.absoluteString, EINVAL);
		return nil;
	}
	NSString *existingPath;
	NSString *destination = GTResolveClonePath(requestedPath, &existingPath);
	if (destination == nil) {
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, errno);
		return nil;
	}

	BOOL existingDestination = [destination isEqualToString:existingPath];
	NSString *containerPath = existingDestination ? destination : destination.stringByDeletingLastPathComponent;
	NSArray<NSString *> *components = containerPath.pathComponents;
	NSArray<NSString *> *parents = [components subarrayWithRange:NSMakeRange(existingPath.pathComponents.count, components.count - existingPath.pathComponents.count)];
	int anchor = open(existingPath.fileSystemRepresentation, O_SEARCH | O_NOFOLLOW | O_CLOEXEC);
	if (anchor < 0) {
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, errno == ENOTDIR ? EEXIST : errno);
		return nil;
	}
	@onExit { close(anchor); };

	NSMutableArray<NSValue *> *createdParents = [NSMutableArray array];
	int container = GTOpenCloneParents(anchor, parents, createdParents);
	int openError = errno;
	__block BOOL published = NO;
	@onExit {
		if (!published) GTRemoveCloneParents(anchor, parents, createdParents);
	};
	if (container < 0) {
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, openError == ENOTDIR ? EEXIST : openError);
		return nil;
	}
	@onExit { close(container); };

	if (existingDestination) {
		NSArray<NSData *> *entries = GTDirectoryEntries(container);
		if (entries == nil || entries.count != 0) {
			if (error != NULL) *error = GTClonePOSIXError(requestedPath, entries == nil ? errno : EEXIST);
			return nil;
		}
	}
	char stageName[sizeof(GTCloneStageTemplate)];
	struct GTCloneStage stage = { .container = container, .name = stageName, .existingDestination = existingDestination };
	containerPath = GTResolvedPath(containerPath.fileSystemRepresentation);
	NSString *requestedContainer = existingDestination ? requestedPath : requestedPath.stringByDeletingLastPathComponent;
	if (containerPath == nil || fstat(container, &stage.containerIdentity) != 0 ||
		!GTCloneDirectoryAtPath(containerPath, stage.containerIdentity) || !GTCloneDirectoryAtPath(requestedContainer, stage.containerIdentity)) {
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, EEXIST);
		return nil;
	}
	destination = existingDestination ? containerPath : [containerPath stringByAppendingPathComponent:destination.lastPathComponent];

	// The template and generated names have the same filesystem byte length.
	char encodedStagePath[PATH_MAX];
	NSString *templatePath = [containerPath stringByAppendingPathComponent:[NSString stringWithFormat:@"%s", GTCloneStageTemplate]];
	if (![templatePath getFileSystemRepresentation:encodedStagePath maxLength:sizeof(encodedStagePath)]) {
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, ENAMETOOLONG);
		return nil;
	}
	__attribute__((objc_precise_lifetime)) NSString *destinationName = existingDestination ? nil : destination.lastPathComponent;
	if (GTCreateCloneStage(container, existingDestination ? 0700 : 0777, destinationName.fileSystemRepresentation, stageName) != 0) {
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, errno);
		return nil;
	}

	if (fstatat(container, stageName, &stage.directoryIdentity, AT_SYMLINK_NOFOLLOW) != 0 || !S_ISDIR(stage.directoryIdentity.st_mode)) {
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, EEXIST);
		return nil;
	}
	stage.directory = openat(container, stageName, O_SEARCH | O_NOFOLLOW | O_CLOEXEC);
	struct stat openedStage;
	if (stage.directory < 0 || fstat(stage.directory, &openedStage) != 0 || !GTCloneSameDirectory(stage.directoryIdentity, openedStage)) {
		int stageError = stage.directory < 0 ? errno : EEXIST;
		if (stage.directory >= 0) close(stage.directory);
		if (GTCloneDirectoryAtName(container, stageName, stage.directoryIdentity)) unlinkat(container, stageName, AT_REMOVEDIR);
		if (error != NULL) *error = GTClonePOSIXError(requestedPath, stageError);
		return nil;
	}
	@onExit { close(stage.directory); };

	NSString *stagePath = [containerPath stringByAppendingPathComponent:[NSString stringWithFormat:@"%s", stageName]];
	NSError *failure = nil;
	git_repository *repository = NULL;
	if (existingDestination && GTSetCloneStageInheritance(container, stage.directory) != 0) {
		failure = GTClonePOSIXError(requestedPath, errno);
	} else {
		repository = GTCloneAndPublish(&stage, originURL, requestedPath, destination, containerPath, stagePath,
			&cloneOptions, requestedCheckout, renameEntry, &failure);
	}
	published = stage.published;

	if ((!published || existingDestination) && GTDiscardCloneDirectory(container, stageName, stage.directory, stage.directoryIdentity) != 0) {
		int cleanupError = errno;
		NSString *reason = [NSString stringWithFormat:@"Could not remove the temporary clone at %@ (%s).", stagePath, strerror(cleanupError)];
		if (failure != nil) {
			failure = GTCloneErrorWithDetail(failure, reason);
		} else {
			failure = GTCloneErrorWithDetail(GTClonePOSIXError(requestedPath, cleanupError),
				[NSString stringWithFormat:@"The clone is in place at %@. %@", destination, reason]);
		}
	}
	if (repository != NULL && failure == nil) {
		struct stat expected = existingDestination ? stage.containerIdentity : stage.directoryIdentity;
		if (!GTCloneDirectoryAtPath(requestedPath, expected)) {
			failure = GTCloneErrorWithDetail(GTClonePOSIXError(requestedPath, EEXIST),
				[NSString stringWithFormat:@"The clone was published at %@, but the destination path changed.", destination]);
		}
	}
	if (failure != nil) {
		git_repository_free(repository);
		if (error != NULL) *error = failure;
		return nil;
	}
	return [[self alloc] initWithGitRepository:repository];
}

- (id)lookUpObjectByGitOid:(const git_oid *)oid objectType:(GTObjectType)type error:(NSError **)error {
	git_object *obj;

	int gitError = git_object_lookup(&obj, self.git_repository, oid, (git_object_t)type);
	if (gitError < GIT_OK) {
		if (error != NULL) {
			char oid_str[GIT_OID_MAX_HEXSIZE + 1];
			git_oid_tostr(oid_str, sizeof(oid_str), oid);
			*error = [NSError git_errorFor:gitError description:@"Failed to lookup object" userInfo:@{GTGitErrorOID: [GTOID oidWithGitOid:oid]} failureReason:@"The object %s couldn't be found in the repository.", oid_str];
		}
		return nil;
	}

	return [GTObject objectWithObj:obj inRepository:self];
}

- (id)lookUpObjectByGitOid:(const git_oid *)oid error:(NSError **)error {
	return [self lookUpObjectByGitOid:oid objectType:GTObjectTypeAny error:error];
}

- (id)lookUpObjectByOID:(GTOID *)oid objectType:(GTObjectType)type error:(NSError **)error {
	return [self lookUpObjectByGitOid:oid.git_oid objectType:type error:error];
}

- (id)lookUpObjectByOID:(GTOID *)oid error:(NSError **)error {
	return [self lookUpObjectByOID:oid objectType:GTObjectTypeAny error:error];
}

- (id)lookUpObjectBySHA:(NSString *)sha objectType:(GTObjectType)type error:(NSError **)error {
	GTOID *oid = [[GTOID alloc] initWithSHA:sha error:error];
	if (!oid) return nil;

	return [self lookUpObjectByOID:oid objectType:type error:error];
}

- (id)lookUpObjectBySHA:(NSString *)sha error:(NSError **)error {
	return [self lookUpObjectBySHA:sha objectType:GTObjectTypeAny error:error];
}

- (id)lookUpObjectByRevParse:(NSString *)spec error:(NSError **)error {
	git_object *obj;
	int gitError = git_revparse_single(&obj, self.git_repository, spec.UTF8String);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Revision specifier lookup failed." failureReason:@"The revision specifier \"%@\" couldn't be parsed.", spec];
		return nil;
	}
	return [GTObject objectWithObj:obj inRepository:self];
}

- (GTBranch *)lookUpBranchWithName:(NSString *)branchName type:(GTBranchType)branchType success:(BOOL *)success error:(NSError **)error {
	NSParameterAssert(branchName != nil);

	git_reference *ref = NULL;
	int gitError = git_branch_lookup(&ref, self.git_repository, branchName.UTF8String, (git_branch_t)branchType);
	if (gitError < GIT_OK && gitError != GIT_ENOTFOUND) {
		if (success != NULL) *success = NO;
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Branch lookup failed"];

		return nil;
	}

	if (success != NULL) *success = YES;
	if (ref == NULL) return nil;

	GTReference *gtRef = [[GTReference alloc] initWithGitReference:ref repository:self];
	return [[GTBranch alloc] initWithReference:gtRef];
}

- (GTReference *)headReferenceWithError:(NSError **)error {
	git_reference *headRef;
	int gitError = git_repository_head(&headRef, self.git_repository);
	if (gitError != GIT_OK) {
		NSString *unborn = @"";
		if (gitError == GIT_EUNBORNBRANCH) {
			unborn = @" (unborn)";
		}
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to get HEAD%@", unborn];
		return nil;
	}

	return [[GTReference alloc] initWithGitReference:headRef repository:self];
}

typedef void (^GTRepositoryBranchEnumerationBlock)(GTBranch *branch, BOOL *stop);

- (BOOL)enumerateBranchesWithType:(GTBranchType)type error:(NSError **)error usingBlock:(GTRepositoryBranchEnumerationBlock)block {
	git_branch_iterator *iter = NULL;
	git_reference *gitRef = NULL;
	int gitError = git_branch_iterator_new(&iter, self.git_repository, (git_branch_t)type);
	if (gitError != GIT_OK) {
		if (error) *error = [NSError git_errorFor:gitError description:@"Branch enumeration failed"];
		return NO;
	}
	
	@onExit {
		git_branch_iterator_free(iter);
	};

	git_branch_t branchType;
	while ((gitError = git_branch_next(&gitRef, &branchType, iter)) == GIT_OK) {
		GTReference *ref = [[GTReference alloc] initWithGitReference:gitRef repository:self];
		GTBranch *branch = [GTBranch branchWithReference:ref];
		BOOL stop = NO;
		block(branch, &stop);
		if (stop) break;
	}

	if (gitError != GIT_OK && gitError != GIT_ITEROVER) {
		if (error) *error = [NSError git_errorFor:gitError description:@"Branch enumeration failed"];
		return NO;
	}

	return YES;
}

- (NSArray *)localBranchesWithError:(NSError **)error {
	NSMutableArray *localBranches = [NSMutableArray array];
	BOOL success = [self enumerateBranchesWithType:GTBranchTypeLocal error:error usingBlock:^(GTBranch *branch, BOOL *stop) {
		[localBranches addObject:branch];
	}];

	if (success != YES) return nil;

	return [localBranches copy];
}

- (NSArray *)remoteBranchesWithError:(NSError **)error {
	NSMutableArray *remoteBranches = [NSMutableArray array];
	BOOL success = [self enumerateBranchesWithType:GTBranchTypeRemote error:error usingBlock:^(GTBranch *branch, BOOL *stop) {
		if (![branch.shortName isEqualToString:@"HEAD"])
			[remoteBranches addObject:branch];
	}];

	if (success != YES) return nil;

	return [remoteBranches copy];
}

- (NSArray *)branchesWithPrefix:(NSString *)prefix error:(NSError **)error {
	NSArray *references = [self referenceNamesWithError:error];
	if (references == nil) return nil;

	NSMutableArray *branches = [NSMutableArray array];
	for (NSString *refName in references) {
		if (![refName hasPrefix:prefix]) continue;

		GTReference *ref = [self lookUpReferenceWithName:refName error:error];
		if (ref == nil) continue;

		GTBranch *branch = [[GTBranch alloc] initWithReference:ref];
		if (branch == nil) continue;

		[branches addObject:branch];
	}

	return branches;
}

- (NSArray *)branches:(NSError **)error {
	NSArray *localBranches = [self localBranchesWithError:error];
	if (localBranches == nil) return nil;

	NSMutableArray *remoteBranches = [[self remoteBranchesWithError:error] mutableCopy];
	if (remoteBranches == nil) return nil;

	NSMutableArray *branches = [NSMutableArray array];
	for (GTBranch *branch in localBranches) {
		GTBranch *trackingBranch = [branch trackingBranchWithError:NULL success:NULL];
		if (trackingBranch != nil) [remoteBranches removeObject:trackingBranch];
		[branches addObject:branch];
	}

	[branches addObjectsFromArray:remoteBranches];

	return branches;
}

- (NSArray *)remoteNamesWithError:(NSError **)error {
	git_strarray array;
	int gitError = git_remote_list(&array, self.git_repository);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to list all remotes."];
		return nil;
	}

	NSArray *remoteNames = [NSArray git_arrayWithStrarray:array];

	git_strarray_dispose(&array);

	return remoteNames;
}

- (BOOL)deleteRemoteNamed:(NSString *)remoteName error:(NSError **)error {
	int gitError = git_remote_delete(self.git_repository, [remoteName cStringUsingEncoding:NSUTF8StringEncoding]);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to delete remote."];
		return NO;
	}

	return YES;
}

struct GTRepositoryTagEnumerationInfo {
	__unsafe_unretained GTRepository *myself;
	__unsafe_unretained GTRepositoryTagEnumerationBlock block;
};

static int GTRepositoryForeachTagCallback(const char *name, git_oid *oid, void *payload) {
	struct GTRepositoryTagEnumerationInfo *info = payload;
	GTTag *tag = (GTTag *)[info->myself lookUpObjectByGitOid:oid objectType:GTObjectTypeTag error:NULL];

	BOOL stop = NO;
	if (tag != nil) {
		info->block(tag, &stop);
	}

	return stop ? GIT_EUSER : 0;
}

- (BOOL)enumerateTags:(NSError **)error block:(GTRepositoryTagEnumerationBlock)block {
	NSParameterAssert(block != nil);

	struct GTRepositoryTagEnumerationInfo payload = {
		.myself = self,
		.block = block,
	};
	int gitError = git_tag_foreach(self.git_repository, GTRepositoryForeachTagCallback, &payload);
	if (gitError != GIT_OK && gitError != GIT_EUSER) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to enumerate tags"];
		return NO;
	}

	return YES;
}

- (NSArray *)allTagsWithError:(NSError **)error {
	NSMutableArray *tagArray = [NSMutableArray array];
	BOOL success = [self enumerateTags:error block:^(GTTag *tag, BOOL *stop) {
		[tagArray addObject:tag];
	}];
	return success == YES ? tagArray : nil;
}

- (NSUInteger)numberOfCommitsInCurrentBranch:(NSError **)error {
	GTBranch *currentBranch = [self currentBranchWithError:error];
	if (currentBranch == nil) return NSNotFound;

	return [currentBranch numberOfCommitsWithError:error];
}

- (GTReference *)createReferenceNamed:(NSString *)name fromOID:(GTOID *)targetOID message:(NSString *)message error:(NSError **)error {
	NSParameterAssert(name != nil);
	NSParameterAssert(targetOID != nil);

	git_reference *ref;
	int gitError = git_reference_create(&ref, self.git_repository, name.UTF8String, targetOID.git_oid, 0, message.UTF8String);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to create direct reference to %@", targetOID];
		return nil;
	}

	return [[GTReference alloc] initWithGitReference:ref repository:self];
}

- (GTReference *)createReferenceNamed:(NSString *)name fromReference:(GTReference *)targetRef message:(NSString *)message error:(NSError **)error {
	NSParameterAssert(name != nil);
	NSParameterAssert(targetRef != nil);
	NSParameterAssert(targetRef.name != nil);

	git_reference *ref;
	int gitError = git_reference_symbolic_create(&ref, self.git_repository, name.UTF8String, targetRef.name.UTF8String, 0, message.UTF8String);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to create symbolic reference to %@", targetRef];
		return nil;
	}

	return [[GTReference alloc] initWithGitReference:ref repository:self];
}

- (GTBranch *)createBranchNamed:(NSString *)name fromOID:(GTOID *)targetOID message:(NSString *)message error:(NSError **)error {
	NSParameterAssert(name != nil);
	NSParameterAssert(targetOID != nil);

	GTReference *newRef = [self createReferenceNamed:[GTBranch.localNamePrefix stringByAppendingString:name] fromOID:targetOID message:message error:error];
	if (newRef == nil) return nil;

	return [GTBranch branchWithReference:newRef];
}

- (BOOL)isEmpty {
	return (BOOL) git_repository_is_empty(self.git_repository);
}

- (GTBranch *)currentBranchWithError:(NSError **)error {
	GTReference *head = [self headReferenceWithError:error];
	if (head == nil) return nil;

	return [GTBranch branchWithReference:head];
}

- (NSArray *)localCommitsRelativeToRemoteBranch:(GTBranch *)remoteBranch error:(NSError **)error {
	GTBranch *localBranch = [self currentBranchWithError:error];
	if (localBranch == nil) return nil;

	return [localBranch uniqueCommitsRelativeToBranch:remoteBranch error:error];
}

- (NSArray *)referenceNamesWithError:(NSError **)error {
	git_strarray array;
	int gitError = git_reference_list(&array, self.git_repository);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to list all references."];
		return nil;
	}

	NSArray *referenceNames = [NSArray git_arrayWithStrarray:array];

	git_strarray_dispose(&array);

	return referenceNames;
}

- (NSURL *)fileURL {
	const char *path = git_repository_workdir(self.git_repository);
	// bare repository, you may be looking for gitDirectoryURL
	if (path == NULL) return nil;

	return [NSURL fileURLWithPath:@(path) isDirectory:YES];
}

- (NSURL *)gitDirectoryURL {
	const char *path = git_repository_path(self.git_repository);
	if (path == NULL) return nil;

	return [NSURL fileURLWithPath:@(path) isDirectory:YES];
}

- (BOOL)isBare {
	return (BOOL)git_repository_is_bare(self.git_repository);
}

- (BOOL)isHEADDetached {
	return (BOOL)git_repository_head_detached(self.git_repository);
}

- (BOOL)isHEADUnborn {
	return (BOOL)git_repository_head_unborn(self.git_repository);
}

- (NSString *)preparedMessageWithError:(NSError * __autoreleasing *)error {
	void (^setErrorFromCode)(int) = ^(int errorCode) {
		if (errorCode == 0 || errorCode == GIT_ENOTFOUND) {
			// Not an error.
			return;
		}

		if (error != NULL) {
			*error = [NSError git_errorFor:errorCode description:@"Failed to read prepared message."];
		}
	};

	git_buf msg = GIT_BUF_INIT;
	int errorCode = git_repository_message(&msg, self.git_repository);
	if (errorCode != GIT_OK) {
		setErrorFromCode(errorCode);
		git_buf_dispose(&msg);
		return nil;
	}

	NSString *message = [[NSString alloc] initWithBytes:msg.ptr length:msg.size encoding:NSUTF8StringEncoding];

	git_buf_dispose(&msg);

	return message;
}

- (GTCommit *)mergeBaseBetweenFirstOID:(GTOID *)firstOID secondOID:(GTOID *)secondOID error:(NSError **)error {
	NSParameterAssert(firstOID != nil);
	NSParameterAssert(secondOID != nil);

	git_oid mergeBase;
	int errorCode = git_merge_base(&mergeBase, self.git_repository, firstOID.git_oid, secondOID.git_oid);
	if (errorCode < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:errorCode description:@"Failed to find merge base between commits %@ and %@.", firstOID.SHA, secondOID.SHA];
		return nil;
	}

	return [self lookUpObjectByGitOid:&mergeBase objectType:GTObjectTypeCommit error:error];
}

- (GTObjectDatabase *)objectDatabaseWithError:(NSError **)error {
	return [[GTObjectDatabase alloc] initWithRepository:self error:error];
}

- (GTConfiguration *)configurationWithError:(NSError **)error {
	git_config *config = NULL;
	int gitError = git_repository_config(&config, self.git_repository);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to get config for repository."];
		return nil;
	}

	return [[GTConfiguration alloc] initWithGitConfig:config repository:self];
}

- (GTIndex *)indexWithError:(NSError **)error {
	git_index *index = NULL;
	int gitError = git_repository_index(&index, self.git_repository);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to get index for repository."];
		return nil;
	}

	return [[GTIndex alloc] initWithGitIndex:index repository:self];
}

#pragma mark Submodules

static int submoduleEnumerationCallback(git_submodule *git_submodule, const char *name, void *payload) {
	GTRepositorySubmoduleEnumerationInfo *info = payload;

	NSError *error;
	// Use -submoduleWithName:error: so that we get a git_submodule that we own.
	GTSubmodule *submodule = [info->parentRepository submoduleWithName:@(name) error:&error];

	BOOL stop = NO;
	info->block(submodule, error, &stop);
	if (stop) return 1;

	if (info->recursive) {
		[[submodule submoduleRepository:NULL] enumerateSubmodulesRecursively:YES usingBlock:info->block];
	}

	return 0;
}

- (void)enumerateSubmodulesRecursively:(BOOL)recursive usingBlock:(void (^)(GTSubmodule *submodule, NSError *error, BOOL *stop))block {
	NSParameterAssert(block != nil);

	// Enumeration is synchronous, so it's okay for the objects here to be
	// unretained for the duration.
	GTRepositorySubmoduleEnumerationInfo info = {
		.recursive = recursive,
		.parentRepository = self,
		.block = block
	};

	git_submodule_foreach(self.git_repository, &submoduleEnumerationCallback, &info);
}

- (GTSubmodule *)submoduleWithName:(NSString *)name error:(NSError **)error {
	NSParameterAssert(name != nil);

	git_submodule *submodule;
	int gitError = git_submodule_lookup(&submodule, self.git_repository, name.UTF8String);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to look up submodule %@.", name];
		return nil;
	}

	return [[GTSubmodule alloc] initWithGitSubmodule:submodule parentRepository:self];
}

#pragma mark User

+ (NSString *)defaultUserName {
	NSString *name = NSFullUserName();
	if (name.length == 0) name = NSUserName();
	if (name.length == 0) name = @"nobody";
	return name;
}

+ (NSString *)defaultEmail {
	NSString *username = NSUserName();
	if (username.length == 0) username = @"nobody";
	NSString *domain = NSProcessInfo.processInfo.hostName ?: @"nowhere.local";
	return [NSString stringWithFormat:@"%@@%@", username, domain];
}

- (GTSignature *)userSignatureForNow {
	GTConfiguration *configuration = [self configurationWithError:NULL];
	NSString *name = [configuration stringForKey:@"user.name"];
	if (name.length == 0) name = self.class.defaultUserName;

	NSString *email = [configuration stringForKey:@"user.email"];
	if (email.length == 0) email = self.class.defaultEmail;

	NSDate *now = [NSDate date];
	GTSignature *signature = [[GTSignature alloc] initWithName:name email:email time:now];
	if (signature != nil) return signature;

	return [[GTSignature alloc] initWithName:self.class.defaultUserName email:self.class.defaultEmail time:now];
}

#pragma mark Tagging

- (BOOL)createLightweightTagNamed:(NSString *)tagName target:(GTObject *)target error:(NSError **)error {
	NSParameterAssert(tagName != nil);
	NSParameterAssert(target != nil);

	git_oid oid;
	int gitError = git_tag_create_lightweight(&oid, self.git_repository, tagName.UTF8String, target.git_object, 0);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Cannot create lightweight tag"];
		return NO;
	}

	return YES;
}

- (GTOID *)OIDByCreatingTagNamed:(NSString *)tagName target:(GTObject *)theTarget tagger:(GTSignature *)theTagger message:(NSString *)theMessage error:(NSError **)error {
	git_oid oid;
	int gitError = git_tag_create(&oid, self.git_repository, [tagName UTF8String], theTarget.git_object, theTagger.git_signature, [theMessage UTF8String], 0);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to create tag in repository"];
		return nil;
	}

	return [GTOID oidWithGitOid:&oid];
}

- (GTTag *)createTagNamed:(NSString *)tagName target:(GTObject *)theTarget tagger:(GTSignature *)theTagger message:(NSString *)theMessage error:(NSError **)error {
	GTOID *oid = [self OIDByCreatingTagNamed:tagName target:theTarget tagger:theTagger message:theMessage error:error];
	return oid ? [self lookUpObjectByOID:oid objectType:GTObjectTypeTag error:error] : nil;
}

#pragma mark Checkout

- (BOOL)moveHEADToReference:(GTReference *)reference error:(NSError **)error {
	NSParameterAssert(reference != nil);

	int gitError = git_repository_set_head(self.git_repository, reference.name.UTF8String);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to move HEAD to reference %@", reference.name];
	}

	return gitError == GIT_OK;
}

- (BOOL)moveHEADToCommit:(GTCommit *)commit error:(NSError **)error {
	NSParameterAssert(commit != nil);

	int gitError = git_repository_set_head_detached(self.git_repository, commit.OID.git_oid);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to move HEAD to commit %@", commit.SHA];
	}

	return gitError == GIT_OK;
}

- (BOOL)performCheckout:(GTObject *)target options:(GTCheckoutOptions * _Nullable)options error:(NSError **)error {
	int gitError = git_checkout_tree(self.git_repository, target.git_object, options.git_checkoutOptions);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to checkout tree."];
	}
	return gitError == GIT_OK;
}

- (BOOL)checkoutCommit:(GTCommit *)targetCommit options:(GTCheckoutOptions *)options error:(NSError **)error {
	BOOL success = [self performCheckout:targetCommit options:options error:error];
	if (success == NO) return NO;
	return [self moveHEADToCommit:targetCommit error:error];
}

- (BOOL)checkoutReference:(GTReference *)targetReference options:(GTCheckoutOptions *)options error:(NSError **)error {
	GTOID *targetOID = [targetReference targetOID];
	GTObject *target = [self lookUpObjectByOID:targetOID error:error];
	if (target == nil) return NO;
	BOOL success = [self performCheckout:target options:options error:error];
	if (success == NO) return NO;
	return [self moveHEADToReference:targetReference error:error];
}

- (BOOL)checkoutTree:(GTTree *)targetTree options:(GTCheckoutOptions * _Nullable)options error:(NSError **)error {
	return [self performCheckout:targetTree options:options error:error];
}

- (BOOL)checkoutIndex:(GTIndex *)index options:(GTCheckoutOptions *)options error:(NSError **)error {
	int gitError = git_checkout_index(self.git_repository, index.git_index, options.git_checkoutOptions);
	if (gitError < GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to checkout index."];
		return NO;
	}
	return YES;
}

- (void)flushAttributesCache {
	git_attr_cache_flush(self.git_repository);
}

- (GTFilterList *)filterListWithPath:(NSString *)path blob:(GTBlob *)blob mode:(GTFilterSourceMode)mode options:(GTFilterListOptions)options success:(BOOL *)success error:(NSError **)error {
	NSParameterAssert(path != nil);

	git_filter_list *list = NULL;
	int gitError = git_filter_list_load(&list, self.git_repository, blob.git_blob, path.UTF8String, (git_filter_mode_t)mode, options);
	if (gitError != GIT_OK) {
		if (success != NULL) *success = NO;
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to load filter list for %@", path];

		return nil;
	}

	if (success != NULL) *success = YES;
	if (list == NULL) {
		return nil;
	} else {
		return [[GTFilterList alloc] initWithGitFilterList:list];
	}
}

- (BOOL)calculateAhead:(size_t *)ahead behind:(size_t *)behind ofOID:(GTOID *)headOID relativeToOID:(GTOID *)baseOID error:(NSError **)error {
	NSParameterAssert(headOID != nil);
	NSParameterAssert(baseOID != nil);

	int errorCode = git_graph_ahead_behind(ahead, behind, self.git_repository, headOID.git_oid, baseOID.git_oid);
	if (errorCode != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:errorCode description:@"Failed to calculate ahead/behind count of %@ relative to %@", headOID, baseOID];

		return NO;
	}

	return YES;
}

- (GTEnumerator *)enumeratorForUniqueCommitsFromOID:(GTOID *)fromOID relativeToOID:(GTOID *)relativeOID error:(NSError **)error {
	NSParameterAssert(fromOID != nil);
	NSParameterAssert(relativeOID != nil);

	GTEnumerator *enumerator = [[GTEnumerator alloc] initWithRepository:self error:error];
	if (enumerator == nil) return nil;

	BOOL success = [enumerator pushSHA:fromOID.SHA error:error];
	if (!success) return nil;

	success = [enumerator hideSHA:relativeOID.SHA error:error];
	if (!success) return nil;

	return enumerator;
}

- (BOOL)calculateState:(GTRepositoryStateType *)state withError:(NSError **)error {
	NSParameterAssert(state != NULL);

	int result = git_repository_state(self.git_repository);
	if (result < 0) {
		if (error != NULL) *error = [NSError git_errorFor:result description:@"Failed to calculate repository state"];
		return NO;
	}

	*state = result;
	return YES;
}

- (BOOL)cleanupStateWithError:(NSError **)error {
	int errorCode = git_repository_state_cleanup(self.git_repository);
	if (errorCode != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:errorCode description:@"Failed to clean up repository state"];
	}
	return YES;
}

#pragma mark Notes

- (GTNote *)createNote:(NSString *)note target:(GTObject *)theTarget referenceName:(NSString *)referenceName author:(GTSignature *)author committer:(GTSignature *)committer overwriteIfExists:(BOOL)overwrite error:(NSError **)error {
	git_oid oid;

	int gitError = git_note_create(&oid, self.git_repository, referenceName.UTF8String, author.git_signature, committer.git_signature, theTarget.OID.git_oid, [note UTF8String], overwrite ? 1 : 0);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to create a note in repository"];

		return nil;
	}

	return [[GTNote alloc] initWithTargetOID:theTarget.OID repository:self referenceName:referenceName error:error];
}

- (BOOL)removeNoteFromObject:(GTObject *)parentObject referenceName:(NSString *)referenceName author:(GTSignature *)author committer:(GTSignature *)committer error:(NSError **)error {
	int gitError = git_note_remove(self.git_repository, referenceName.UTF8String, author.git_signature, committer.git_signature, parentObject.OID.git_oid);
	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to delete note from %@", parentObject];
		return NO;
	}

	return YES;
}

- (BOOL)enumerateNotesWithReferenceName:(NSString *)referenceName error:(NSError **)error usingBlock:(void (^)(GTNote *note, GTObject *object, NSError *error, BOOL *stop))block {
	git_note_iterator *iter = NULL;

	int gitError = git_note_iterator_new(&iter, self.git_repository, referenceName.UTF8String);

	if (gitError != GIT_OK) {
		if (error != NULL) *error = [NSError git_errorFor:gitError description:@"Failed to enumerate notes"];
		return NO;
	}

	@onExit {
		git_note_iterator_free(iter);
	};

	git_oid note_id;
	git_oid object_id;
	BOOL success = YES;
	int iterError = GIT_OK;

	while ((iterError = git_note_next(&note_id, &object_id, iter)) == GIT_OK) {
		NSError *lookupErr = nil;

		GTNote *note = [[GTNote alloc] initWithTargetOID:[GTOID oidWithGitOid:&object_id] repository:self referenceName:referenceName error:&lookupErr];
		GTObject *obj = nil;

		if (note != nil) obj = [self lookUpObjectByGitOid:&object_id error:&lookupErr];

		BOOL stop = NO;
		block(note, obj, lookupErr, &stop);
		if (stop) {
			break;
		}
	}

	if (iterError != GIT_OK && iterError != GIT_ITEROVER) {
		if (error != NULL) *error = [NSError git_errorFor:iterError description:@"Iterator error"];
	}

	return success;
}

@end
