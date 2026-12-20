/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "MTLAccessPolicy.h"

#include <stdlib.h>
#include <string.h>

static NSString *const MTLTokenVariable = @"MTL_TOKEN";
static NSString *const MTLAllowedBundlesVariable = @"MTL_ALLOWED_BUNDLES";
static NSString *const MTLAuthorizationPrefix = @"Bearer ";
static NSString *const MTLWebContentBundleID = @"com.apple.WebKit.WebContent";
static const NSUInteger MTLTokenLength = 64;
static const NSUInteger MTLMaxBundleIDLength = 155;

static BOOL MTLMatches(NSString *value, NSString *pattern)
{
  NSString *anchored = [NSString stringWithFormat:@"\\A(?:%@)\\z", pattern];
  return NSNotFound != [value rangeOfString:anchored options:NSRegularExpressionSearch].location;
}

static BOOL MTLIsValidBundleID(NSString *value)
{
  return value.length <= MTLMaxBundleIDLength
    && MTLMatches(value, @"[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+")
    && ![value.lowercaseString hasPrefix:@"com.apple."];
}

@implementation MTLForegroundObservation

- (instancetype)init
{
  if ((self = [super init])) {
    _activeBundleIDs = @{};
    _otherPointPIDs = @[];
  }
  return self;
}

@end

@interface MTLAccessPolicy ()
@property (nonatomic, copy, readonly) NSData *expectedHeader;
@property (nonatomic, copy, readonly) NSSet<NSString *> *allowedBundleIDs;
@end

@implementation MTLAccessPolicy

+ (instancetype)policyWithEnvironment:(NSDictionary<NSString *, NSString *> *)environment
{
  NSString *token = environment[MTLTokenVariable];
  if (nil == token || MTLTokenLength != token.length || !MTLMatches(token, @"[0-9A-Fa-f]+")) {
    return nil;
  }
  NSString *list = environment[MTLAllowedBundlesVariable];
  if (nil == list || 0 == list.length) {
    return nil;
  }
  NSArray<NSString *> *bundleIDs = [list componentsSeparatedByString:@","];
  for (NSString *bundleID in bundleIDs) {
    if (!MTLIsValidBundleID(bundleID)) {
      return nil;
    }
  }
  return [[self alloc] initWithToken:token bundleIDs:bundleIDs];
}

+ (instancetype)policyByConsumingProcessEnvironment
{
  MTLAccessPolicy *policy = [self policyWithEnvironment:NSProcessInfo.processInfo.environment];
  unsetenv("MTL_TOKEN");
  return policy;
}

- (instancetype)initWithToken:(NSString *)token bundleIDs:(NSArray<NSString *> *)bundleIDs
{
  if ((self = [super init])) {
    NSString *header = [MTLAuthorizationPrefix stringByAppendingString:token];
    _expectedHeader = (NSData * _Nonnull)[header dataUsingEncoding:NSUTF8StringEncoding];
    _allowedBundleIDs = [NSSet setWithArray:bundleIDs];
  }
  return self;
}

- (BOOL)isAuthorizedWithHeaderValue:(NSString *)value
{
  NSData *actual = [value dataUsingEncoding:NSUTF8StringEncoding];
  NSData *expected = self.expectedHeader;
  // The length is public: it is written in MTL_ROUTES.md.
  if (nil == actual || actual.length != expected.length) {
    return NO;
  }
  return 0 == timingsafe_bcmp(actual.bytes, expected.bytes, expected.length);
}

- (BOOL)allowsBundleID:(NSString *)bundleID
{
  return nil != bundleID && [self.allowedBundleIDs containsObject:(NSString * _Nonnull)bundleID];
}

- (MTLForegroundVerdict)verdictForObservation:(MTLForegroundObservation *)observation
                                     bundleID:(NSString **)bundleID
                            processIdentifier:(int *)processIdentifier
{
  int systemPID = observation.systemPID;
  int frontPID = observation.frontPID;
  if (systemPID <= 0 || frontPID <= 0) {
    return MTLForegroundVerdictUndetermined;
  }
  if (frontPID == systemPID) {
    return MTLForegroundVerdictNotAllowed;
  }

  NSDictionary<NSNumber *, NSString *> *applications = [self.class applicationsInObservation:observation];
  if (nil == applications[@(frontPID)]) {
    // The web content process is not an application. It can only belong to the single active one.
    if (![observation.frontOwnerBundleID isEqualToString:MTLWebContentBundleID] || 1 != applications.count) {
      return MTLForegroundVerdictUndetermined;
    }
    frontPID = applications.allKeys.firstObject.intValue;
  }
  NSString *frontBundleID = applications[@(frontPID)];
  if (![self allowsBundleID:frontBundleID]) {
    return nil == frontBundleID || !MTLMatches((NSString * _Nonnull)frontBundleID, @".*\\..*")
      ? MTLForegroundVerdictUndetermined
      : MTLForegroundVerdictNotAllowed;
  }

  for (NSNumber *pid in observation.otherPointPIDs) {
    if (pid.intValue <= 0) {
      return MTLForegroundVerdictUndetermined;
    }
    if (pid.intValue == systemPID) {
      return MTLForegroundVerdictNotAllowed;
    }
    NSString *otherBundleID = applications[pid];
    if (nil != otherBundleID && ![self allowsBundleID:otherBundleID]) {
      return MTLForegroundVerdictNotAllowed;
    }
  }

  if (NULL != bundleID) {
    *bundleID = frontBundleID;
  }
  if (NULL != processIdentifier) {
    *processIdentifier = frontPID;
  }
  return MTLForegroundVerdictAllowed;
}

- (NSString *)systemAlertBundleIDForObservation:(MTLForegroundObservation *)observation
{
  if (observation.systemPID <= 0) {
    return nil;
  }
  NSDictionary<NSNumber *, NSString *> *applications = [self.class applicationsInObservation:observation];
  if (1 != applications.count) {
    return nil;
  }
  NSString *bundleID = applications.allValues.firstObject;
  return [self allowsBundleID:bundleID] ? bundleID : nil;
}

+ (BOOL)allowsTouchOwnedByPID:(int)ownerPID
            forApplicationPID:(int)applicationPID
                  observation:(MTLForegroundObservation *)observation
{
  if (ownerPID <= 0 || applicationPID <= 0 || observation.systemPID <= 0 || ownerPID == observation.systemPID) {
    return NO;
  }
  // Processes which are not applications draw inside the one in front: the keyboard, web content.
  return ownerPID == applicationPID || nil == [self applicationsInObservation:observation][@(ownerPID)];
}

+ (BOOL)alertText:(NSString *)text namesApplication:(NSString *)name
{
  if (nil == text || nil == name || name.length < 2) {
    return NO;
  }
  NSString *haystack = (NSString * _Nonnull)text;
  NSString *needle = (NSString * _Nonnull)name;
  NSCharacterSet *wordCharacters = NSCharacterSet.alphanumericCharacterSet;
  NSRange searchRange = NSMakeRange(0, haystack.length);
  while (searchRange.length > 0) {
    NSRange range = [haystack rangeOfString:needle options:NSLiteralSearch range:searchRange];
    if (NSNotFound == range.location) {
      return NO;
    }
    NSUInteger end = NSMaxRange(range);
    BOOL startsWord = 0 == range.location
      || ![wordCharacters characterIsMember:[haystack characterAtIndex:range.location - 1]];
    BOOL endsWord = end == haystack.length
      || ![wordCharacters characterIsMember:[haystack characterAtIndex:end]];
    if (startsWord && endsWord) {
      return YES;
    }
    searchRange = NSMakeRange(range.location + 1, haystack.length - range.location - 1);
  }
  return NO;
}

#pragma mark - Helpers

// Active applications without SpringBoard.
+ (NSDictionary<NSNumber *, NSString *> *)applicationsInObservation:(MTLForegroundObservation *)observation
{
  NSMutableDictionary<NSNumber *, NSString *> *result = observation.activeBundleIDs.mutableCopy;
  [result removeObjectForKey:@(observation.systemPID)];
  return result.copy;
}

@end
