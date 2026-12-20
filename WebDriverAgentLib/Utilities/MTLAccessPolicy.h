/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** What is in front of the screen. The zero value is a refusal. */
typedef NS_ENUM(NSInteger, MTLForegroundVerdict) {
  MTLForegroundVerdictUndetermined = 0,
  MTLForegroundVerdictNotAllowed = 1,
  MTLForegroundVerdictAllowed = 2,
};

/** One reading of the processes on screen. Process ids are 0 when unknown. */
@interface MTLForegroundObservation : NSObject

/*! SpringBoard */
@property (nonatomic) int systemPID;
/*! Owner of the main detection point */
@property (nonatomic) int frontPID;
/*! Bundle id of that owner, or nil if it cannot be resolved */
@property (nonatomic, copy, nullable) NSString *frontOwnerBundleID;
/*! Active applications. The value is "unknown" if the bundle id cannot be resolved */
@property (nonatomic, copy) NSDictionary<NSNumber *, NSString *> *activeBundleIDs;
/*! Owners of the other checked points. 0 stands for a failed lookup */
@property (nonatomic, copy) NSArray<NSNumber *> *otherPointPIDs;

@end

/**
 The session token and the list of allowed bundle ids, with the decisions that only need plain data.
 Immutable, so it can be used from any queue.
 */
@interface MTLAccessPolicy : NSObject

/** The only applications that may be launched, read or touched */
@property (nonatomic, copy, readonly) NSSet<NSString *> *allowedBundleIDs;

/**
 Builds the policy from MTL_TOKEN and MTL_ALLOWED_BUNDLES.

 @return nil if any of them is missing or invalid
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
 Exact, case-sensitive lookup.
 */
- (BOOL)allowsBundleID:(nullable NSString *)bundleID;

/**
 Decides whether an allowed application is in front.

 @param bundleID Set to the bundle id of that application if, and only if, the verdict is "allowed"
 @param processIdentifier Set to its process id, in the same case only
 */
- (MTLForegroundVerdict)verdictForObservation:(MTLForegroundObservation *)observation
                                     bundleID:(NSString * _Nullable * _Nullable)bundleID
                            processIdentifier:(nullable int *)processIdentifier;

/**
 Whether a system alert may be considered at all: NO as soon as an application which is not allowed,
 or not identified, is active. The list may be empty: iOS can drop the application under the alert from it.
 */
- (BOOL)allowsSystemAlertForObservation:(MTLForegroundObservation *)observation;

/**
 Whether a touch at a point owned by the given process goes to the application in front.
 */
+ (BOOL)allowsTouchOwnedByPID:(int)ownerPID
            forApplicationPID:(int)applicationPID
                  observation:(MTLForegroundObservation *)observation;

/**
 Whether the alert text contains the application name as a whole word.
 */
+ (BOOL)alertText:(nullable NSString *)text namesApplication:(nullable NSString *)name;

@end

NS_ASSUME_NONNULL_END
