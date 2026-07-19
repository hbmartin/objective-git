//
//  NSDataGitSpec.m
//  ObjectiveGitFramework
//
//  Created by Justin Spahr-Summers on 2014-06-27.
//  Copyright (c) 2014 GitHub, Inc. All rights reserved.
//

@import ObjectiveGit;
@import Nimble;
@import Quick;

#import "QuickSpec+GTFixtures.h"

// This spec constructs libgit2 buffers directly to exercise `+git_dataWithBuffer:`.
// `git_buf_set` / `GIT_BUF_INIT_CONST` moved to the deprecated header in
// libgit2 1.x and have no modern equivalents; import it narrowly here to build
// test fixtures.
#import "git2/deprecated.h"

QuickSpecBegin(NSDataGit)

const void *testData = "hello world";
const size_t testDataSize = strlen(testData) + 1;

describe(@"+git_dataWithBuffer:", ^{
	__block git_buf buffer;

	beforeEach(^{
		buffer = (git_buf)GIT_BUF_INIT_CONST(NULL, 0);
		expect(@(git_buf_set(&buffer, testData, testDataSize))).to(equal(@(GIT_OK)));

		expect([NSValue valueWithPointer:buffer.ptr]).notTo(equal([NSValue valueWithPointer:NULL]));
		expect([NSValue valueWithPointer:buffer.ptr]).notTo(equal([NSValue valueWithPointer:testData]));
		expect(@(buffer.size)).to(equal(@(testDataSize)));
		expect(@(buffer.reserved)).to(beGreaterThanOrEqualTo(@(testDataSize)));
	});

	afterEach(^{
		git_buf_dispose(&buffer);
	});

	it(@"should create matching NSData", ^{
		NSData *data = [NSData git_dataWithBuffer:&buffer];
		expect(data).notTo(beNil());

		expect(@(data.length)).to(equal(@(testDataSize)));
		expect(@(memcmp(data.bytes, testData, testDataSize))).to(equal(@0));
	});

	it(@"should invalidate the buffer", ^{
		[NSData git_dataWithBuffer:&buffer];

		expect(@(buffer.size)).to(equal(@0));
		expect(@(buffer.reserved)).to(equal(@0));
		expect([NSValue valueWithPointer:buffer.ptr]).to(equal([NSValue valueWithPointer:NULL]));
	});

	it(@"should safely consume a malformed buffer with a NULL pointer", ^{
		git_buf_dispose(&buffer);
		buffer = (git_buf)GIT_BUF_INIT_CONST(NULL, 1);

		NSData *data = [NSData git_dataWithBuffer:&buffer];

		expect(data).to(equal([NSData data]));
		expect(@(buffer.size)).to(equal(@0));
		expect([NSValue valueWithPointer:buffer.ptr]).to(equal([NSValue valueWithPointer:NULL]));
	});
});

describe(@"git_buf", ^{
	__block NSData *data;

	beforeEach(^{
		data = [NSData dataWithBytes:testData length:testDataSize];
		expect(data).notTo(beNil());
	});

	it(@"should return a constant buffer of the data's bytes", ^{
		git_buf buffer = data.git_buf;
		expect([NSValue valueWithPointer:buffer.ptr]).to(equal([NSValue valueWithPointer:data.bytes]));
		expect(@(buffer.size)).to(equal(@(data.length)));
		expect(@(buffer.reserved)).to(equal(@0));
	});

	it(@"should copy and consume a borrowed buffer without freeing its NSData storage", ^{
		NSMutableData *source = [NSMutableData dataWithLength:4096];
		memset(source.mutableBytes, 0xA5, source.length);
		git_buf buffer = source.git_buf;

		NSData *copy = [NSData git_dataWithBuffer:&buffer];
		((unsigned char *)source.mutableBytes)[0] = 0x5A;

		expect(@(copy.length)).to(equal(@4096));
		expect(@(((const unsigned char *)copy.bytes)[0])).to(equal(@0xA5));
		expect(@(((const unsigned char *)source.bytes)[0])).to(equal(@0x5A));
		expect([NSValue valueWithPointer:buffer.ptr]).to(equal([NSValue valueWithPointer:NULL]));
		expect(@(buffer.size)).to(equal(@0));
	});
});

afterEach(^{
	[QuickSpec.current tearDown];
});

QuickSpecEnd
