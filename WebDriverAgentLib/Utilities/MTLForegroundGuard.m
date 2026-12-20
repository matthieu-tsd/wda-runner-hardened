/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "MTLForegroundGuard.h"

#import <UIKit/UIKit.h>
#import <notify.h>
#import <unistd.h>

#import "FBActiveAppDetectionPoint.h"
#import "FBLogger.h"
#import "FBXCAXClientProxy.h"
#import "FBXCAccessibilityElement.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIApplication+FBQuiescence.h"
#import "XCUIApplication.h"

static const NSUInteger MTLMaxAttempts = 3;
static const NSTimeInterval MTLRetryDelay = 0.2;

@interface MTLForegroundState ()
@property (nonatomic, readwrite) MTLForegroundVerdict verdict;
@property (nonatomic, copy, readwrite, nullable) NSString *bundleID;
@property (nonatomic) int processIdentifier;
@property (nonatomic, nullable) MTLForegroundObservation *observation;
@end

@implementation MTLForegroundState

- (NSString *)name
{
  if (MTLForegroundVerdictAllowed == self.verdict) {
    return @"allowed";
  }
  return MTLForegroundVerdictNotAllowed == self.verdict ? @"not allowed" : @"undetermined";
}

@end

@interface MTLForegroundGuard ()
@property (nonatomic, readonly) MTLAccessPolicy *policy;
@end

@implementation MTLForegroundGuard

- (instancetype)initWithPolicy:(MTLAccessPolicy *)policy
{
  if ((self = [super init])) {
    _policy = policy;
  }
  return self;
}

- (MTLForegroundState *)currentState
{
  MTLForegroundState *state = [self evaluate];
  for (NSUInteger attempt = 1; attempt < MTLMaxAttempts && MTLForegroundVerdictUndetermined == state.verdict; attempt++) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:MTLRetryDelay]];
    state = [self evaluate];
  }
  return state;
}

- (MTLForegroundState *)evaluate
{
  MTLForegroundState *state = [MTLForegroundState new];
  @try {
    BOOL isLocked = YES;
    if (![self.class readLockState:&isLocked]) {
      return state;
    }
    if (isLocked) {
      state.verdict = MTLForegroundVerdictNotAllowed;
      return state;
    }

    CGSize size = UIScreen.mainScreen.bounds.size;
    CGFloat margin = MIN(size.width, size.height) * (CGFloat)0.2;
    MTLForegroundObservation *observation = [self.class observationOfActiveApplications];
    id<FBXCAccessibilityElement> front = [FBActiveAppDetectionPoint axElementWithPoint:CGPointMake(margin, margin)];
    observation.frontPID = nil == front ? 0 : front.processIdentifier;
    if (nil != front && nil == observation.activeBundleIDs[@(front.processIdentifier)]) {
      observation.frontOwnerBundleID = [XCUIApplication fb_appsInfoWithAxElements:@[front]].firstObject[@"bundleId"];
    }
    observation.otherPointPIDs = @[
      @([self.class ownerOfPoint:CGPointMake(size.width / 2, size.height / 2)]),
      @([self.class ownerOfPoint:CGPointMake(size.width / 2, size.height * (CGFloat)0.8)]),
    ];

    NSString *bundleID = nil;
    int processIdentifier = 0;
    MTLForegroundVerdict verdict = [self.policy verdictForObservation:observation
                                                             bundleID:&bundleID
                                                    processIdentifier:&processIdentifier];
    state.observation = observation;
    state.bundleID = bundleID;
    state.processIdentifier = processIdentifier;
    state.verdict = verdict;
    return state;
  } @catch (NSException *e) {
    [FBLogger log:@"The application in front cannot be determined"];
    return [MTLForegroundState new];
  }
}

- (BOOL)allowsTouchAtPoint:(CGPoint)point forState:(MTLForegroundState *)state
{
  MTLForegroundObservation *observation = state.observation;
  if (nil == observation || MTLForegroundVerdictAllowed != state.verdict) {
    return NO;
  }
  return [MTLAccessPolicy allowsTouchOwnedByPID:[self.class ownerOfPoint:point]
                              forApplicationPID:state.processIdentifier
                                    observation:(MTLForegroundObservation * _Nonnull)observation];
}

- (XCUIApplication *)applicationForSystemAlertText:(NSString *)text
{
  BOOL isLocked = YES;
  if (![self.class readLockState:&isLocked] || isLocked) {
    return nil;
  }
  MTLForegroundObservation *observation = [self.class observationOfActiveApplications];
  // The runner itself may be listed. It shows nothing.
  NSMutableDictionary<NSNumber *, NSString *> *activeBundleIDs = observation.activeBundleIDs.mutableCopy;
  [activeBundleIDs removeObjectForKey:@(getpid())];
  observation.activeBundleIDs = activeBundleIDs;
  if (![self.policy allowsSystemAlertForObservation:observation]) {
    [FBLogger log:@"System alert refused: another application is active"];
    return nil;
  }

  BOOL isOneInForeground = NO;
  NSMutableArray<XCUIApplication *> *matches = [NSMutableArray array];
  for (NSString *bundleID in self.policy.allowedBundleIDs) {
    XCUIApplication *application = [self.class applicationWithBundleID:bundleID];
    if (XCUIApplicationStateRunningForeground != application.state) {
      continue;
    }
    isOneInForeground = YES;
    if ([MTLAccessPolicy alertText:text namesApplication:application.label]) {
      [matches addObject:application];
    }
  }
  if (1 == matches.count) {
    return matches.firstObject;
  }
  [FBLogger log:isOneInForeground
    ? @"System alert refused: it does not name the allowed application in the foreground"
    : @"System alert refused: no allowed application is in the foreground"];
  return nil;
}

+ (XCUIApplication *)applicationWithBundleID:(NSString *)bundleID
{
  XCUIApplication *application = [[XCUIApplication alloc] initWithBundleIdentifier:bundleID];
  application.fb_shouldWaitForQuiescence = NO;
  return application;
}

#pragma mark - Helpers

+ (MTLForegroundObservation *)observationOfActiveApplications
{
  MTLForegroundObservation *observation = [MTLForegroundObservation new];
  observation.systemPID = [FBXCAXClientProxy.sharedClient systemApplication].processIdentifier;
  NSMutableDictionary<NSNumber *, NSString *> *activeBundleIDs = [NSMutableDictionary dictionary];
  for (NSDictionary<NSString *, id> *info in [XCUIApplication fb_activeAppsInfo]) {
    activeBundleIDs[(NSNumber *)info[@"pid"]] = (NSString *)info[@"bundleId"];
  }
  observation.activeBundleIDs = activeBundleIDs;
  return observation;
}

+ (int)ownerOfPoint:(CGPoint)point
{
  id<FBXCAccessibilityElement> element = [FBActiveAppDetectionPoint axElementWithPoint:point];
  return nil == element ? 0 : element.processIdentifier;
}

// Read each time: the copy kept by XCUIDevice+FBHelpers only changes on the next notification.
+ (BOOL)readLockState:(BOOL *)isLocked
{
  static int token = NOTIFY_TOKEN_INVALID;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    if (NOTIFY_STATUS_OK != notify_register_check("com.apple.springboard.lockstate", &token)) {
      token = NOTIFY_TOKEN_INVALID;
    }
  });
  uint64_t state = 1;
  if (NOTIFY_TOKEN_INVALID == token || NOTIFY_STATUS_OK != notify_get_state(token, &state)) {
    return NO;
  }
  *isLocked = 0 != state;
  return YES;
}

@end
