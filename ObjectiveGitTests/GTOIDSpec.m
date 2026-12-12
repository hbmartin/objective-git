//
//  GTOIDSpec.m
//  ObjectiveGitFramework
//
//  Created by Justin Spahr-Summers on 2013-06-26.
//  Copyright (c) 2013 GitHub, Inc. All rights reserved.
//

@import ObjectiveGit;
@import Nimble;
@import Quick;

#import "QuickSpec+GTFixtures.h"

QuickSpecBegin(GTOIDSpec)

NSString *testSHA = @"f7ecd8f4404d3a388efbff6711f1bdf28ffd16a0";

describe(@"instance", ^{
	__block GTOID *testOID;

	beforeEach(^{
		testOID = [[GTOID alloc] initWithSHA:testSHA];
		expect(testOID).notTo(beNil());
		expect(testOID.SHA).to(equal(testSHA));
	});

	it(@"should expose the git_oid", ^{
		expect([NSValue valueWithPointer:testOID.git_oid]).notTo(equal([NSValue valueWithPointer:NULL]));
		expect(testOID).to(equal([[GTOID alloc] initWithGitOid:testOID.git_oid]));
	});

	it(@"should compare equal to an OID created with the same SHA", ^{
		expect(testOID).to(equal([[GTOID alloc] initWithSHA:testSHA]));
	});

	it(@"should compare unequal to a different OID", ^{
		NSString *secondSHA = @"82dc47f6ba3beecab33080a1136d8913098e1801";
		expect(testOID).notTo(equal([[GTOID alloc] initWithSHA:secondSHA]));
	});

	it(@"should compare equal to an OID created with the same SHA from a C string", ^{
		expect(testOID).to(equal([[GTOID alloc] initWithSHACString:"f7ecd8f4404d3a388efbff6711f1bdf28ffd16a0"]));
	});
});

it(@"should keep the git_oid alive even if the object goes out of scope", ^{
	const git_oid *git_oid = NULL;

	{
		GTOID *testOID = [[GTOID alloc] initWithSHA:testSHA];
		git_oid = testOID.git_oid;
	}

	GTOID *testOID = [[GTOID alloc] initWithGitOid:git_oid];
	expect(testOID.SHA).to(equal(testSHA));
});

it(@"should return an error when initialized with an empty SHA string", ^{
	NSError *error = nil;
	GTOID *oid = [[GTOID alloc] initWithSHA:@"" error:&error];

	expect(oid).to(beNil());
	expect(error).notTo(beNil());
});

it(@"should return an error when initialized with a string that contains non-hex characters", ^{
	NSError *error = nil;
	GTOID *oid = [[GTOID alloc] initWithSHA:@"zzzzz8f4404d3a388efbff6711f1bdf28ffd16a0" error:&error];

	expect(oid).to(beNil());
	expect(error).notTo(beNil());
});

it(@"should return an error when initialized with a string shorter than 40 characters", ^{
	NSError *error = nil;
	GTOID *oid = [[GTOID alloc] initWithSHA:@"f7ecd80" error:&error];

	expect(oid).to(beNil());
	expect(error).notTo(beNil());
});

describe(@"SHA-256 IDs", ^{
	NSString *SHA256 = @"0f7ecd8086fa8f4404d3a388efbff6711f1bdf28ffd16a0d9b41d6c4fa5c2e17";

	it(@"should round-trip all 64 characters", ^{
		NSError *error = nil;
		GTOID *oid = [[GTOID alloc] initWithSHA:SHA256 error:&error];

		expect(error).to(beNil());
		expect(oid).notTo(beNil());
		expect(@(oid.git_oid->type)).to(equal(@(GIT_OID_SHA256)));
		expect(oid.SHA).to(equal(SHA256));
	});

	it(@"should not equal the SHA-1 ID made from its first 40 characters", ^{
		GTOID *oid = [[GTOID alloc] initWithSHA:SHA256];
		GTOID *truncated = [[GTOID alloc] initWithSHA:[SHA256 substringToIndex:GIT_OID_SHA1_HEXSIZE]];

		expect(truncated).notTo(beNil());
		expect(oid).notTo(equal(truncated));
	});

	it(@"should hash equal IDs equally", ^{
		GTOID *first = [[GTOID alloc] initWithSHA:SHA256];
		GTOID *second = [[GTOID alloc] initWithSHA:SHA256];

		expect(first).to(equal(second));
		expect(@(first.hash)).to(equal(@(second.hash)));
	});

	it(@"should keep 40-character IDs as SHA-1", ^{
		GTOID *oid = [[GTOID alloc] initWithSHA:testSHA];

		expect(@(oid.git_oid->type)).to(equal(@(GIT_OID_SHA1)));
		expect(oid.SHA).to(equal(testSHA));
	});
});

afterEach(^{
	[QuickSpec.current tearDown];
});

QuickSpecEnd
