/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <CoreGraphics/CoreGraphics.h>

#import "MTLAccessPolicy.h"

@class XCUIApplication;

NS_ASSUME_NONNULL_BEGIN

/** The result of one check of the screen */
@interface MTLForegroundState : NSObject

@property (nonatomic, readonly) MTLForegroundVerdict verdict;
/*! Set only if the verdict is "allowed" */
@property (nonatomic, copy, readonly, nullable) NSString *bundleID;
/*! The "state" word of MTL_ROUTES.md */
@property (nonatomic, copy, readonly) NSString *name;

@end

/**
 Tells whether an allowed application is in front. Every failure is a refusal.
 */
@interface MTLForegroundGuard : NSObject

- (instancetype)initWithPolicy:(MTLAccessPolicy *)policy NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/**
 Checks the screen. Tries again for a short time if the answer is "undetermined".
 */
- (MTLForegroundState *)currentState;

/**
 Checks who owns the given screen point (portrait coordinates).
 */
- (BOOL)allowsTouchAtPoint:(CGPoint)point forState:(MTLForegroundState *)state;

/**
 The allowed application a system alert belongs to: the only one which runs in the foreground and is named by the
 text of the alert. nil if there is none, or if an application which is not allowed is active.
 */
- (nullable XCUIApplication *)applicationForSystemAlertText:(nullable NSString *)text;

/**
 A handle on an application, without the wait for idle state.
 */
+ (XCUIApplication *)applicationWithBundleID:(NSString *)bundleID;

@end

NS_ASSUME_NONNULL_END
