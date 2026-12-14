//
//  GTRepositorySpec.m
//  ObjectiveGitFramework
//
//  Created by Justin Spahr-Summers on 2013-04-29.
//  Copyright (c) 2013 GitHub, Inc. All rights reserved.
//

@import ObjectiveGit;
@import Nimble;
@import Quick;

#import "QuickSpec+GTFixtures.h"
#import "../ObjectiveGit/GTRepository+Private.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>

#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#import "git2/blob.h"
#import "git2/commit.h"
#import "git2/config.h"
#import "git2/repository.h"
#import "git2/signature.h"
#import "git2/tree.h"

static NSString *GTCloneACLText(NSURL *url) {
	acl_t acl = acl_get_file(url.fileSystemRepresentation, ACL_TYPE_EXTENDED);
	if (acl == NULL) return nil;
	char *bytes = acl_to_text(acl, NULL);
	NSString *text = bytes == NULL ? nil : @(bytes);
	if (bytes != NULL) acl_free(bytes);
	acl_free(acl);
	return text;
}

static NSURL *GTCloneLongPath(NSURL *root, size_t length) {
	char resolved[PATH_MAX];
	if (realpath(root.fileSystemRepresentation, resolved) == NULL) return nil;
	NSString *path = @(resolved);
	while (length - strlen(path.fileSystemRepresentation) > 201) {
		path = [path stringByAppendingPathComponent:[@"" stringByPaddingToLength:195 withString:@"p" startingAtIndex:0]];
	}
	NSString *multibyte = @"é";
	size_t prefix = strlen(path.fileSystemRepresentation) + 1 + strlen(multibyte.fileSystemRepresentation);
	if (prefix > length) return [NSURL fileURLWithPath:[path stringByAppendingPathComponent:@"end"]];
	NSString *component = [multibyte stringByPaddingToLength:1 + length - prefix withString:@"x" startingAtIndex:0];
	return [NSURL fileURLWithPath:[path stringByAppendingPathComponent:component]];
}

QuickSpecBegin(GTRepositorySpec)

static NSString * const readmeFile = @"README.md";
static NSString * const readme1File = @"README1.txt";


__block GTRepository *repository;

beforeEach(^{
	repository = QuickSpec.current.testAppFixtureRepository;
	expect(repository).notTo(beNil());
});

describe(@"+initializeEmptyRepositoryAtFileURL:bare:error:", ^{
	it(@"should initialize a repository with a working directory by default", ^{
		NSURL *newRepoURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"init-repo"];

		NSError *error;
		GTRepository *repository = [GTRepository initializeEmptyRepositoryAtFileURL:newRepoURL options:nil error:&error];
		expect(repository).notTo(beNil());
		expect(error).to(beNil());
		
		expect(repository.gitDirectoryURL).notTo(beNil());
		expect(@(repository.bare)).to(beFalsy());
	});

	it(@"should initialize a bare repository", ^{
		NSURL *newRepoURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"init-repo.git"];
		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitBare | GTRepositoryInitCreatingRepositoryDirectory)
		};

		NSError *error;
		GTRepository *repository = [GTRepository initializeEmptyRepositoryAtFileURL:newRepoURL options:options error:&error];
		expect(repository).notTo(beNil());
		expect(error).to(beNil());
		
		expect(repository.gitDirectoryURL).notTo(beNil());
		expect(@(repository.bare)).to(beTruthy());
	});
});

describe(@"+initializeEmptyRepositoryAtFileURL:options:error: git directory placement", ^{
	// Temp paths go through the /var -> /private/var symlink, and libgit2
	// reports resolved paths, so compare resolved paths on both sides.
	NSString *(^resolvedPath)(NSURL *) = ^(NSURL *URL) {
		return URL.URLByResolvingSymlinksInPath.path;
	};

	__block NSURL *baseURL;

	beforeEach(^{
		baseURL = QuickSpec.current.tempDirectoryFileURL;
	});

	it(@"should create <path>/.git when a working directory is given", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"separate-workdir"];
		NSURL *workdirURL = [baseURL URLByAppendingPathComponent:@"separate-workdir-checkout"];

		NSError *error = nil;
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:@{ GTRepositoryInitOptionsWorkingDirectoryPath: workdirURL.path } error:&error];
		expect(repo).notTo(beNil());
		expect(error).to(beNil());

		expect(resolvedPath(repo.gitDirectoryURL)).to(equal(resolvedPath([repoURL URLByAppendingPathComponent:@".git"])));
		expect(resolvedPath(repo.fileURL)).to(equal(resolvedPath(workdirURL)));
	});

	it(@"should use <path> itself as the git directory with GTRepositoryInitWithoutDotGit", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"no-dotgit"];
		NSURL *workdirURL = [baseURL URLByAppendingPathComponent:@"no-dotgit-checkout"];
		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitWithoutDotGit | GTRepositoryInitCreatingIntermediateDirectories),
			GTRepositoryInitOptionsWorkingDirectoryPath: workdirURL.path,
		};

		NSError *error = nil;
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).notTo(beNil());
		expect(error).to(beNil());

		expect(resolvedPath(repo.gitDirectoryURL)).to(equal(resolvedPath(repoURL)));
		expect(resolvedPath(repo.fileURL)).to(equal(resolvedPath(workdirURL)));
	});

	it(@"should fail with GTRepositoryInitWithoutDotGit but no working directory", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"no-dotgit-no-workdir"];
		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitWithoutDotGit | GTRepositoryInitCreatingIntermediateDirectories),
		};

		NSError *error = nil;
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).to(beNil());
		expect(error).notTo(beNil());
		expect(@([NSFileManager.defaultManager fileExistsAtPath:repoURL.path])).to(beFalsy());
	});

	it(@"should accept GTRepositoryInitWithoutDotGit for bare repositories", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"bare-no-dotgit"];
		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitBare | GTRepositoryInitWithoutDotGit | GTRepositoryInitCreatingIntermediateDirectories),
		};

		NSError *error = nil;
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).notTo(beNil());
		expect(error).to(beNil());
		expect(@(repo.bare)).to(beTruthy());
		expect(resolvedPath(repo.gitDirectoryURL)).to(equal(resolvedPath(repoURL)));
	});

	it(@"should not reinitialize <path>/.git when given a working directory and GTRepositoryInitWithoutReinitializing", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"existing"];

		NSError *error = nil;
		GTRepository *existing = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:nil error:&error];
		expect(existing).notTo(beNil());
		expect(error).to(beNil());

		NSURL *workdirURL = [baseURL URLByAppendingPathComponent:@"existing-checkout"];
		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitWithoutReinitializing | GTRepositoryInitCreatingIntermediateDirectories),
			GTRepositoryInitOptionsWorkingDirectoryPath: workdirURL.path,
		};
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).to(beNil());
		expect(error).notTo(beNil());

		// libgit2 2.0 alone would have treated <path> as the git directory,
		// found no repository there, and written a second repository's files
		// beside the existing .git.
		for (NSString *name in @[ @"HEAD", @"config", @"objects", @"refs" ]) {
			NSString *path = [repoURL URLByAppendingPathComponent:name].path;
			expect(@([NSFileManager.defaultManager fileExistsAtPath:path])).to(beFalsy());
		}
	});

	it(@"should reinitialize <path>/.git with its own working directory", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"plain"];

		NSError *error = nil;
		GTRepository *existing = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:nil error:&error];
		expect(existing).notTo(beNil());
		expect(error).to(beNil());

		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:@{ GTRepositoryInitOptionsWorkingDirectoryPath: repoURL.path } error:&error];
		expect(repo).notTo(beNil());
		expect(error).to(beNil());
		expect(resolvedPath(repo.gitDirectoryURL)).to(equal(resolvedPath([repoURL URLByAppendingPathComponent:@".git"])));
		expect(resolvedPath(repo.fileURL)).to(equal(resolvedPath(repoURL)));
	});

	it(@"should refuse to reinitialize <path>/.git with a different working directory", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"plain"];
		NSURL *configURL = [repoURL URLByAppendingPathComponent:@".git/config"];
		NSURL *elsewhereURL = [baseURL URLByAppendingPathComponent:@"elsewhere"];

		NSError *error = nil;
		GTRepository *existing = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:nil error:&error];
		expect(existing).notTo(beNil());
		expect(error).to(beNil());
		NSData *config = [NSData dataWithContentsOfURL:configURL];
		expect(config).notTo(beNil());

		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitCreatingIntermediateDirectories),
			GTRepositoryInitOptionsWorkingDirectoryPath: elsewhereURL.path,
		};
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).to(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_EEXISTS)));

		// libgit2 would have pointed core.worktree at the new directory
		// without giving it a .git link.
		expect([NSData dataWithContentsOfURL:configURL]).to(equal(config));
		expect(@([NSFileManager.defaultManager fileExistsAtPath:elsewhereURL.path])).to(beFalsy());
	});

	it(@"should resolve a relative working directory from <path>/.git", ^{
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"relative-workdir"];
		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitCreatingIntermediateDirectories),
			GTRepositoryInitOptionsWorkingDirectoryPath: @"../checkout",
		};

		NSError *error = nil;
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).notTo(beNil());
		expect(error).to(beNil());

		expect(resolvedPath(repo.gitDirectoryURL)).to(equal(resolvedPath([repoURL URLByAppendingPathComponent:@".git"])));
		expect(resolvedPath(repo.fileURL)).to(equal(resolvedPath([repoURL URLByAppendingPathComponent:@"checkout"])));
	});

	it(@"should reinitialize a repository whose relative working directory starts with ~", ^{
		// libgit2 roots only a path that starts with "/", so it resolves
		// "~wd" from the git directory, as it would "wd". Foundation's
		// -isAbsolutePath would call it absolute.
		NSURL *repoURL = [baseURL URLByAppendingPathComponent:@"tilde-workdir"];
		NSURL *workdirURL = [repoURL URLByAppendingPathComponent:@".git/~wd"];
		NSDictionary *options = @{
			GTRepositoryInitOptionsFlags: @(GTRepositoryInitCreatingIntermediateDirectories),
			GTRepositoryInitOptionsWorkingDirectoryPath: @"~wd",
		};

		NSError *error = nil;
		GTRepository *existing = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(existing).notTo(beNil());
		expect(error).to(beNil());
		expect(resolvedPath(existing.fileURL)).to(equal(resolvedPath(workdirURL)));

		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).notTo(beNil());
		expect(error).to(beNil());
		expect(resolvedPath(repo.gitDirectoryURL)).to(equal(resolvedPath([repoURL URLByAppendingPathComponent:@".git"])));
		expect(resolvedPath(repo.fileURL)).to(equal(resolvedPath(workdirURL)));
	});

	describe(@"when <path> already is a git directory", ^{
		// The layout `git init --separate-git-dir`, GTRepositoryInitWithoutDotGit
		// and libgit2 2.0 without the 1.9 rules all create: the metadata at
		// <path> itself, and a working directory elsewhere whose .git file
		// points back at it.
		__block NSURL *repoURL;
		__block NSURL *workdirURL;
		__block NSString *gitlink;
		__block NSData *config;
		__block NSData *head;
		__block GTCommit *commit;

		NSString *(^readGitlink)(void) = ^{
			return [NSString stringWithContentsOfURL:[workdirURL URLByAppendingPathComponent:@".git"] encoding:NSUTF8StringEncoding error:NULL];
		};
		BOOL (^hasNestedRepository)(void) = ^{
			return [NSFileManager.defaultManager fileExistsAtPath:[repoURL URLByAppendingPathComponent:@".git"].path];
		};
		NSData *(^readMetadata)(NSString *) = ^(NSString *name) {
			return [NSData dataWithContentsOfURL:[repoURL URLByAppendingPathComponent:name]];
		};
		// What a refused reinitialization must leave as it was.
		void (^expectUnchanged)(void) = ^{
			expect(readMetadata(@"config")).to(equal(config));
			expect(readMetadata(@"HEAD")).to(equal(head));
			expect(readGitlink()).to(equal(gitlink));
		};

		beforeEach(^{
			repoURL = [baseURL URLByAppendingPathComponent:@"meta"];
			workdirURL = [baseURL URLByAppendingPathComponent:@"meta-checkout"];
			// The commit below goes to refs/heads/master, so don't leave HEAD
			// to init.defaultBranch.
			NSDictionary *options = @{
				GTRepositoryInitOptionsFlags: @(GTRepositoryInitWithoutDotGit | GTRepositoryInitCreatingIntermediateDirectories),
				GTRepositoryInitOptionsWorkingDirectoryPath: workdirURL.path,
				GTRepositoryInitOptionsInitialHEAD: @"refs/heads/master",
			};

			NSError *error = nil;
			GTRepository *existing = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
			expect(existing).notTo(beNil());
			expect(error).to(beNil());

			GTTreeBuilder *builder = [[GTTreeBuilder alloc] initWithTree:nil repository:existing error:&error];
			GTTree *tree = [builder writeTree:&error];
			expect(tree).notTo(beNil());
			commit = [existing createCommitWithTree:tree message:@"Initial commit" parents:nil updatingReferenceNamed:@"refs/heads/master" error:&error];
			expect(commit).notTo(beNil());

			gitlink = readGitlink();
			expect(gitlink).notTo(beNil());
			config = readMetadata(@"config");
			expect(config).notTo(beNil());
			head = readMetadata(@"HEAD");
			expect(head).notTo(beNil());
		});

		it(@"should refuse to reinitialize it with GTRepositoryInitWithoutReinitializing", ^{
			NSDictionary *options = @{
				GTRepositoryInitOptionsFlags: @(GTRepositoryInitWithoutReinitializing | GTRepositoryInitCreatingIntermediateDirectories),
				GTRepositoryInitOptionsWorkingDirectoryPath: workdirURL.path,
			};

			NSError *error = nil;
			GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
			expect(repo).to(beNil());
			expect(error.domain).to(equal(GTGitErrorDomain));
			expect(@(error.code)).to(equal(@(GIT_EEXISTS)));

			// Appending .git to <path> would have created a second, empty
			// repository inside it and pointed the working directory there.
			expect(@(hasNestedRepository())).to(beFalsy());
			expect(readGitlink()).to(equal(gitlink));
		});

		it(@"should refuse to reinitialize it with a different working directory", ^{
			NSURL *otherWorkdirURL = [baseURL URLByAppendingPathComponent:@"other-checkout"];
			NSDictionary *options = @{
				GTRepositoryInitOptionsFlags: @(GTRepositoryInitCreatingIntermediateDirectories),
				GTRepositoryInitOptionsWorkingDirectoryPath: otherWorkdirURL.path,
			};

			NSError *error = nil;
			GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
			expect(repo).to(beNil());
			expect(error.domain).to(equal(GTGitErrorDomain));
			expect(@(error.code)).to(equal(@(GIT_EEXISTS)));

			// libgit2 would have pointed core.worktree at the new directory
			// without giving it a .git link, and meta-checkout/.git would then
			// have led git to the new directory.
			expectUnchanged();
			expect(@([NSFileManager.defaultManager fileExistsAtPath:otherWorkdirURL.path])).to(beFalsy());
		});

		it(@"should refuse to reinitialize it when <path>/.git is a repository too", ^{
			// The layout the libgit2 1.9 rules left behind: a second, empty
			// repository inside the first.
			NSURL *nestedURL = [repoURL URLByAppendingPathComponent:@".git"];
			NSError *error = nil;
			GTRepository *nested = [GTRepository initializeEmptyRepositoryAtFileURL:nestedURL options:@{ GTRepositoryInitOptionsFlags: @(GTRepositoryInitBare) } error:&error];
			expect(nested).notTo(beNil());
			expect(error).to(beNil());
			NSData *nestedConfig = [NSData dataWithContentsOfURL:[nestedURL URLByAppendingPathComponent:@"config"]];
			expect(nestedConfig).notTo(beNil());

			NSDictionary *options = @{
				GTRepositoryInitOptionsFlags: @(GTRepositoryInitCreatingIntermediateDirectories),
				GTRepositoryInitOptionsWorkingDirectoryPath: workdirURL.path,
			};
			GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
			expect(repo).to(beNil());
			expect(error.domain).to(equal(GTGitErrorDomain));
			expect(@(error.code)).to(equal(@(GIT_EAMBIGUOUS)));

			// libgit2 would have rewritten <path>'s config and then returned
			// the empty repository at <path>/.git.
			expectUnchanged();
			expect([NSData dataWithContentsOfURL:[nestedURL URLByAppendingPathComponent:@"config"]]).to(equal(nestedConfig));
		});

		it(@"should reinitialize it in place", ^{
			NSDictionary *options = @{
				GTRepositoryInitOptionsFlags: @(GTRepositoryInitCreatingIntermediateDirectories),
				GTRepositoryInitOptionsWorkingDirectoryPath: workdirURL.path,
			};

			NSError *error = nil;
			GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
			expect(repo).notTo(beNil());
			expect(error).to(beNil());

			expect(resolvedPath(repo.gitDirectoryURL)).to(equal(resolvedPath(repoURL)));
			expect(resolvedPath(repo.fileURL)).to(equal(resolvedPath(workdirURL)));
			expect(@(hasNestedRepository())).to(beFalsy());

			GTReference *head = [repo headReferenceWithError:&error];
			expect(head).notTo(beNil());
			expect(head.targetOID).to(equal(commit.OID));
		});
	});
});

describe(@"SHA-256 repositories", ^{
	// libgit2 2.0 can create and open these, but ObjectiveGit still assumes
	// SHA-1 object IDs, so it refuses them as libgit2 1.9 did.
	__block NSURL *repoURL;

	beforeEach(^{
		repoURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"sha256-repo"];

		// Call libgit2 outside expect(): it evaluates its argument in a block,
		// which would capture a copy of `options` and `repository`.
		git_repository_init_options options;
		int gitError = git_repository_init_options_init(&options, GIT_REPOSITORY_INIT_OPTIONS_VERSION);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		options.flags = GIT_REPOSITORY_INIT_MKPATH;
		options.oid_type = GIT_OID_SHA256;

		git_repository *repository = NULL;
		gitError = git_repository_init_ext(&repository, repoURL.path.fileSystemRepresentation, &options);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_oid_t oidType = git_repository_oid_type(repository);
		expect(@(oidType)).to(equal(@(GIT_OID_SHA256)));

		// One commit with file.txt and dir/nested.txt, so that a clone has
		// a file and a folder to check out.
		const char *contents = "SHA-256\n";
		git_oid blobOID;
		gitError = git_blob_create_from_buffer(&blobOID, repository, contents, strlen(contents));
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_treebuilder *nestedBuilder = NULL;
		gitError = git_treebuilder_new(&nestedBuilder, repository, NULL);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		gitError = git_treebuilder_insert(NULL, nestedBuilder, "nested.txt", &blobOID, GIT_FILEMODE_BLOB);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_oid nestedTreeOID;
		gitError = git_treebuilder_write(&nestedTreeOID, nestedBuilder);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_treebuilder_free(nestedBuilder);
		git_treebuilder *builder = NULL;
		gitError = git_treebuilder_new(&builder, repository, NULL);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		gitError = git_treebuilder_insert(NULL, builder, "file.txt", &blobOID, GIT_FILEMODE_BLOB);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		gitError = git_treebuilder_insert(NULL, builder, "dir", &nestedTreeOID, GIT_FILEMODE_TREE);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_oid treeOID;
		gitError = git_treebuilder_write(&treeOID, builder);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_treebuilder_free(builder);
		git_tree *tree = NULL;
		gitError = git_tree_lookup(&tree, repository, &treeOID);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_signature *signature = NULL;
		gitError = git_signature_new(&signature, "ObjectiveGit", "objective-git@example.invalid", 1700000000, 0);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_oid commitOID;
		gitError = git_commit_create_v(&commitOID, repository, "HEAD", signature, signature, NULL, "Initial commit", tree, 0);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_signature_free(signature);
		git_tree_free(tree);

		git_repository_free(repository);
	});

	it(@"should be refused by +repositoryWithURL:error:", ^{
		NSError *error = nil;
		GTRepository *repo = [GTRepository repositoryWithURL:repoURL error:&error];
		expect(repo).to(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));
	});

	it(@"should be refused by -initWithURL:flags:ceilingDirs:error:", ^{
		NSError *error = nil;
		GTRepository *repo = [[GTRepository alloc] initWithURL:repoURL flags:0 ceilingDirs:nil error:&error];
		expect(repo).to(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));
	});

	it(@"should be refused by -initWithGitRepository:", ^{
		git_repository *repository = NULL;
		int gitError = git_repository_open(&repository, repoURL.path.fileSystemRepresentation);
		expect(@(gitError)).to(equal(@(GIT_OK)));

		// -initWithGitRepository: owns the repository, and frees it on refusal.
		GTRepository *repo = [[GTRepository alloc] initWithGitRepository:repository];
		expect(repo).to(beNil());
	});

	it(@"should be refused by +initializeEmptyRepositoryAtFileURL:options:error: without changing it", ^{
		NSURL *gitDirectoryURL = [repoURL URLByAppendingPathComponent:@".git"];

		// A setting libgit2 would rewrite while reinitializing.
		git_repository *repository = NULL;
		int gitError = git_repository_open(&repository, repoURL.path.fileSystemRepresentation);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_config *config = NULL;
		gitError = git_repository_config(&config, repository);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		gitError = git_config_set_bool(config, "core.logallrefupdates", 0);
		expect(@(gitError)).to(equal(@(GIT_OK)));
		git_config_free(config);
		git_repository_free(repository);

		NSData *configData = [NSData dataWithContentsOfURL:[gitDirectoryURL URLByAppendingPathComponent:@"config"]];
		NSData *headData = [NSData dataWithContentsOfURL:[gitDirectoryURL URLByAppendingPathComponent:@"HEAD"]];
		expect(configData).notTo(beNil());
		expect(headData).notTo(beNil());

		NSDictionary *options = @{
			GTRepositoryInitOptionsWorkingDirectoryPath: repoURL.path,
			GTRepositoryInitOptionsInitialHEAD: @"refs/heads/other",
		};
		NSError *error = nil;
		GTRepository *repo = [GTRepository initializeEmptyRepositoryAtFileURL:repoURL options:options error:&error];
		expect(repo).to(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));

		// Refused before libgit2 rewrote the config and pointed HEAD at
		// refs/heads/other.
		expect([NSData dataWithContentsOfURL:[gitDirectoryURL URLByAppendingPathComponent:@"config"]]).to(equal(configData));
		expect([NSData dataWithContentsOfURL:[gitDirectoryURL URLByAppendingPathComponent:@"HEAD"]]).to(equal(headData));
	});

	it(@"should be refused by +cloneFromURL:toWorkingDirectory:options:error:transferProgressBlock:, leaving a missing destination and its parents absent", ^{
		NSURL *parentURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"missing-parent"];
		NSURL *destinationURL = [parentURL URLByAppendingPathComponent:@"sha256-clone"];

		NSError *error = nil;
		GTRepository *repo = [GTRepository cloneFromURL:repoURL toWorkingDirectory:destinationURL options:nil error:&error transferProgressBlock:nil];
		expect(repo).to(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));

		expect(@([NSFileManager.defaultManager fileExistsAtPath:parentURL.path])).to(beFalsy());
		expect(error.localizedDescription).to(contain(destinationURL.path));
	});

	it(@"should be refused by +cloneFromURL:toWorkingDirectory:options:error:transferProgressBlock:, leaving an existing destination ready for retry with index updates disabled", ^{
		NSURL *destinationURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"sha256-clone-existing"];
		NSError *error = nil;
		BOOL created = [NSFileManager.defaultManager createDirectoryAtURL:destinationURL withIntermediateDirectories:YES attributes:nil error:&error];
		expect(@(created)).to(beTruthy());

		__block BOOL checkoutCalled = NO;
		GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe | GTCheckoutStrategyDontUpdateIndex progressBlock:^(NSString *path, NSUInteger completedSteps, NSUInteger totalSteps) {
			checkoutCalled = YES;
		}];
		GTRepository *repo = [GTRepository cloneFromURL:repoURL toWorkingDirectory:destinationURL options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkout } error:&error transferProgressBlock:nil];
		expect(@(checkoutCalled)).to(beFalsy());
		expect(repo).to(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));

		// Outside expect(), whose block would get its own copy of isDirectory.
		BOOL isDirectory = NO;
		BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:destinationURL.path isDirectory:&isDirectory];
		expect(@(exists)).to(beTruthy());
		expect(@(isDirectory)).to(beTruthy());
		expect([NSFileManager.defaultManager contentsOfDirectoryAtPath:destinationURL.path error:NULL]).to(beEmpty());

		// A leftover checkout would make libgit2 refuse this with "exists and
		// is not an empty directory".
		error = nil;
		GTRepository *retry = [GTRepository cloneFromURL:QuickSpec.current.bareFixtureRepository.gitDirectoryURL toWorkingDirectory:destinationURL options:nil error:&error transferProgressBlock:nil];
		expect(retry).notTo(beNil());
		expect(error).to(beNil());
	});

	it(@"should preserve files added to bare and non-bare destinations during a refused transfer", ^{
		for (NSNumber *bare in @[ @NO, @YES ]) {
			NSString *name = bare.boolValue ? @"sha256-shared-bare" : @"sha256-shared-worktree";
			NSURL *destinationURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:name];
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSArray<NSString *> *names = @[ @"FETCH_HEAD", @"file.txt", @"index" ];
			NSData *contents = [@"caller data" dataUsingEncoding:NSUTF8StringEncoding];

			__block BOOL transferCalled = NO;
			__block BOOL checkoutCalled = NO;
			GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe progressBlock:^(NSString *path, NSUInteger completedSteps, NSUInteger totalSteps) {
				checkoutCalled = YES;
			}];
			NSDictionary *options = @{
				GTRepositoryCloneOptionsBare: bare,
				GTRepositoryCloneOptionsCloneLocal: @YES,
				GTRepositoryCloneOptionsCheckoutOptions: checkout,
			};
			NSError *error = nil;
			GTRepository *repo = [GTRepository cloneFromURL:repoURL toWorkingDirectory:destinationURL options:options error:&error transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
				if (transferCalled) return;
				transferCalled = YES;
				[fileManager createDirectoryAtURL:destinationURL withIntermediateDirectories:NO attributes:nil error:NULL];
				for (NSString *entry in names) {
					[contents writeToURL:[destinationURL URLByAppendingPathComponent:entry] options:0 error:NULL];
				}
			}];
			expect(repo).to(beNil());
			expect(error.domain).to(equal(GTGitErrorDomain));
			expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));
			expect(@(transferCalled)).to(beTruthy());
			expect(@(checkoutCalled)).to(beFalsy());
			NSArray<NSString *> *remaining = [[fileManager contentsOfDirectoryAtPath:destinationURL.path error:NULL] sortedArrayUsingSelector:@selector(compare:)];
			expect(remaining).to(equal(names));
			for (NSString *entry in names) {
				expect([NSData dataWithContentsOfURL:[destinationURL URLByAppendingPathComponent:entry]]).to(equal(contents));
			}
		}
	});

	it(@"should be refused by +cloneFromURL:toWorkingDirectory:options:error:transferProgressBlock:, preserving an existing empty bare destination", ^{
		NSURL *destinationURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"sha256-clone-bare"];
		NSFileManager *fileManager = NSFileManager.defaultManager;
		NSError *error = nil;
		BOOL created = [fileManager createDirectoryAtURL:destinationURL withIntermediateDirectories:YES attributes:nil error:&error];
		expect(@(created)).to(beTruthy());

		GTRepository *repo = [GTRepository cloneFromURL:repoURL toWorkingDirectory:destinationURL options:@{ GTRepositoryCloneOptionsBare: @YES } error:&error transferProgressBlock:nil];
		expect(repo).to(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));

		// Outside expect(), whose block would get its own copy of isDirectory.
		BOOL isDirectory = NO;
		BOOL exists = [fileManager fileExistsAtPath:destinationURL.path isDirectory:&isDirectory];
		expect(@(exists)).to(beTruthy());
		expect(@(isDirectory)).to(beTruthy());
		expect([fileManager contentsOfDirectoryAtPath:destinationURL.path error:NULL]).to(beEmpty());
	});
});

describe(@"+repositoryWithURL:error:", ^{
	it(@"should fail to initialize non-existent repos", ^{
		NSError *error = nil;
		GTRepository *badRepo = [GTRepository repositoryWithURL:[NSURL fileURLWithPath:@"fake/1235"] error:&error];
		expect(badRepo).to(beNil());
		expect(error).notTo(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
		expect(@(error.code)).to(equal(@(GIT_ENOTFOUND)));
	});
});

describe(@"+cloneFromURL:toWorkingDirectory:options:error:transferProgressBlock:checkoutProgressBlock:", ^{
	__block BOOL transferProgressCalled = NO;
	__block BOOL checkoutProgressCalled = NO;
	__block void (^transferProgressBlock)(const git_indexer_progress *, BOOL *);
	__block void (^checkoutProgressBlock)(NSString *, NSUInteger, NSUInteger);
	__block NSURL *originURL;
	__block NSURL *workdirURL;

	// TODO: Make real remote tests using a repo somewhere

	beforeEach(^{
		transferProgressCalled = NO;
		checkoutProgressCalled = NO;
		transferProgressBlock = ^(const git_indexer_progress *progress, BOOL *stop) {
            transferProgressCalled = YES;
        };
		checkoutProgressBlock = ^(NSString *path, NSUInteger completedSteps, NSUInteger totalSteps) {
            checkoutProgressCalled = YES;
        };

		workdirURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"temp-repo"];
	});

	describe(@"with local repositories", ^{
		beforeEach(^{
			originURL = QuickSpec.current.bareFixtureRepository.gitDirectoryURL;
		});

		it(@"should handle normal clones", ^{
			NSError *error = nil;
			GTCheckoutOptions *checkoutOptions = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe];
			checkoutOptions.progressBlock = checkoutProgressBlock;

			NSDictionary *cloneOptions = @{
										   GTRepositoryCloneOptionsCloneLocal: @YES,
										   GTRepositoryCloneOptionsCheckoutOptions: checkoutOptions,
										   };
			repository = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:cloneOptions error:&error transferProgressBlock:transferProgressBlock];
			expect(repository).notTo(beNil());
			expect(error).to(beNil());
			expect(@(transferProgressCalled)).to(beTruthy());
			expect(@(checkoutProgressCalled)).to(beTruthy());

			expect(@(repository.isBare)).to(beFalsy());

			GTReference *head = [repository headReferenceWithError:&error];
			expect(head).notTo(beNil());
			expect(error).to(beNil());
			expect(head.targetOID.SHA).to(equal(@"36060c58702ed4c2a40832c51758d5344201d89a"));
			expect(@(head.referenceType)).to(equal(@(GTReferenceTypeDirect)));
		});

		it(@"should publish into an existing empty directory without replacing it", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSError *error = nil;
			BOOL created = [fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:@{ NSFilePosixPermissions: @0750 } error:&error];
			expect(@(created)).to(beTruthy());
			NSNumber *inode = [fileManager attributesOfItemAtPath:workdirURL.path error:NULL][NSFileSystemFileNumber];
			const char *attribute = "org.objectivegit.test";
			const char value[] = "destination metadata";
			int setAttribute = setxattr(workdirURL.fileSystemRepresentation, attribute, value, sizeof(value), 0, 0);
			expect(@(setAttribute)).to(equal(@0));

			// Until the checkout is done, the destination holds only the
			// hidden folder the clone is built in.
			__block NSArray<NSString *> *duringCheckout = nil;
			GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe progressBlock:^(NSString *path, NSUInteger completedSteps, NSUInteger totalSteps) {
				if (duringCheckout == nil) duringCheckout = [fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL];
			}];
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkout } error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			expect(@(duringCheckout.count)).to(equal(@1));
			expect(duringCheckout.firstObject).to(beginWith(@".gtclone-"));
			NSArray<NSString *> *contents = [[fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL] sortedArrayUsingSelector:@selector(compare:)];
			expect(contents).to(equal(@[ @".git", @"README", @"new.txt", @"subdir" ]));
			expect([fileManager attributesOfItemAtPath:workdirURL.path error:NULL][NSFileSystemFileNumber]).to(equal(inode));
			expect(clone.fileURL.URLByResolvingSymlinksInPath.path).to(equal(workdirURL.URLByResolvingSymlinksInPath.path));
			expect(clone.gitDirectoryURL.URLByResolvingSymlinksInPath.path).to(equal([workdirURL URLByAppendingPathComponent:@".git"].URLByResolvingSymlinksInPath.path));
			NSDictionary *metadata = [fileManager attributesOfItemAtPath:workdirURL.path error:NULL];
			expect(metadata[NSFilePosixPermissions]).to(equal(@0750));
			char actual[sizeof(value)] = { 0 };
			ssize_t attributeLength = getxattr(workdirURL.fileSystemRepresentation, attribute, actual, sizeof(actual), 0, 0);
			expect(@(attributeLength)).to(equal(@(sizeof(value))));
			NSData *actualValue = [NSData dataWithBytes:actual length:sizeof(actual)];
			NSData *expectedValue = [NSData dataWithBytes:value length:sizeof(value)];
			expect(actualValue).to(equal(expectedValue));
		});

		it(@"should keep an explicitly nested checkout target within the published clone", ^{
			NSURL *parent = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"new-parent"];
			NSURL *destination = [parent URLByAppendingPathComponent:@"clone"];
			__attribute__((objc_precise_lifetime)) NSString *checkoutPath = [destination URLByAppendingPathComponent:@"checkout"].path;
			GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe];
			checkout.git_checkoutOptions->target_directory = checkoutPath.fileSystemRepresentation;
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destination options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkout } error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			NSArray<NSString *> *contents = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:destination.path error:NULL] sortedArrayUsingSelector:@selector(compare:)];
			expect(contents).to(equal(@[ @".git", @"checkout" ]));
			expect([NSFileManager.defaultManager contentsOfDirectoryAtPath:checkoutPath error:NULL]).notTo(beEmpty());
		});

		it(@"should publish without a checkout when checkout is disabled", ^{
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:@{ GTRepositoryCloneOptionsPerformCheckout: @NO } error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			expect([NSFileManager.defaultManager contentsOfDirectoryAtPath:workdirURL.path error:NULL]).to(equal(@[ @".git" ]));
		});

		it(@"should keep files that appear in the destination during transfer", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSError *error = nil;
			BOOL created = [fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:&error];
			expect(@(created)).to(beTruthy());
			// Such as the .DS_Store Finder writes into a folder it shows.
			NSURL *callerURL = [workdirURL URLByAppendingPathComponent:@".DS_Store"];
			NSData *contents = [@"caller data" dataUsingEncoding:NSUTF8StringEncoding];

			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:@{ GTRepositoryCloneOptionsCloneLocal: @YES } error:&error transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
				[contents writeToURL:callerURL options:0 error:NULL];
			}];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			NSArray<NSString *> *entries = [[fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL] sortedArrayUsingSelector:@selector(compare:)];
			expect(entries).to(equal(@[ @".DS_Store", @".git", @"README", @"new.txt", @"subdir" ]));
			expect([NSData dataWithContentsOfURL:callerURL]).to(equal(contents));
		});

		it(@"should preflight collisions in an existing destination", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			expect(@([fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			NSURL *callerURL = [workdirURL URLByAppendingPathComponent:@"README"];
			NSData *contents = [@"caller data" dataUsingEncoding:NSUTF8StringEncoding];

			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:@{ GTRepositoryCloneOptionsCloneLocal: @YES } error:&error transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
				[contents writeToURL:callerURL options:0 error:NULL];
			}];
			expect(clone).to(beNil());
			expect(error.domain).to(equal(GTGitErrorDomain));
			expect(@(error.code)).to(equal(@(GIT_EEXISTS)));
			expect([fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL]).to(equal(@[ @"README" ]));
			expect([NSData dataWithContentsOfURL:callerURL]).to(equal(contents));
		});

		it(@"should publish a new destination in one exclusive rename", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			__block BOOL absentDuringTransfer = YES;
			__block NSUInteger moves = 0;
			NSError *error = nil;
			GTRepository *clone = [GTRepository gt_cloneFromURL:originURL toWorkingDirectory:workdirURL
				options:@{ GTRepositoryCloneOptionsCloneLocal: @YES } error:&error
				transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
					absentDuringTransfer &= ![fileManager fileExistsAtPath:workdirURL.path];
				} renameEntry:^int(int source, const char *name, int destination, const char *newName) {
					moves++;
					expect(@(source)).to(equal(@(destination)));
					expect(@(newName)).to(equal(workdirURL.lastPathComponent));
					expect(@([fileManager fileExistsAtPath:workdirURL.path])).to(beFalsy());
					return renameatx_np(source, name, destination, newName, RENAME_EXCL);
				}];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			expect(@(absentDuringTransfer)).to(beTruthy());
			expect(@(moves)).to(equal(@1));
			NSArray<NSString *> *entries = [[fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL] sortedArrayUsingSelector:@selector(compare:)];
			expect(entries).to(equal(@[ @".git", @"README", @"new.txt", @"subdir" ]));
		});

		it(@"should preserve a new destination claimed during transfer", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *callerURL = [workdirURL URLByAppendingPathComponent:@"notes"];
			NSData *data = [@"caller data" dataUsingEncoding:NSUTF8StringEncoding];
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL
				options:@{ GTRepositoryCloneOptionsCloneLocal: @YES } error:&error
				transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
					[fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL];
					[data writeToURL:callerURL atomically:YES];
				}];
			expect(clone).to(beNil());
			expect(@(error.code)).to(equal(@(GIT_EEXISTS)));
			expect([fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL]).to(equal(@[@"notes"]));
			expect([NSData dataWithContentsOfURL:callerURL]).to(equal(data));
		});

		it(@"should preserve exposed entries when a later publication fails", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			expect(@([fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			NSURL *notes = [workdirURL URLByAppendingPathComponent:@"subdir/notes"];
			NSData *data = [@"caller data" dataUsingEncoding:NSUTF8StringEncoding];
			__block BOOL wroteNotes = NO;
			NSError *error = nil;
			GTRepository *clone = [GTRepository gt_cloneFromURL:originURL toWorkingDirectory:workdirURL options:nil error:&error
				transferProgressBlock:nil renameEntry:^int(int source, const char *name, int destination, const char *newName) {
					if (strcmp(newName, ".git") == 0) {
						errno = EEXIST;
						return -1;
					}
					int status = renameatx_np(source, name, destination, newName, RENAME_EXCL);
					if (status == 0 && strcmp(newName, "subdir") == 0) wroteNotes = [data writeToURL:notes atomically:YES];
					return status;
				}];
			expect(clone).to(beNil());
			expect(@(error.code)).to(equal(@(GIT_EEXISTS)));
			expect(error.localizedFailureReason).to(contain(@"Partially published"));
			expect(@(wroteNotes)).to(beTruthy());
			expect([NSData dataWithContentsOfURL:notes]).to(equal(data));
		});

		it(@"should fail safely when the volume cannot rename exclusively", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			for (NSNumber *existing in @[ @NO, @YES ]) {
				NSURL *target = [workdirURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:existing.boolValue ? @"existing" : @"missing"];
				if (existing.boolValue) expect(@([fileManager createDirectoryAtURL:target withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
				NSError *error = nil;
				GTRepository *clone = [GTRepository gt_cloneFromURL:originURL toWorkingDirectory:target options:nil error:&error
					transferProgressBlock:nil renameEntry:^int(int source, const char *name, int destination, const char *newName) {
						errno = ENOTSUP;
						return -1;
					}];
				expect(clone).to(beNil());
				expect(@(error.code)).to(equal(@(GIT_ENOTSUPPORTED)));
				expect(error.localizedFailureReason).to(contain(@"exclusive rename"));
				expect(@([fileManager fileExistsAtPath:target.path])).to(equal(existing));
				if (existing.boolValue) expect([fileManager contentsOfDirectoryAtPath:target.path error:NULL]).to(beEmpty());
			}
		});

		it(@"should publish an ordinary tracked ._ file", ^{
			NSError *error = nil;
			NSURL *sourceURL = [workdirURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"source"];
			GTRepository *source = [GTRepository cloneFromURL:originURL toWorkingDirectory:sourceURL options:nil error:&error transferProgressBlock:nil];
			expect(source).notTo(beNil());
			if (source == nil) return;
			NSURL *sidecar = [sourceURL URLByAppendingPathComponent:@"._README"];
			NSData *data = [@"ordinary tracked file" dataUsingEncoding:NSUTF8StringEncoding];
			expect(@([data writeToURL:sidecar atomically:YES])).to(beTruthy());
			GTIndex *index = [source indexWithError:&error];
			BOOL added = [index addFile:@"._README" error:&error];
			expect(@(added)).to(beTruthy());
			GTTree *tree = [index writeTree:&error];
			GTCommit *parent = (GTCommit *)[source lookUpObjectByOID:[source headReferenceWithError:&error].targetOID error:&error];
			expect(parent).notTo(beNil());
			expect(tree).notTo(beNil());
			if (parent == nil || tree == nil) return;
			NSString *branch = @"refs/heads/with-companion";
			GTSignature *signature = [[GTSignature alloc] initWithName:@"ObjectiveGit Tests" email:@"test@example.com" time:nil];
			GTCommit *commit = [source createCommitWithTree:tree message:@"Track a dot-underscore file" author:signature committer:signature
				parents:@[parent] updatingReferenceNamed:branch error:&error];
			expect(commit).notTo(beNil());
			expect(@(git_repository_set_head(source.git_repository, branch.UTF8String))).to(equal(@0));

			expect(@([NSFileManager.defaultManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			GTRepository *clone = [GTRepository cloneFromURL:sourceURL toWorkingDirectory:workdirURL options:nil error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			expect([NSData dataWithContentsOfURL:[workdirURL URLByAppendingPathComponent:@"._README"]]).to(equal(data));
		});

		it(@"should refuse unexpected bare metadata and preserve the caller's file", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			expect(@([fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			NSURL *metadata = [workdirURL URLByAppendingPathComponent:@"commondir"];
			NSData *data = [@".\n" dataUsingEncoding:NSUTF8StringEncoding];
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL
				options:@{ GTRepositoryCloneOptionsBare: @YES, GTRepositoryCloneOptionsCloneLocal: @YES } error:&error
				transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
					[data writeToURL:metadata atomically:YES];
				}];
			expect(clone).to(beNil());
			expect(@(error.code)).to(equal(@(GIT_EEXISTS)));
			expect([fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL]).to(equal(@[@"commondir"]));
			expect([NSData dataWithContentsOfURL:metadata]).to(equal(data));
		});

		it(@"should return the published bare repository with its refs and origin", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			expect(@([fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			NSError *error = nil;
			GTRepository *source = [GTRepository repositoryWithURL:originURL error:&error];
			GTOID *head = [source headReferenceWithError:&error].targetOID;
			expect(head).notTo(beNil());
			if (head == nil) return;
			NSString *name = @"refs/heads/verification";
			git_reference *reference = NULL;
			int status = git_reference_create(&reference, source.git_repository, name.UTF8String, head.git_oid, 0, NULL);
			expect(@(status)).to(equal(@0));
			git_reference_free(reference);
			expect(@(git_repository_set_head(source.git_repository, name.UTF8String))).to(equal(@0));
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL
				options:@{ GTRepositoryCloneOptionsBare: @YES } error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			if (clone == nil) return;
			expect(@(clone.isBare)).to(beTruthy());
			expect(clone.gitDirectoryURL.URLByResolvingSymlinksInPath.path).to(equal(workdirURL.URLByResolvingSymlinksInPath.path));
			expect([clone headReferenceWithError:NULL].targetOID.SHA).to(equal(@"36060c58702ed4c2a40832c51758d5344201d89a"));
			expect([GTRemote remoteWithName:@"origin" inRepository:clone error:NULL].URLString).to(equal(originURL.path));
			expect([clone referenceNamesWithError:NULL]).to(contain(name));
		});

		it(@"should accept a working directory URL without a scheme", ^{
			NSURL *schemeless = [NSURL URLWithString:workdirURL.path];
			expect(@(schemeless.isFileURL)).to(beFalsy());
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:schemeless options:nil error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			expect(clone.fileURL.URLByResolvingSymlinksInPath.path).to(equal(workdirURL.URLByResolvingSymlinksInPath.path));
		});

		it(@"should return an argument error for scheme-less tilde URLs", ^{
			for (NSString *path in @[ @"~", @"~/Checkout", @"~someone/Checkout" ]) {
				NSError *error = nil;
				GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:[NSURL URLWithString:path]
					options:nil error:&error transferProgressBlock:nil];
				expect(clone).to(beNil());
				expect(error.domain).to(equal(GTGitErrorDomain));
				expect(@(error.code)).to(equal(@(GIT_ERROR)));
				NSError *cause = error.userInfo[NSUnderlyingErrorKey];
				expect(@(cause.code)).to(equal(@(EINVAL)));
			}
		});

		it(@"should create missing parents without world write, as libgit2 does", ^{
			NSURL *parentURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"open-parent"];
			NSURL *destinationURL = [parentURL URLByAppendingPathComponent:@"clone"];
			mode_t previous = umask(0);
			NSError *error = nil;
			GTRepository *clone;
			@try {
				clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destinationURL options:nil error:&error transferProgressBlock:nil];
			} @finally {
				umask(previous);
			}
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			NSFileManager *fileManager = NSFileManager.defaultManager;
			expect([fileManager attributesOfItemAtPath:parentURL.path error:NULL][NSFilePosixPermissions]).to(equal(@0775));
			expect([fileManager attributesOfItemAtPath:destinationURL.path error:NULL][NSFilePosixPermissions]).to(equal(@0777));
		});

		it(@"should clone into a folder whose parent can't be listed", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *parentURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"search-only"];
			NSURL *existingURL = [parentURL URLByAppendingPathComponent:@"existing"];
			NSURL *missingURL = [parentURL URLByAppendingPathComponent:@"missing"];
			NSError *error = nil;
			BOOL created = [fileManager createDirectoryAtURL:existingURL withIntermediateDirectories:YES attributes:nil error:&error];
			expect(@(created)).to(beTruthy());
			// Search and write, but not read.
			chmod(parentURL.fileSystemRepresentation, 0300);

			GTRepository *intoExisting = [GTRepository cloneFromURL:originURL toWorkingDirectory:existingURL options:nil error:&error transferProgressBlock:nil];
			NSError *existingError = error;
			error = nil;
			GTRepository *intoMissing = [GTRepository cloneFromURL:originURL toWorkingDirectory:missingURL options:nil error:&error transferProgressBlock:nil];
			NSError *missingError = error;
			chmod(parentURL.fileSystemRepresentation, 0700);

			expect(intoExisting).notTo(beNil());
			expect(existingError).to(beNil());
			expect(intoMissing).notTo(beNil());
			expect(missingError).to(beNil());
		});

		it(@"should keep a checkout target spelled in another case within the clone", ^{
			NSNumber *caseSensitive = nil;
			[QuickSpec.current.tempDirectoryFileURL getResourceValue:&caseSensitive forKey:NSURLVolumeSupportsCaseSensitiveNamesKey error:NULL];
			if (caseSensitive.boolValue) return;

			NSURL *destination = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"Clone"];
			__attribute__((objc_precise_lifetime)) NSString *checkoutPath = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"clone/checkout"].path;
			GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe];
			checkout.git_checkoutOptions->target_directory = checkoutPath.fileSystemRepresentation;
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destination options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkout } error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			NSArray<NSString *> *contents = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:destination.path error:NULL] sortedArrayUsingSelector:@selector(compare:)];
			expect(contents).to(equal(@[ @".git", @"checkout" ]));
		});

		it(@"should inherit recursive and single-generation ACLs like direct children", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *root = workdirURL.URLByDeletingLastPathComponent;
			for (NSNumber *limit in @[ @NO, @YES ]) {
				NSURL *destination = [root URLByAppendingPathComponent:limit.boolValue ? @"limited" : @"recursive"];
				NSURL *control = [root URLByAppendingPathComponent:limit.boolValue ? @"control-limited" : @"control-recursive"];
				expect(@([fileManager createDirectoryAtURL:destination withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
				expect(@([fileManager createDirectoryAtURL:control withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
				NSString *rule = [NSString stringWithFormat:@"!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow,file_inherit,directory_inherit%@:read\n", limit.boolValue ? @",limit_inherit" : @""];
				acl_t acl = acl_from_text(rule.UTF8String);
				expect(@(acl != NULL)).to(beTruthy());
				if (acl == NULL) return;
				int controlStatus = acl_set_file(control.fileSystemRepresentation, ACL_TYPE_EXTENDED, acl);
				int controlError = errno;
				int destinationStatus = acl_set_file(destination.fileSystemRepresentation, ACL_TYPE_EXTENDED, acl);
				acl_free(acl);
				if (controlStatus != 0 && controlError == ENOTSUP) return;
				expect(@(controlStatus)).to(equal(@0));
				expect(@(destinationStatus)).to(equal(@0));
				if (controlStatus != 0 || destinationStatus != 0) return;
				expect(@(mkdir([control URLByAppendingPathComponent:@"subdir"].fileSystemRepresentation, 0777))).to(equal(@0));
				for (NSString *name in @[ @"README", @"subdir/README" ]) {
					expect(@([fileManager createFileAtPath:[control URLByAppendingPathComponent:name].path contents:[NSData data] attributes:nil])).to(beTruthy());
				}

				NSError *error = nil;
				GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destination options:nil error:&error transferProgressBlock:nil];
				expect(clone).notTo(beNil());
				expect(error).to(beNil());
				if (clone == nil) return;
				for (NSString *name in @[ @"README", @"subdir", @"subdir/README", @".git" ]) {
					NSString *expected = GTCloneACLText([control URLByAppendingPathComponent:[name isEqualToString:@".git"] ? @"subdir" : name]);
					NSString *actual = GTCloneACLText([destination URLByAppendingPathComponent:name]);
					if (expected == nil) {
						expect(actual).to(beNil());
					} else {
						expect(actual).to(equal(expected));
					}
				}
				expect(GTCloneACLText([destination URLByAppendingPathComponent:@"README"])).to(contain(@"inherited:read"));
			}
		});

		it(@"should inherit the destination group when a second group is available", ^{
			struct stat info;
			int statResult = stat(workdirURL.URLByDeletingLastPathComponent.fileSystemRepresentation, &info);
			expect(@(statResult)).to(equal(@0));
			if (statResult != 0) return;
			gid_t groups[NGROUPS_MAX];
			int count = getgroups(NGROUPS_MAX, groups);
			expect(@(count >= 0)).to(beTruthy());
			gid_t group = info.st_gid;
			for (int i = 0; i < count; i++) {
				if (groups[i] != group) {
					group = groups[i];
					break;
				}
			}
			if (group == info.st_gid) return;
			expect(@([NSFileManager.defaultManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			int changed = chown(workdirURL.fileSystemRepresentation, (uid_t)-1, group);
			if (changed != 0 && (errno == EPERM || errno == EACCES || errno == ENOTSUP)) return;
			expect(@(changed)).to(equal(@0));
			if (changed != 0) return;
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:nil error:&error transferProgressBlock:nil];
			expect(clone).notTo(beNil());
			expect(error).to(beNil());
			for (NSString *name in @[ @"README", @"subdir/README", @".git/HEAD" ]) {
				struct stat fileInfo;
				int status = stat([workdirURL URLByAppendingPathComponent:name].fileSystemRepresentation, &fileInfo);
				expect(@(status)).to(equal(@0));
				if (status == 0) expect(@(fileInfo.st_gid)).to(equal(@(group)));
			}
		});

		it(@"should report a stage cleanup failure after the clone is in place", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			expect(@([fileManager createDirectoryAtURL:workdirURL withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			__block BOOL replacedStage = NO;
			NSError *error = nil;
			GTRepository *clone = [GTRepository gt_cloneFromURL:originURL toWorkingDirectory:workdirURL options:nil error:&error transferProgressBlock:nil
				renameEntry:^int(int source, const char *name, int destination, const char *newName) {
					int status = renameatx_np(source, name, destination, newName, RENAME_EXCL);
					if (status == 0 && strcmp(newName, ".git") == 0) {
						for (NSString *entry in [fileManager contentsOfDirectoryAtPath:workdirURL.path error:NULL]) {
							if (![entry hasPrefix:@".gtclone-"]) continue;
							NSURL *stage = [workdirURL URLByAppendingPathComponent:entry];
							NSURL *moved = [workdirURL URLByAppendingPathComponent:@"moved-stage"];
							replacedStage = [fileManager moveItemAtURL:stage toURL:moved error:NULL] &&
								[fileManager createDirectoryAtURL:stage withIntermediateDirectories:NO attributes:nil error:NULL];
							break;
						}
					}
					return status;
				}];
			expect(@(replacedStage)).to(beTruthy());
			expect(clone).to(beNil());
			expect(error.localizedFailureReason).to(contain(@"The clone is in place"));
			expect(error.localizedFailureReason).to(contain(@"Could not remove"));
			expect([GTRepository repositoryWithURL:workdirURL error:NULL]).notTo(beNil());
		});

		it(@"should clean a stage in a renamed parent and preserve its replacement on cancellation", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *parent = [workdirURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"original-parent"];
			NSURL *moved = [parent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"moved-parent"];
			NSURL *destination = [parent URLByAppendingPathComponent:@"repo"];
			__block NSNumber *replacementInode = nil;
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destination
				options:@{ GTRepositoryCloneOptionsCloneLocal: @YES } error:&error transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
					if (replacementInode == nil &&
						[fileManager moveItemAtURL:parent toURL:moved error:NULL] &&
						[fileManager createDirectoryAtURL:parent withIntermediateDirectories:NO attributes:nil error:NULL]) {
						replacementInode = [fileManager attributesOfItemAtPath:parent.path error:NULL][NSFileSystemFileNumber];
					}
					*stop = YES;
				}];
			expect(clone).to(beNil());
			expect(@(error.code)).to(equal(@(GIT_EUSER)));
			expect(replacementInode).notTo(beNil());
			expect([fileManager attributesOfItemAtPath:parent.path error:NULL][NSFileSystemFileNumber]).to(equal(replacementInode));
			expect([fileManager contentsOfDirectoryAtPath:moved.path error:NULL]).to(beEmpty());
		});

		it(@"should reject changed symlinks and accept aliases to the same destination", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSArray<NSString *> *changes = @[ @"retargeted", @"removed", @"same" ];
			NSURL *root = workdirURL.URLByDeletingLastPathComponent;
			for (NSString *change in changes) {
				NSURL *base = [root URLByAppendingPathComponent:change];
				NSURL *original = [base URLByAppendingPathComponent:@"original"];
				NSURL *other = [base URLByAppendingPathComponent:@"other"];
				NSURL *link = [base URLByAppendingPathComponent:@"link"];
				expect(@([fileManager createDirectoryAtURL:original withIntermediateDirectories:YES attributes:nil error:NULL])).to(beTruthy());
				expect(@([fileManager createDirectoryAtURL:other withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
				expect(@(symlink("original", link.fileSystemRepresentation))).to(equal(@0));
				__block BOOL transferCalled = NO;
				__block int changed = -1;
				NSError *error = nil;
				GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:link
					options:@{ GTRepositoryCloneOptionsCloneLocal: @YES } error:&error transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
						if (transferCalled) return;
						transferCalled = YES;
						changed = unlink(link.fileSystemRepresentation);
						if (changed == 0 && ![change isEqualToString:@"removed"]) {
							changed = symlink([change isEqualToString:@"same"] ? "./original" : "other", link.fileSystemRepresentation);
						}
					}];
				expect(@(transferCalled)).to(beTruthy());
				expect(@(changed)).to(equal(@0));
				expect([fileManager contentsOfDirectoryAtPath:other.path error:NULL]).to(beEmpty());
				if ([change isEqualToString:@"same"]) {
					expect(clone).notTo(beNil());
					expect(error).to(beNil());
				} else {
					expect(clone).to(beNil());
					expect(@(error.code)).to(equal(@(GIT_EEXISTS)));
					expect([fileManager contentsOfDirectoryAtPath:original.path error:NULL]).to(beEmpty());
				}
			}
		});

		it(@"should reject checkout into an ancestor before checkout writes", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *parent = [workdirURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"ancestor"];
			expect(@([fileManager createDirectoryAtURL:parent withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			NSURL *destination = [parent URLByAppendingPathComponent:@"repo"];
			__block BOOL checkoutCalled = NO;
			GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategyRemoveUntracked progressBlock:^(NSString *path, NSUInteger completed, NSUInteger total) {
				checkoutCalled = YES;
			}];
			__attribute__((objc_precise_lifetime)) NSString *checkoutPath = parent.path;
			checkout.git_checkoutOptions->target_directory = checkoutPath.fileSystemRepresentation;
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destination
				options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkout } error:&error transferProgressBlock:nil];
			expect(clone).to(beNil());
			expect(@(error.code)).to(equal(@(GIT_EINVALID)));
			expect(@(checkoutCalled)).to(beFalsy());
			expect([fileManager contentsOfDirectoryAtPath:parent.path error:NULL]).to(beEmpty());
		});

		it(@"should still check out to the destination itself or an unrelated directory", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *root = workdirURL.URLByDeletingLastPathComponent;
			for (NSNumber *redirected in @[ @NO, @YES ]) {
				NSURL *destination = [root URLByAppendingPathComponent:redirected.boolValue ? @"other-repo" : @"same-repo"];
				NSURL *target = redirected.boolValue ? [root URLByAppendingPathComponent:@"other-checkout"] : destination;
				__attribute__((objc_precise_lifetime)) NSString *path = target.path;
				GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe];
				checkout.git_checkoutOptions->target_directory = path.fileSystemRepresentation;
				NSError *error = nil;
				GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destination
					options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkout } error:&error transferProgressBlock:nil];
				expect(clone).notTo(beNil());
				expect(error).to(beNil());
				expect(@([fileManager fileExistsAtPath:[target URLByAppendingPathComponent:@"README"].path])).to(beTruthy());
				if (redirected.boolValue) expect([fileManager contentsOfDirectoryAtPath:destination.path error:NULL]).to(equal(@[@".git"]));
			}
		});

		it(@"should leave long existing destinations and new parents ready to retry", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *root = workdirURL.URLByDeletingLastPathComponent;
			// A slash and the 15-byte stage name must both fit before the NUL.
			for (NSNumber *existing in @[ @NO, @YES ]) {
				NSURL *base = [root URLByAppendingPathComponent:existing.boolValue ? @"long-existing" : @"long-missing"];
				expect(@([fileManager createDirectoryAtURL:base withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
				NSURL *container = GTCloneLongPath(base, PATH_MAX - 16);
				expect(@(strlen(container.fileSystemRepresentation))).to(equal(@(PATH_MAX - 16)));
				if (existing.boolValue) expect(@([fileManager createDirectoryAtURL:container withIntermediateDirectories:YES attributes:nil error:NULL])).to(beTruthy());
				NSURL *destination = existing.boolValue ? container : [container URLByAppendingPathComponent:@"r"];
				for (NSUInteger attempt = 0; attempt < 2; attempt++) {
					NSError *error = nil;
					GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:destination options:nil error:&error transferProgressBlock:nil];
					expect(clone).to(beNil());
					NSError *cause = error.userInfo[NSUnderlyingErrorKey];
					expect(@(cause.code)).to(equal(@(ENAMETOOLONG)));
					expect([fileManager contentsOfDirectoryAtPath:(existing.boolValue ? container.path : base.path) error:NULL]).to(beEmpty());
				}
			}
		});

		it(@"should remove a stage even when later checkout paths exceed the path limit", ^{
			NSFileManager *fileManager = NSFileManager.defaultManager;
			NSURL *base = [workdirURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"boundary"];
			expect(@([fileManager createDirectoryAtURL:base withIntermediateDirectories:NO attributes:nil error:NULL])).to(beTruthy());
			NSURL *target = GTCloneLongPath(base, PATH_MAX - 17);
			expect(@(strlen(target.fileSystemRepresentation))).to(equal(@(PATH_MAX - 17)));
			expect(@([fileManager createDirectoryAtURL:target withIntermediateDirectories:YES attributes:nil error:NULL])).to(beTruthy());
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:target options:nil error:&error transferProgressBlock:nil];
			expect(clone).to(beNil());
			expect(error.localizedDescription).to(contain(@"Failed to clone repository from"));
			expect([fileManager contentsOfDirectoryAtPath:target.path error:NULL]).to(beEmpty());
		});

		it(@"should leave an unpublished destination absent after transfer or checkout cancellation", ^{
			NSError *error = nil;
			GTRepository *clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:@{ GTRepositoryCloneOptionsCloneLocal: @YES } error:&error transferProgressBlock:^(const git_indexer_progress *progress, BOOL *stop) {
				*stop = YES;
			}];
			expect(clone).to(beNil());
			expect(@(error.code)).to(equal(@(GIT_EUSER)));
			expect(@([NSFileManager.defaultManager fileExistsAtPath:workdirURL.path])).to(beFalsy());

			GTCheckoutOptions *checkout = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe notifyFlags:GTCheckoutNotifyUpdated notifyBlock:^int(GTCheckoutNotifyFlags why, NSString *path, GTDiffFile *baseline, GTDiffFile *target, GTDiffFile *workdir) {
				return GIT_EUSER;
			}];
			error = nil;
			clone = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkout } error:&error transferProgressBlock:nil];
			expect(clone).to(beNil());
			expect(@(error.code)).to(equal(@(GIT_EUSER)));
			expect(@([NSFileManager.defaultManager fileExistsAtPath:workdirURL.path])).to(beFalsy());
		});

		it(@"should ignore the deprecated transport flags option", ^{
			NSError *error = nil;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
			NSDictionary *cloneOptions = @{
										   GTRepositoryCloneOptionsCloneLocal: @YES,
										   GTRepositoryCloneOptionsTransportFlags: @(GTTransportFlagsNone),
										   };
#pragma clang diagnostic pop

			repository = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:cloneOptions error:&error transferProgressBlock:nil];
			expect(repository).notTo(beNil());
			expect(error).to(beNil());
			expect(@(repository.isBare)).to(beFalsy());
		});

		it(@"should handle bare clones", ^{
			NSError *error = nil;
			GTCheckoutOptions *checkoutOptions = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe];
			checkoutOptions.progressBlock = checkoutProgressBlock;

			NSDictionary *options = @{
									  GTRepositoryCloneOptionsBare: @YES,
									  GTRepositoryCloneOptionsCloneLocal: @YES,
									  GTRepositoryCloneOptionsCheckoutOptions: checkoutOptions,
									  };
			repository = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:options error:&error transferProgressBlock:transferProgressBlock];
			expect(repository).notTo(beNil());
			expect(error).to(beNil());
			expect(@(transferProgressCalled)).to(beTruthy());
			expect(@(checkoutProgressCalled)).to(beFalsy());

			expect(@(repository.isBare)).to(beTruthy());

			GTReference *head = [repository headReferenceWithError:&error];
			expect(head).notTo(beNil());
			expect(error).to(beNil());
			expect(head.targetOID.SHA).to(equal(@"36060c58702ed4c2a40832c51758d5344201d89a"));
			expect(@(head.referenceType)).to(equal(@(GTReferenceTypeDirect)));
		});

		it(@"should have set a valid remote URL", ^{
			NSError *error = nil;
			GTCheckoutOptions *checkoutOptions = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe];
			checkoutOptions.progressBlock = checkoutProgressBlock;

			repository = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:@{ GTRepositoryCloneOptionsCheckoutOptions: checkoutOptions } error:&error transferProgressBlock:transferProgressBlock];
			expect(repository).notTo(beNil());
			expect(error).to(beNil());

			GTRemote *originRemote = [GTRemote remoteWithName:@"origin" inRepository:repository error:&error];
			expect(error).to(beNil());
			expect(originRemote.URLString).to(equal(originURL.path));
		});
	});

	describe(@"with remote repositories", ^{
		__block GTCredentialProvider *provider = nil;
		NSString *userName = [[NSProcessInfo processInfo] environment][@"GTUserName"];
		NSString *publicKeyPath = [[[NSProcessInfo processInfo] environment][@"GTPublicKey"] stringByStandardizingPath];
		NSString *privateKeyPath = [[[NSProcessInfo processInfo] environment][@"GTPrivateKey"] stringByStandardizingPath];
		NSString *privateKeyPassword = [[NSProcessInfo processInfo] environment][@"GTPrivateKeyPassword"];

		beforeEach(^{
			// Let's clone libgit2's documentation
			originURL = [NSURL URLWithString:@"git@github.com:libgit2/libgit2.github.com.git"];
		});

		if (userName && publicKeyPath && privateKeyPath && privateKeyPassword) {
			it(@"should handle clones", ^{
				__block NSError *error = nil;

				provider = [GTCredentialProvider providerWithBlock:^GTCredential *(GTCredentialType type, NSString *URL, NSString *credUserName) {
					expect(URL).to(equal(originURL.absoluteString));
					expect(@(type & GTCredentialTypeSSHKey)).to(beTruthy());
					GTCredential *cred = nil;
					// cred = [GTCredential credentialWithUserName:userName password:password error:&error];
					cred = [GTCredential credentialWithUserName:credUserName publicKeyURL:[NSURL fileURLWithPath:publicKeyPath] privateKeyURL:[NSURL fileURLWithPath:privateKeyPath] passphrase:privateKeyPassword error:&error];
					expect(cred).notTo(beNil());
					expect(error).to(beNil());
					return cred;
				}];

				GTCheckoutOptions *checkoutOptions = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe];
				checkoutOptions.progressBlock = checkoutProgressBlock;
				NSDictionary *cloneOptions = @{
											   GTRepositoryCloneOptionsCredentialProvider: provider,
											   GTRepositoryCloneOptionsCheckoutOptions: checkoutOptions,
											   };

				repository = [GTRepository cloneFromURL:originURL toWorkingDirectory:workdirURL options:cloneOptions error:&error transferProgressBlock:transferProgressBlock];
				expect(repository).notTo(beNil());
				expect(error).to(beNil());
				expect(@(transferProgressCalled)).to(beTruthy());
				expect(@(checkoutProgressCalled)).to(beTruthy());

				GTRemote *originRemote = [GTRemote remoteWithName:@"origin" inRepository:repository error:&error];
				expect(error).to(beNil());
				expect(originRemote.URLString).to(equal(originURL.absoluteString));
			});
		}
	});
});

describe(@"-headReferenceWithError:", ^{
	it(@"should allow HEAD to be looked up", ^{
		NSError *error = nil;
		GTReference *head = [QuickSpec.current.bareFixtureRepository headReferenceWithError:&error];
		expect(head).notTo(beNil());
		expect(error).to(beNil());
		expect(head.targetOID.SHA).to(equal(@"36060c58702ed4c2a40832c51758d5344201d89a"));
		expect(@(head.referenceType)).to(equal(@(GTReferenceTypeDirect)));
	});

	it(@"should fail to return HEAD for an unborn repo", ^{
		GTRepository *repo = QuickSpec.current.blankFixtureRepository;
		expect(@(repo.isHEADUnborn)).to(beTruthy());

		NSError *error = nil;
		GTReference *head = [repo headReferenceWithError:&error];
		expect(head).to(beNil());
		expect(error).notTo(beNil());
		expect(error.domain).to(equal(GTGitErrorDomain));
        expect(@(error.code)).to(equal(@(GIT_EUNBORNBRANCH)));
	});
});

describe(@"-isEmpty", ^{
	it(@"should return NO for a non-empty repository", ^{
		expect(@(repository.isEmpty)).to(beFalsy());
	});

	it(@"should return YES for a new repository", ^{
		NSError *error = nil;
		NSURL *fileURL = [QuickSpec.current.tempDirectoryFileURL URLByAppendingPathComponent:@"newrepo"];
		GTRepository *newRepo = [GTRepository initializeEmptyRepositoryAtFileURL:fileURL options:nil error:&error];
		expect(newRepo).notTo(beNil());
		expect(@(newRepo.isEmpty)).to(beTruthy());
		[NSFileManager.defaultManager removeItemAtURL:fileURL error:NULL];
	});
});

describe(@"-preparedMessage", ^{
	it(@"should return nil by default", ^{
		__block NSError *error = nil;
		expect([repository preparedMessageWithError:&error]).to(beNil());
		expect(error).to(beNil());
	});

	it(@"should return the contents of MERGE_MSG", ^{
		NSString *message = @"Commit summary\n\ndescription";
		expect(@([message writeToURL:[repository.gitDirectoryURL URLByAppendingPathComponent:@"MERGE_MSG"] atomically:YES encoding:NSUTF8StringEncoding error:NULL])).to(beTruthy());

		__block NSError *error = nil;
		expect([repository preparedMessageWithError:&error]).to(equal(message));
		expect(error).to(beNil());
	});
});

describe(@"-contentsOfDiffWithAncestor:ourSide:theirSide:error:", ^{
	it(@"should produce a nice merge conflict description", ^{
		NSURL *mainURL = [repository.fileURL URLByAppendingPathComponent:@"main.m"];
		NSData *mainData = [[NSFileManager defaultManager] contentsAtPath:mainURL.path];
		expect(mainData).notTo(beNil());

		NSString *mainString = [[NSString alloc] initWithData:mainData encoding:NSUTF8StringEncoding];
		NSData *masterData = [[mainString stringByReplacingOccurrencesOfString:@"return" withString:@"//The meaning of life is 41\n    return"] dataUsingEncoding:NSUTF8StringEncoding];
		NSData *otherData = [[mainString stringByReplacingOccurrencesOfString:@"return" withString:@"//The meaning of life is 42\n    return"] dataUsingEncoding:NSUTF8StringEncoding];

		expect(@([[NSFileManager defaultManager] createFileAtPath:mainURL.path contents:masterData attributes:nil])).to(beTruthy());

		GTIndex *index = [repository indexWithError:NULL];
		expect(@([index addFile:mainURL.lastPathComponent error:NULL])).to(beTruthy());
		GTReference *head = [repository headReferenceWithError:NULL];
		GTCommit *parent = [repository lookUpObjectByOID:head.targetOID objectType:GTObjectTypeCommit error:NULL];
		expect(parent).toNot(beNil());
		GTTree *masterTree = [index writeTree:NULL];
		expect(masterTree).toNot(beNil());

		GTBranch *otherBranch = [repository lookUpBranchWithName:@"other-branch" type:GTBranchTypeLocal success:NULL error:NULL];
		expect(otherBranch).toNot(beNil());
		expect(@([repository checkoutReference:otherBranch.reference options:nil error:NULL])).to(beTruthy());

		expect(@([[NSFileManager defaultManager] createFileAtPath:mainURL.path contents:otherData attributes:nil])).to(beTruthy());

		index = [repository indexWithError:NULL];
		expect(@([index addFile:mainURL.lastPathComponent error:NULL])).to(beTruthy());
		GTTree *otherTree = [index writeTree:NULL];
		expect(otherTree).toNot(beNil());

		GTIndex *conflictIndex = [otherTree merge:masterTree ancestor:parent.tree error:NULL];
		expect(@([conflictIndex hasConflicts])).to(beTruthy());

		[conflictIndex enumerateConflictedFilesWithError:NULL usingBlock:^(GTIndexEntry * _Nullable ancestor, GTIndexEntry * _Nullable ours, GTIndexEntry * _Nullable theirs, BOOL * _Nonnull stop) {

			NSString *conflictString = [repository contentsOfDiffWithAncestor:ancestor ourSide:ours theirSide:theirs error:NULL];
			expect(conflictString).to(equal(@"//\n//  main.m\n//  Test\n//\n//  Created by Joe Ricioppo on 9/28/10.\n//  Copyright 2010 __MyCompanyName__. All rights reserved.\n//\n\n#import <Cocoa/Cocoa.h>\n\nint main(int argc, char *argv[])\n{\n<<<<<<< file.txt\n    //The meaning of life is 42\n=======\n    //The meaning of life is 41\n>>>>>>> file.txt\n    return NSApplicationMain(argc,  (const char **) argv);\n}\n123456789\n123456789\n123456789\n123456789!blah!\n"));

			NSError *error = nil;
			NSString *withoutAncestor = [repository contentsOfDiffWithAncestor:nil ourSide:ours theirSide:theirs error:&error];
			expect(withoutAncestor).notTo(beNil());
			expect(error).to(beNil());

			error = nil;
			NSString *withoutOurs = [repository contentsOfDiffWithAncestor:ancestor ourSide:nil theirSide:theirs error:&error];
			expect(withoutOurs).notTo(beNil());
			expect(error).to(beNil());

			error = nil;
			NSString *withoutTheirs = [repository contentsOfDiffWithAncestor:ancestor ourSide:ours theirSide:nil error:&error];
			expect(withoutTheirs).notTo(beNil());
			expect(error).to(beNil());
		}];
	});
});

describe(@"-mergeBaseBetweenFirstOID:secondOID:error:", ^{
	it(@"should find the merge base between two branches", ^{
		NSError *error = nil;
		GTBranch *masterBranch = [repository lookUpBranchWithName:@"master" type:GTBranchTypeLocal success:NULL error:&error];
		expect(masterBranch).notTo(beNil());
		expect(error).to(beNil());

		GTBranch *otherBranch = [repository lookUpBranchWithName:@"other-branch" type:GTBranchTypeLocal success:NULL error:&error];
		expect(otherBranch).notTo(beNil());
		expect(error).to(beNil());

		GTCommit *mergeBase = [repository mergeBaseBetweenFirstOID:masterBranch.reference.OID secondOID:otherBranch.reference.OID error:&error];
		expect(mergeBase).notTo(beNil());
		expect(mergeBase.SHA).to(equal(@"f7ecd8f4404d3a388efbff6711f1bdf28ffd16a0"));
	});
});

describe(@"-allTagsWithError:", ^{
	it(@"should return all tags", ^{
		NSError *error = nil;
		NSArray *tags = [repository allTagsWithError:&error];
		expect(tags).notTo(beNil());
		expect(@(tags.count)).to(equal(@0));
	});
});

describe(@"-currentBranchWithError:", ^{
	it(@"should return the current branch", ^{
		NSError *error = nil;
		GTBranch *currentBranch = [repository currentBranchWithError:&error];
		expect(currentBranch).notTo(beNil());
		expect(error).to(beNil());
		expect(currentBranch.name).to(equal(@"master"));
	});
});

describe(@"-createBranchNamed:fromOID:committer:message:error:", ^{
	it(@"should create a local branch from the given OID", ^{
		GTBranch *currentBranch = [repository currentBranchWithError:NULL];
		expect(currentBranch).notTo(beNil());

		NSString *branchName = @"new-test-branch";

		NSError *error = nil;
		GTBranch *newBranch = [repository createBranchNamed:branchName fromOID:currentBranch.OID message:nil error:&error];
		expect(newBranch).notTo(beNil());
		expect(error).to(beNil());

		expect(newBranch.shortName).to(equal(branchName));
		expect(@(newBranch.branchType)).to(equal(@(GTBranchTypeLocal)));
		expect(newBranch.OID).to(equal(currentBranch.OID));
	});
});

describe(@"-localBranchesWithError:", ^{
	it(@"should return the local branches", ^{
		NSError *error = nil;
		NSArray *branches = [repository localBranchesWithError:&error];
		expect(branches).notTo(beNil());
		expect(error).to(beNil());
		expect(@(branches.count)).to(equal(@13));
	});
});

describe(@"-remoteBranchesWithError:", ^{
	it(@"should return remote branches", ^{
		NSError *error = nil;
		NSArray *branches = [repository remoteBranchesWithError:&error];
		expect(branches).notTo(beNil());
		expect(error).to(beNil());
		expect(@(branches.count)).to(equal(@1));
		GTBranch *remoteBranch = branches[0];
		expect(remoteBranch.name).to(equal(@"origin/master"));
	});
});

describe(@"-referenceNamesWithError:", ^{
	it(@"should return reference names", ^{
		NSError *error = nil;
		NSArray *refs = [QuickSpec.current.bareFixtureRepository referenceNamesWithError:&error];
		expect(refs).notTo(beNil());
		expect(error).to(beNil());

		expect(@(refs.count)).to(equal(@4));
		NSArray *expectedRefs = @[ @"refs/heads/master", @"refs/tags/v0.9", @"refs/tags/v1.0", @"refs/heads/packed" ];
		expect(refs).to(equal(expectedRefs));
	});
});

describe(@"-OIDByCreatingTagNamed:target:tagger:message:error", ^{
	it(@"should create a new tag",^{
		NSError *error = nil;
		NSString *SHA = @"0c37a5391bbff43c37f0d0371823a5509eed5b1d";
		GTRepository *repo = QuickSpec.current.bareFixtureRepository;
		GTTag *tag = (GTTag *)[repo lookUpObjectBySHA:SHA error:&error];

		GTOID *newOID = [repo OIDByCreatingTagNamed:@"a_new_tag" target:tag.target tagger:tag.tagger message:@"my tag\n" error:&error];
		expect(newOID).notTo(beNil());

		tag = (GTTag *)[repo lookUpObjectByOID:newOID error:&error];
		expect(error).to(beNil());
		expect(tag).notTo(beNil());
		expect(newOID.SHA).to(equal(tag.SHA));
		expect(tag.type).to(equal(@"tag"));
		expect(tag.message).to(equal(@"my tag\n"));
		expect(tag.name).to(equal(@"a_new_tag"));
		expect(tag.target.SHA).to(equal(@"5b5b025afb0b4c913b4c338a42934a3863bf3644"));
		expect(@(tag.targetType)).to(equal(@(GTObjectTypeCommit)));
	});

	it(@"should fail to create an already existing tag", ^{
		NSError *error = nil;
		NSString *SHA = @"0c37a5391bbff43c37f0d0371823a5509eed5b1d";
		GTRepository *repo = QuickSpec.current.bareFixtureRepository;
		GTTag *tag = (GTTag *)[repo lookUpObjectBySHA:SHA error:&error];

		GTOID *OID = [repo OIDByCreatingTagNamed:tag.name target:tag.target tagger:tag.tagger message:@"new message" error:&error];
		expect(OID).to(beNil());
		expect(error).notTo(beNil());
	});
});

describe(@"move head", ^{
	beforeEach(^{
		repository = QuickSpec.current.testAppFixtureRepository;
	});

	//- (BOOL)moveHEADToReference:(GTReference *)reference error:(NSError **)error;
	it(@"should move to reference", ^{
		NSError *error = nil;
		GTReference *originalHead = [repository headReferenceWithError:NULL];

		GTReference *targetReference = [repository lookUpReferenceWithName:@"refs/heads/other-branch" error:NULL];
		expect(targetReference).notTo(beNil());

		// -> Test the move
		BOOL success = [repository moveHEADToReference:targetReference error:&error];
		expect(@(success)).to(beTruthy());
		expect(error).to(beNil());

		// Verify
		GTReference *head = [repository headReferenceWithError:&error];
		expect(head).notTo(beNil());
		expect(head).notTo(equal(originalHead));
		expect(head.targetOID.SHA).to(equal(targetReference.targetOID.SHA));
	});

	//- (BOOL)moveHEADToCommit:(GTCommit *)commit error:(NSError **)error;
	it(@"should move to commit", ^{
		NSError *error = nil;
		GTReference *originalHead = [repository headReferenceWithError:NULL];
		NSString *targetCommitSHA = @"f7ecd8f4404d3a388efbff6711f1bdf28ffd16a0";

		GTCommit *commit = [repository lookUpObjectBySHA:targetCommitSHA error:NULL];
		expect(commit).notTo(beNil());

		GTCommit *originalHeadCommit = [repository lookUpObjectByOID:originalHead.targetOID error:NULL];
		expect(originalHeadCommit).notTo(beNil());

		// -> Test the move
		BOOL success = [repository moveHEADToCommit:commit error:&error];
		expect(@(success)).to(beTruthy());
		expect(error).to(beNil());

		// Test for detached?

		// Verify
		GTReference *head = [repository headReferenceWithError:&error];
		expect(head).notTo(beNil());
		expect(head.targetOID.SHA).to(equal(targetCommitSHA));
	});
});


describe(@"-checkout:strategy:error:progressBlock:", ^{
	it(@"should allow references", ^{
		NSError *error = nil;
		GTReference *ref = [repository lookUpReferenceWithName:@"refs/heads/other-branch" error:&error];
		expect(ref).notTo(beNil());
		expect(error.localizedDescription).to(beNil());
		BOOL result = [repository checkoutReference:ref options:[GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategyAllowConflicts] error:&error];
		expect(@(result)).to(beTruthy());
		expect(error.localizedDescription).to(beNil());
	});

	it(@"should allow commits", ^{
		NSError *error = nil;
		GTCommit *commit = [repository lookUpObjectBySHA:@"1d69f3c0aeaf0d62e25591987b93b8ffc53abd77" objectType:GTObjectTypeCommit error:&error];
		expect(commit).notTo(beNil());
		expect(error.localizedDescription).to(beNil());
		BOOL result = [repository checkoutCommit:commit options:[GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategyAllowConflicts] error:&error];
		expect(@(result)).to(beTruthy());
		expect(error.localizedDescription).to(beNil());
	});
});

describe(@"-checkout:strategy:notifyFlags:error:notifyBlock:progressBlock:", ^{
	it(@"should fail ref checkout with conflict and notify", ^{
		NSError *error = nil;
		GTReference *ref = [repository lookUpReferenceWithName:@"refs/heads/other-branch" error:&error];
		expect(ref).notTo(beNil());
		expect(error.localizedDescription).to(beNil());
		BOOL writeResult = [@"Conflicting data in README.md\n" writeToURL:[repository.fileURL URLByAppendingPathComponent:readmeFile] atomically:YES encoding:NSUTF8StringEncoding error:&error];
		expect(@(writeResult)).to(beTruthy());
		__block NSUInteger notifyCount = 0;
		__block BOOL readmeFileConflicted = NO;
		int (^notifyBlock)(GTCheckoutNotifyFlags, NSString *, GTDiffFile *, GTDiffFile *, GTDiffFile *);
		notifyBlock = ^(GTCheckoutNotifyFlags why, NSString *path, GTDiffFile *baseline, GTDiffFile *target, GTDiffFile *workdir) {
			notifyCount++;
			if([path isEqualToString:readmeFile] && (why & GTCheckoutNotifyConflict)) {
				readmeFileConflicted = YES;
			}
			return 0;
		};

		GTCheckoutOptions *options = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe notifyFlags:GTCheckoutNotifyConflict notifyBlock:notifyBlock];
		BOOL result = [repository checkoutReference:ref options:options error:&error];
		expect(@(notifyCount)).to(equal(@(1)));
		expect(@(readmeFileConflicted)).to(beTruthy());
		expect(@(result)).to(beFalsy());
		expect(@(error.code)).to(equal(@(GIT_ECONFLICT)));
	});

	it(@"should fail commit checkout with conflict and notify", ^{
		NSError *error = nil;
		GTCommit *commit = [repository lookUpObjectBySHA:@"1d69f3c0aeaf0d62e25591987b93b8ffc53abd77" objectType:GTObjectTypeCommit error:&error];
		expect(commit).notTo(beNil());
		expect(error.localizedDescription).to(beNil());
		BOOL writeResult = [@"Conflicting data in README1.txt\n" writeToURL:[repository.fileURL URLByAppendingPathComponent:readme1File] atomically:YES encoding:NSUTF8StringEncoding error:&error];
		expect(@(writeResult)).to(beTruthy());
		__block NSUInteger notifyCount = 0;
		__block BOOL readme1FileConflicted = NO;
		int (^notifyBlock)(GTCheckoutNotifyFlags, NSString *, GTDiffFile *, GTDiffFile *, GTDiffFile *);
		notifyBlock = ^(GTCheckoutNotifyFlags why, NSString *path, GTDiffFile *baseline, GTDiffFile *target, GTDiffFile *workdir) {
			notifyCount++;
			if([path isEqualToString:readme1File] && (why & GTCheckoutNotifyConflict)) {
				readme1FileConflicted = YES;
			}
			return 0;
		};


		GTCheckoutOptions *options = [GTCheckoutOptions checkoutOptionsWithStrategy:GTCheckoutStrategySafe notifyFlags:GTCheckoutNotifyConflict notifyBlock:notifyBlock];
		BOOL result = [repository checkoutCommit:commit options:options error:&error];
		expect(@(notifyCount)).to(equal(@(1)));
		expect(@(readme1FileConflicted)).to(beTruthy());
		expect(@(result)).to(beFalsy());
		expect(@(error.code)).to(equal(@(GIT_ECONFLICT)));
	});
});

describe(@"-remoteNamesWithError:", ^{
	it(@"allows access to remote names", ^{
		NSError *error = nil;
		NSArray *remoteNames = [repository remoteNamesWithError:&error];
		expect(error.localizedDescription).to(beNil());
		expect(remoteNames).notTo(beNil());
	});

	it(@"returns remote names if there are any", ^{
		NSError *error = nil;
		NSString *remoteName = @"testremote";
		GTRemote *remote = [GTRemote createRemoteWithName:remoteName URLString:@"git://user@example.com/testrepo" inRepository:repository error:&error];
		expect(error.localizedDescription).to(beNil());
		expect(remote).notTo(beNil());

		NSArray *remoteNames = [repository remoteNamesWithError:&error];
		expect(error.localizedDescription).to(beNil());
		expect(remoteNames).to(contain(remoteName));
	});
});

describe(@"-resetToCommit:withResetType:error:", ^{
	beforeEach(^{
		repository = QuickSpec.current.bareFixtureRepository;
	});

	it(@"should move HEAD when used", ^{
		NSError *error = nil;
		GTReference *originalHead = [repository headReferenceWithError:NULL];
		NSString *resetTargetSHA = @"8496071c1b46c854b31185ea97743be6a8774479";

		GTCommit *commit = [repository lookUpObjectBySHA:resetTargetSHA error:NULL];
		expect(commit).notTo(beNil());
		GTCommit *originalHeadCommit = [repository lookUpObjectByOID:originalHead.targetOID error:NULL];
		expect(originalHeadCommit).notTo(beNil());

		BOOL success = [repository resetToCommit:commit resetType:GTRepositoryResetTypeSoft error:&error];
		expect(@(success)).to(beTruthy());
		expect(error).to(beNil());

		GTReference *head = [repository headReferenceWithError:&error];
		expect(head).notTo(beNil());
		expect(head.targetOID.SHA).to(equal(resetTargetSHA));

		success = [repository resetToCommit:originalHeadCommit resetType:GTRepositoryResetTypeSoft error:&error];
		expect(@(success)).to(beTruthy());
		expect(error).to(beNil());

		head = [repository headReferenceWithError:&error];
		expect(head.targetOID).to(equal(originalHead.targetOID));
	});
});

describe(@"-lookUpBranchWithName:type:error:", ^{
	it(@"should look up a local branch", ^{
		NSError *error = nil;
		BOOL success = NO;
		GTBranch *branch = [repository lookUpBranchWithName:@"master" type:GTBranchTypeLocal success:&success error:&error];

		expect(branch).notTo(beNil());
		expect(@(success)).to(beTruthy());
		expect(error).to(beNil());
	});

	it(@"should look up a remote branch", ^{
		NSError *error = nil;
		BOOL success = NO;
		GTBranch *branch = [repository lookUpBranchWithName:@"origin/master" type:GTBranchTypeRemote success:&success error:&error];

		expect(branch).notTo(beNil());
		expect(@(success)).to(beTruthy());
		expect(error).to(beNil());
	});

	it(@"should return nil for a nonexistent branch", ^{
		NSError *error = nil;
		BOOL success = NO;
		GTBranch *branch = [repository lookUpBranchWithName:@"foobar" type:GTBranchTypeLocal success:&success error:&error];

		expect(branch).to(beNil());
		expect(@(success)).to(beTruthy());
		expect(error).to(beNil());
	});
});

describe(@"-lookUpObjectByRevParse:error:", ^{
	void (^expectSHAForRevParse)(NSString *, NSString *) = ^(NSString *SHA, NSString *spec) {
		NSError *error = nil;
		GTObject *obj = [repository lookUpObjectByRevParse:spec error:&error];

		if (SHA != nil) {
			expect(error).to(beNil());
			expect(obj).notTo(beNil());
			expect(obj.SHA).to(equal(SHA));
		} else {
			expect(error).notTo(beNil());
			expect(obj).to(beNil());
		}
	};;

	beforeEach(^{
		repository = QuickSpec.current.bareFixtureRepository;
	});

	it(@"should parse various revspecs", ^{
		expectSHAForRevParse(@"36060c58702ed4c2a40832c51758d5344201d89a", @"master");
		expectSHAForRevParse(@"5b5b025afb0b4c913b4c338a42934a3863bf3644", @"master~");
		expectSHAForRevParse(@"8496071c1b46c854b31185ea97743be6a8774479", @"master@{2}");
		expectSHAForRevParse(nil, @"master^2");
		expectSHAForRevParse(nil, @"");
		expectSHAForRevParse(@"0c37a5391bbff43c37f0d0371823a5509eed5b1d", @"v1.0");
	});
});

describe(@"-branches:", ^{
	__block NSArray *branches;

	beforeEach(^{
		GTRepository *repository = [QuickSpec.current testAppForkFixtureRepository];
		branches = [repository branches:NULL];
		expect(branches).notTo(beNil());
	});

	it(@"should combine a local branch with its remote branch", ^{
		NSMutableArray *localBranches = [NSMutableArray array];
		NSMutableArray *remoteBranches = [NSMutableArray array];
		for (GTBranch *branch in branches) {
			if ([branch.shortName isEqual:@"BranchA"]) {
				if (branch.branchType == GTBranchTypeLocal) {
					[localBranches addObject:branch];
				} else {
					[remoteBranches addObject:branch];
				}
			}
		}

		expect(@(localBranches.count)).to(equal(@1));

		GTBranch *localBranchA = localBranches[0];
		GTBranch *trackingBranch = [localBranchA trackingBranchWithError:NULL success:NULL];
		expect(trackingBranch.remoteName).to(equal(@"origin"));

		expect(@(remoteBranches.count)).to(equal(@1));

		GTBranch *remoteBranchA = remoteBranches[0];
		expect(remoteBranchA.remoteName).to(equal(@"github"));
	});

	it(@"should contain local branches", ^{
		NSInteger index = [branches indexOfObjectPassingTest:^(GTBranch *branch, NSUInteger idx, BOOL *stop) {
			return [branch.shortName isEqual:@"new-shite"];
		}];
		expect(@(index)).notTo(equal(@(NSNotFound)));
	});

	it(@"should contain remote branches which exist on multiple remotes", ^{
		NSUInteger matches = 0;
		for (GTBranch *branch in branches) {
			if ([branch.shortName isEqual:@"blah"] && branch.branchType == GTBranchTypeRemote) {
				matches++;
			}
		}
		expect(@(matches)).to(equal(@2));
	});
});

describe(@"-userSignatureForNow", ^{
	static NSString * const userName = @"johnsmith";
	static NSString * const email = @"johnsmith@gmail.com";

	__block GTConfiguration *configuration;

	beforeEach(^{
		configuration = [repository configurationWithError:NULL];
		expect(configuration).notTo(beNil());
	});

	it(@"should use the values from the config", ^{
		[configuration setString:userName forKey:@"user.name"];
		[configuration setString:email forKey:@"user.email"];

		GTSignature *signature = [repository userSignatureForNow];
		expect(signature.name).to(equal(userName));
		expect(signature.email).to(equal(email));
	});

	describe(@"invalid values", ^{
		it(@"should use a default value if the name is empty", ^{
			[configuration setString:@"" forKey:@"user.name"];
			[configuration setString:email forKey:@"user.email"];

			GTSignature *signature = [repository userSignatureForNow];
			expect(@(signature.name.length)).to(beGreaterThan(@0));
			expect(@(signature.email.length)).to(beGreaterThan(@0));
		});

		it(@"should use a default value if the email is empty", ^{
			[configuration setString:userName forKey:@"user.name"];
			[configuration setString:@"" forKey:@"user.email"];

			GTSignature *signature = [repository userSignatureForNow];
			expect(@(signature.name.length)).to(beGreaterThan(@0));
			expect(@(signature.email.length)).to(beGreaterThan(@0));
		});

		it(@"should use a default value if the email contains angled brackets", ^{
			[configuration setString:userName forKey:@"user.name"];
			[configuration setString:@"<johnsmith@gmail.com>" forKey:@"user.email"];

			GTSignature *signature = [repository userSignatureForNow];
			expect(@(signature.name.length)).to(beGreaterThan(@0));
			expect(@(signature.email.length)).to(beGreaterThan(@0));
		});
	});
});

describe(@"-calculateState:withError:", ^{
	it(@"should find if the repository is mid-merge", ^{
		GTRepository *repository = [QuickSpec.current conflictedFixtureRepository];
		GTRepositoryStateType state;
		BOOL result;
		result = [repository calculateState:&state withError:NULL];
		expect(@(result)).to(beTruthy());
		expect(@(state)).to(equal(@(GTRepositoryStateMerge)));
	});
	
	it(@"should return none otherwise", ^{
		GTRepository *repository = [QuickSpec.current testAppFixtureRepository];
		GTRepositoryStateType state;
		BOOL result;
		result = [repository calculateState:&state withError:NULL];
		expect(@(result)).to(beTruthy());
		expect(@(state)).to(equal(@(GTRepositoryStateNone)));
	});
});

describe(@"-cleanupStateWithError:", ^{
	it(@"should return a repository to a pre-merge state", ^{
		GTRepository *repository = [QuickSpec.current conflictedFixtureRepository];
		
		GTRepositoryStateType state;
		BOOL result;
		result = [repository calculateState:&state withError:NULL];
		expect(@(result)).to(beTruthy());
		expect(@(state)).to(equal(@(GTRepositoryStateMerge)));
		
		expect(@([repository cleanupStateWithError:NULL])).to(beTruthy());
		
		result = [repository calculateState:&state withError:NULL];
		expect(@(result)).to(beTruthy());
		expect(@(state)).to(equal(@(GTRepositoryStateNone)));
	});
});

afterEach(^{
	[QuickSpec.current tearDown];
});

QuickSpecEnd
