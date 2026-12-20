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
/*! 0 unless the verdict is "allowed" */
@property (nonatomic, readonly) int processIdentifier;
/*! Bundle ids of everything seen on screen. Empty unless the verdict is "allowed" */
@property (nonatomic, copy, readonly) NSArray<NSString *> *owners;
/*! The "state" word of MTL_ROUTES.md */
@property (nonatomic, copy, readonly) NSString *name;

/** Whether both states are allowed, with the same process of the same application. */
- (BOOL)isSameApplicationAsState:(MTLForegroundState *)state;

@end

/**
 Tells whether an allowed application is in front, alone with the keyboard. Every failure is a refusal.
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
 Whether all the points, and the main detection point, belong to the application of an allowed state right now.
 The keyboard does not count: it has shortcuts to the pasteboard and to the saved passwords.
 */
- (BOOL)allowsTouchAtPoints:(NSArray<NSValue *> *)points forState:(MTLForegroundState *)state;

/**
 Whether nothing under the point looks like a paste or autofill command. NO if it cannot be read.
 */
- (BOOL)isFreeOfPasteAtPoint:(CGPoint)point application:(XCUIApplication *)application;

/**
 Whether the point belongs to the given process right now, with the screen unlocked.
 */
+ (BOOL)isPoint:(CGPoint)point ownedByPID:(int)processIdentifier;

/**
 The allowed application a system alert belongs to: the only one which runs in the foreground, if iOS names it first
 in the alert. nil if it cannot be told.
 */
- (nullable XCUIApplication *)applicationForSystemAlertText:(nullable NSString *)text;

/**
 A handle on an application, without the wait for idle state.
 */
+ (XCUIApplication *)applicationWithBundleID:(NSString *)bundleID;

/** The size of the screen in portrait. */
+ (CGSize)screenSize;

@end

NS_ASSUME_NONNULL_END
