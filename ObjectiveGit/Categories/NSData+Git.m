//
//  NSData+Git.m
//

#import "NSData+Git.h"
#import "NSError+Git.h"

#import "git2/blob.h"
#import "git2/errors.h"

#include <string.h>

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
		git_buf_dispose(buffer);
		*buffer = (git_buf)GIT_BUF_INIT;
		return [self data];
	}

	// Copy the bytes out of the libgit2-owned buffer, then dispose of it using
	// the current public API and reset it to the empty state. (The historical
	// `git_buf_grow` + no-copy ownership transfer was removed in libgit2 1.x.)
	NSData *data = [self dataWithBytes:buffer->ptr length:buffer->size];
	git_buf_dispose(buffer);
	*buffer = (git_buf)GIT_BUF_INIT;

	return data;
}

- (git_buf)git_buf {
	return (git_buf){ (char *)self.bytes, 0, self.length };
}

- (BOOL)git_containsNUL {
	return memchr(self.bytes, '\0', self.length) != NULL;
}

- (BOOL)git_isBinary {
	return git_blob_data_is_binary(self.bytes, self.length) > 0;
}

@end
