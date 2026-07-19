//
//  NSData+Git.m
//

#import "NSData+Git.h"
#import "NSError+Git.h"

#import "git2/blob.h"
#import "git2/errors.h"

#include <string.h>

// Libgit2-owned output buffers carry their allocation size in `reserved`.
// Buffers created by `-git_buf` (and legacy constant buffers) leave it at zero
// to identify a borrowed pointer that must not be passed to git_buf_dispose().
static void GTConsumeBuffer(git_buf *buffer) {
	if (buffer->reserved > 0) {
		git_buf_dispose(buffer);
	}

	*buffer = (git_buf)GIT_BUF_INIT;
}

@implementation NSData (Git)

+ (NSData *)git_dataWithOid:(git_oid *)oid {
    return [NSData dataWithBytes:oid length:sizeof(git_oid)];
}

- (BOOL)git_getOid:(git_oid *)oid error:(NSError **)error {
    if ([self length] != sizeof(git_oid)) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:GTGitErrorDomain 
                                         code:GIT_ERROR_INVALID
                                     userInfo:
                      [NSDictionary dictionaryWithObject:@"can't extract oid from data of incorrect length" 
                                                  forKey:NSLocalizedDescriptionKey]];
        }
        return NO;
    }
    
    [self getBytes:oid length:sizeof(git_oid)];
    return YES;
}

+ (instancetype)git_dataWithBuffer:(git_buf *)buffer {
	NSCParameterAssert(buffer != NULL);

	if (buffer->ptr == NULL || buffer->size == 0) {
		GTConsumeBuffer(buffer);
		return [self data];
	}

	// Copy before consuming the buffer so this works for both libgit2-owned
	// output and the borrowed view returned by -git_buf.
	NSData *data = [self dataWithBytes:buffer->ptr length:buffer->size];
	GTConsumeBuffer(buffer);

	return data;
}

- (git_buf)git_buf {
	return (git_buf){ (char *)self.bytes, 0, self.length };
}

- (BOOL)git_containsNUL {
	// Empty NSData may report NULL bytes, which memchr must never receive.
	const void *bytes = self.bytes;
	if (bytes == NULL || self.length == 0) return NO;
	return memchr(bytes, '\0', self.length) != NULL;
}

- (BOOL)git_isBinary {
	return git_blob_data_is_binary(self.bytes, self.length) > 0;
}

@end
