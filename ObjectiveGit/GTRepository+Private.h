//
//  GTRepository+Private.h
//  ObjectiveGitFramework
//
//  Created by Etienne on 15/07/13.
//  Copyright (c) 2013 GitHub, Inc. All rights reserved.
//

#import <ObjectiveGit/GTRepository.h>

NS_ASSUME_NONNULL_BEGIN

/// libgit2 2.0 opens SHA-256 repositories, but ObjectiveGit still treats
/// object IDs as SHA-1 throughout, so it refuses them, as libgit2 1.9 did.
///
/// repository - A repository libgit2 just created or opened. Must not be NULL.
/// error      - If not NULL, set to a GIT_ENOTSUPPORTED error when the
///              repository is refused.
///
/// Returns YES if ObjectiveGit can wrap the repository. Returns NO, after
/// freeing the repository, if it uses another object ID format.
BOOL GTRepositoryEnsureSupportedObjectFormat(git_repository *repository, NSError **error);

typedef int (^GTCloneRenameBlock)(int source, const char *sourceName, int destination, const char *destinationName);

@interface GTRepository ()

/// Internal entry point so publication failures can be supplied per clone.
+ (instancetype _Nullable)gt_cloneFromURL:(NSURL *)originURL
	toWorkingDirectory:(NSURL *)workdirURL
	options:(NSDictionary * _Nullable)options
	error:(NSError **)error
	transferProgressBlock:(void (^ _Nullable)(const git_indexer_progress *, BOOL *stop))transferProgressBlock
	renameEntry:(GTCloneRenameBlock)renameEntry;

- (id _Nullable)lookUpObjectByGitOid:(const git_oid *)oid objectType:(GTObjectType)type error:(NSError **)error;
- (id _Nullable)lookUpObjectByGitOid:(const git_oid *)oid error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
