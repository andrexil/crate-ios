// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#import <Foundation/Foundation.h>
#import <stdint.h>
#import <string.h>

extern void crate_perform_coordinated(uintptr_t callback);

// The Go file server has already opened the directory. If a provider moves an
// item while arranging access, ask the client to retry rather than operating
// on an old path. All file operations still go through the confined root.
int crate_coordinate(const char *root, const char *source, const char *destination,
                     const char *method, uintptr_t callback) {
    @autoreleasepool {
        NSURL *base = [NSURL fileURLWithPath:@(root) isDirectory:YES];
        NSURL *from = strcmp(source, ".") == 0 ? base : [base URLByAppendingPathComponent:@(source)];
        NSURL *to = destination[0] ? [base URLByAppendingPathComponent:@(destination)] : nil;
        NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        __block BOOL performed = NO;
        BOOL move = strcmp(method, "MOVE") == 0;
        void (^access)(NSURL *, NSURL *) = ^(NSURL *actualFrom, NSURL *actualTo) {
            if (![actualFrom.standardizedURL.path isEqual:from.standardizedURL.path]) return;
            if (to && ![actualTo.standardizedURL.path isEqual:to.standardizedURL.path]) return;
            NSFileManager *files = NSFileManager.defaultManager;
            BOOL hadSource = move && [files fileExistsAtPath:actualFrom.path];
            crate_perform_coordinated(callback);
            if (hadSource && ![files fileExistsAtPath:actualFrom.path] && [files fileExistsAtPath:actualTo.path]) {
                [coordinator itemAtURL:actualFrom didMoveToURL:actualTo];
            }
            performed = YES;
        };
        if (to && move) {
            [coordinator coordinateWritingItemAtURL:from options:NSFileCoordinatorWritingForMoving
                                   writingItemAtURL:to options:NSFileCoordinatorWritingForReplacing
                                              error:NULL byAccessor:access];
        } else if (to) {
            [coordinator coordinateReadingItemAtURL:from options:0 writingItemAtURL:to
                                            options:NSFileCoordinatorWritingForReplacing error:NULL byAccessor:access];
        } else if (strcmp(method, "DELETE") == 0 || strcmp(method, "PUT") == 0 ||
                   strcmp(method, "MKCOL") == 0 || strcmp(method, "PROPPATCH") == 0 ||
                   strcmp(method, "LOCK") == 0) {
            NSFileCoordinatorWritingOptions options = strcmp(method, "DELETE") == 0
                ? NSFileCoordinatorWritingForDeleting : 0;
            [coordinator coordinateWritingItemAtURL:from options:options error:NULL
                                        byAccessor:^(NSURL *url) { access(url, nil); }];
        } else {
            [coordinator coordinateReadingItemAtURL:from options:0 error:NULL
                                         byAccessor:^(NSURL *url) { access(url, nil); }];
        }
#if !__has_feature(objc_arc)
        [coordinator release];
#endif
        return performed;
    }
}
