/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** What is in front of the screen. The zero value is a refusal, and only "allowed" is not one. */
typedef NS_ENUM(NSInteger, MTLForegroundVerdict) {
  MTLForegroundVerdictUndetermined = 0,
  MTLForegroundVerdictNotAllowed = 1,
  MTLForegroundVerdictAllowed = 2,
  MTLForegroundVerdictNotPortrait = 3,
};

/** One reading of the processes on screen. Process ids are 0 when unknown. */
@interface MTLForegroundObservation : NSObject

/*! SpringBoard */
@property (nonatomic) int systemPID;
/*! The runner itself. It may be listed as active, but shows nothing */
@property (nonatomic) int runnerPID;
/*! Owner of the main detection point */
@property (nonatomic) int frontPID;
/*! Whether the application in front is in portrait and fills the screen */
@property (nonatomic) BOOL isPortrait;
/*! Active applications. A bundle id which cannot be resolved is "unknown" */
@property (nonatomic, copy) NSDictionary<NSNumber *, NSString *> *activeBundleIDs;
/*! Owners of all the points of the grid. 0 stands for a failed lookup */
@property (nonatomic, copy) NSArray<NSNumber *> *pointPIDs;
/*! Bundle ids of the owners which are not active applications. Nothing, or "unknown", if not resolved */
@property (nonatomic, copy) NSDictionary<NSNumber *, NSString *> *ownerBundleIDs;

@end

/**
 The session token and the list of allowed bundle ids, with the decisions that only need plain data.
 Whatever is not positively identified is refused. Immutable, so it can be used from any queue.
 */
@interface MTLAccessPolicy : NSObject

/** The only applications that may be launched, read or touched */
@property (nonatomic, copy, readonly) NSSet<NSString *> *allowedBundleIDs;

/** Screenshots hold everything on screen, so they need MTL_ALLOW_SCREENSHOTS=1 */
@property (nonatomic, readonly) BOOL allowsScreenshots;

/**
 The only process, besides the application in front, which may own a part of the screen: the system keyboard.
 */
@property (class, nonatomic, copy, readonly) NSString *keyboardBundleID;

/**
 Builds the policy from MTL_TOKEN, MTL_ALLOWED_BUNDLES and MTL_ALLOW_SCREENSHOTS.

 @return nil if any of them is missing or invalid. Only the last one is optional
 */
+ (nullable instancetype)policyWithEnvironment:(NSDictionary<NSString *, NSString *> *)environment;

/**
 Same as above with the process environment, from which the token is then removed.
 */
+ (nullable instancetype)policyByConsumingProcessEnvironment;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/**
 Checks the value of an Authorization header. The token comparison takes a constant time.
 */
- (BOOL)isAuthorizedWithHeaderValue:(nullable NSString *)value;

/**
 Proves to a client that this server knows the token, without revealing it.

 @param challenge 64 lowercase hexadecimal characters chosen by the client
 @return HMAC-SHA256 of "mtl-runner-proof:" and the challenge, in hexadecimal. nil for any other challenge
 */
- (nullable NSString *)proofForChallenge:(nullable NSString *)challenge;

/**
 Exact, case-sensitive lookup.
 */
- (BOOL)allowsBundleID:(nullable NSString *)bundleID;

#pragma mark - Foreground

/**
 Decides whether an allowed application is in front, alone with the keyboard.

 @param bundleID Set to the bundle id of that application if, and only if, the verdict is "allowed"
 @param processIdentifier Set to its process id, in the same case only
 */
- (MTLForegroundVerdict)verdictForObservation:(MTLForegroundObservation *)observation
                                     bundleID:(NSString * _Nullable * _Nullable)bundleID
                            processIdentifier:(nullable int *)processIdentifier;

/**
 The bundle ids of the owners of the points, sorted. Only meaningful for an allowed observation.
 */
+ (NSArray<NSString *> *)ownersInObservation:(MTLForegroundObservation *)observation;

/**
 Whether all the points belong to the given process. NO for an empty list.
 */
+ (BOOL)areAllOwners:(NSArray<NSNumber *> *)owners equalToPID:(int)processIdentifier;

#pragma mark - Geometry, in points and in portrait

/**
 Points which cover the screen below the status bar, at most 44 points apart.
 */
+ (NSArray<NSValue *> *)gridForScreenSize:(CGSize)size;

/**
 Points of the segment, both ends included, at most 20 points apart.
 */
+ (NSArray<NSValue *> *)pathFromPoint:(CGPoint)start toPoint:(CGPoint)end;

/** Whether the point is inside the screen and outside the strip of the status bar and of the Dynamic Island. */
+ (BOOL)allowsTapAtPoint:(CGPoint)point screenSize:(CGSize)size;

/** Whether the point can start or end a drag: system gestures start from the top and bottom edges. */
+ (BOOL)allowsDragAtPoint:(CGPoint)point screenSize:(CGSize)size;

/** The part of the screen which is never returned: clock, Dynamic Island, live activities. */
+ (CGRect)maskedRectForScreenSize:(CGSize)size;

#pragma mark - Labels

/**
 Whether a label looks like the paste or autofill command of iOS. These give access to data of other applications.
 */
+ (BOOL)isPasteLabel:(nullable NSString *)label;

/**
 Whether a button of a system alert refuses or closes it. Exact labels only: everything else may grant something.
 */
+ (BOOL)isRefusalLabel:(nullable NSString *)label;

/**
 The application a system alert belongs to, or nil if it cannot be told.

 @param foregroundNames The allowed applications which run in the foreground, with their display names
 @param text The text of the alert, title first
 */
- (nullable NSString *)bundleIDForSystemAlertText:(nullable NSString *)text
                                      observation:(MTLForegroundObservation *)observation
                                  foregroundNames:(NSDictionary<NSString *, NSString *> *)foregroundNames;

/**
 Whether the text may be typed: printable characters, new lines, tabs and deletions.
 */
+ (BOOL)allowsTypingText:(NSString *)text;

@end

NS_ASSUME_NONNULL_END
