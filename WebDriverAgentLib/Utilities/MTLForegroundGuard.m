/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "MTLForegroundGuard.h"

#import <UIKit/UIKit.h>
#import <notify.h>
#import <unistd.h>

#import "FBLogger.h"
#import "FBXCAXClientProxy.h"
#import "FBXCAccessibilityElement.h"
#import "FBXCElementSnapshot.h"
#import "FBXCTestDaemonsProxy.h"
#import "XCTMessagingChannel_RunnerToDaemon-Protocol.h"
#import "XCTestPrivateSymbols.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIApplication+FBQuiescence.h"
#import "XCUIApplication.h"
#import "XCUIElement+FBUtilities.h"

static const NSUInteger MTLMaxAttempts = 3;
static const NSTimeInterval MTLRetryDelay = 0.2;
static const NSTimeInterval MTLHitTestTimeout = 5.;
// A finger covers more than one point.
static const CGFloat MTLTouchRadius = 6;

@interface MTLForegroundState ()
@property (nonatomic, readwrite) MTLForegroundVerdict verdict;
@property (nonatomic, copy, readwrite, nullable) NSString *bundleID;
@property (nonatomic, readwrite) int processIdentifier;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *owners;
@end

@implementation MTLForegroundState

- (instancetype)init
{
  if ((self = [super init])) {
    _owners = @[];
  }
  return self;
}

- (NSString *)name
{
  if (MTLForegroundVerdictAllowed == self.verdict) {
    return @"allowed";
  }
  if (MTLForegroundVerdictNotPortrait == self.verdict) {
    return @"not portrait";
  }
  return MTLForegroundVerdictNotAllowed == self.verdict ? @"not allowed" : @"undetermined";
}

- (BOOL)isSameApplicationAsState:(MTLForegroundState *)state
{
  NSString *bundleID = state.bundleID;
  return MTLForegroundVerdictAllowed == self.verdict && MTLForegroundVerdictAllowed == state.verdict
    && nil != bundleID && [self.bundleID isEqualToString:(NSString * _Nonnull)bundleID]
    && self.processIdentifier > 0 && self.processIdentifier == state.processIdentifier;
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

    MTLForegroundObservation *observation = [self.class observationOfActiveApplications];
    NSMutableArray<NSValue *> *points = [NSMutableArray arrayWithObject:[self.class frontPoint]];
    [points addObjectsFromArray:[MTLAccessPolicy gridForScreenSize:[self.class screenSize]]];
    NSArray *elements = [self.class elementsAtPoints:points];
    NSArray<NSNumber *> *owners = [self.class ownersOfElements:elements];
    observation.frontPID = owners.firstObject.intValue;
    observation.pointPIDs = owners;
    observation.ownerBundleIDs = [self.class bundleIDsOfElements:elements except:observation.activeBundleIDs];

    NSString *frontBundleID = observation.activeBundleIDs[@(observation.frontPID)];
    if ([self.policy allowsBundleID:frontBundleID]) {
      XCUIApplication *application = [self.class applicationWithBundleID:(NSString * _Nonnull)frontBundleID];
      observation.isPortrait = [self.class isPortraitApplication:application];
    }

    NSString *bundleID = nil;
    int processIdentifier = 0;
    state.verdict = [self.policy verdictForObservation:observation
                                              bundleID:&bundleID
                                     processIdentifier:&processIdentifier];
    state.bundleID = bundleID;
    state.processIdentifier = processIdentifier;
    if (MTLForegroundVerdictAllowed == state.verdict) {
      state.owners = [MTLAccessPolicy ownersInObservation:observation];
    } else {
      [self.class logOwnersOfObservation:observation points:points];
    }
    return state;
  } @catch (NSException *e) {
    [FBLogger log:@"The application in front cannot be determined"];
    return [MTLForegroundState new];
  }
}

- (BOOL)allowsTouchAtPoints:(NSArray<NSValue *> *)points forState:(MTLForegroundState *)state
{
  if (MTLForegroundVerdictAllowed != state.verdict || 0 == points.count) {
    return NO;
  }
  NSArray<NSNumber *> *owners = [self.class ownersOfUnlockedPoints:[points arrayByAddingObject:[self.class frontPoint]]];
  return [MTLAccessPolicy areAllOwners:owners equalToPID:state.processIdentifier];
}

- (BOOL)isFreeOfPasteAtPoint:(CGPoint)point application:(XCUIApplication *)application
{
  // The element which gets the touch: the snapshot of the application can be cut below a given depth.
  id element = [self.class elementsAtPoints:@[[NSValue valueWithCGPoint:point]]].firstObject;
  if (nil == element || element == NSNull.null) {
    return NO;
  }
  NSError *error;
  id<FBXCElementSnapshot> target = [FBXCAXClientProxy.sharedClient snapshotForElement:element
                                                                           attributes:FBStandardAttributeNames()
                                                                              inDepth:NO
                                                                                error:&error];
  id<FBXCElementSnapshot> tree = [application fb_standardSnapshot];
  if (nil == target || nil == tree || [self.class isPasteSnapshot:target]) {
    return NO;
  }
  __block BOOL isFree = YES;
  [tree enumerateDescendantsUsingBlock:^(id<FBXCElementSnapshot> snapshot) {
    if (isFree && CGRectContainsPoint(CGRectInset(snapshot.frame, -MTLTouchRadius, -MTLTouchRadius), point)
        && [self.class isPasteSnapshot:snapshot]) {
      isFree = NO;
    }
  }];
  return isFree;
}

+ (BOOL)isPoint:(CGPoint)point ownedByPID:(int)processIdentifier
{
  return [MTLAccessPolicy areAllOwners:[self ownersOfUnlockedPoints:@[[NSValue valueWithCGPoint:point]]]
                            equalToPID:processIdentifier];
}

- (XCUIApplication *)applicationForSystemAlertText:(NSString *)text
{
  BOOL isLocked = YES;
  if (![self.class readLockState:&isLocked] || isLocked) {
    return nil;
  }
  MTLForegroundObservation *observation = [self.class observationOfActiveApplications];
  NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
  for (NSString *bundleID in self.policy.allowedBundleIDs) {
    XCUIApplication *application = [self.class applicationWithBundleID:bundleID];
    if (XCUIApplicationStateRunningForeground == application.state) {
      names[bundleID] = application.label ?: @"";
    }
  }
  NSString *bundleID = [self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:names];
  if (nil == bundleID) {
    [FBLogger log:@"System alert refused: it cannot be attributed to the allowed application in front"];
    return nil;
  }
  XCUIApplication *application = [self.class applicationWithBundleID:(NSString * _Nonnull)bundleID];
  return [self.class isPortraitApplication:application] ? application : nil;
}

+ (XCUIApplication *)applicationWithBundleID:(NSString *)bundleID
{
  XCUIApplication *application = [[XCUIApplication alloc] initWithBundleIdentifier:bundleID];
  application.fb_shouldWaitForQuiescence = NO;
  return application;
}

// The screen in portrait, in points. UIKit is not asked: the host of the runner has no launch screen and
// gets a letterboxed screen. SpringBoard covers the whole screen; a frame which does not look like a phone gives
// an empty size, so that every check fails.
+ (CGSize)screenSize
{
  static CGSize known = {0, 0};
  @synchronized (self) {
    if (known.width > 0) {
      return known;
    }
  }
  CGRect frame = XCUIApplication.fb_systemApplication.frame;
  CGFloat width = MIN(frame.size.width, frame.size.height);
  CGFloat height = MAX(frame.size.width, frame.size.height);
  if (!isfinite(width) || !isfinite(height) || fabs(frame.origin.x) >= 1 || fabs(frame.origin.y) >= 1
      || width < 300 || height < 500 || width > 2000 || height > 3000) {
    return CGSizeZero;
  }
  @synchronized (self) {
    known = CGSizeMake(width, height);
  }
  return CGSizeMake(width, height);
}

#pragma mark - Helpers

// It lies under a notification banner, and below the status bar.
+ (NSValue *)frontPoint
{
  CGSize size = [self screenSize];
  CGFloat margin = MIN(size.width, size.height) * (CGFloat)0.2;
  return [NSValue valueWithCGPoint:CGPointMake(margin, margin)];
}

// All the points and the hit tests are in portrait: an application which is not, or does not fill the screen, is refused.
+ (BOOL)isPortraitApplication:(XCUIApplication *)application
{
  CGRect frame = application.frame;
  CGSize size = [self screenSize];
  UIInterfaceOrientation orientation = application.interfaceOrientation;
  BOOL isPortrait = UIInterfaceOrientationPortrait == orientation && size.width > 0
    && fabs(frame.origin.x) < 1 && fabs(frame.origin.y) < 1
    && fabs(frame.size.width - size.width) < 1 && fabs(frame.size.height - size.height) < 1;
#if TARGET_OS_SIMULATOR
  if (!isPortrait) {
    NSLog(@"Simulator only. Not portrait: orientation %@, frame %@, screen %@",
          @(orientation), NSStringFromCGRect(frame), NSStringFromCGSize(size));
  }
#endif
  return isPortrait;
}

+ (MTLForegroundObservation *)observationOfActiveApplications
{
  MTLForegroundObservation *observation = [MTLForegroundObservation new];
  observation.systemPID = [FBXCAXClientProxy.sharedClient systemApplication].processIdentifier;
  observation.runnerPID = getpid();
  NSMutableDictionary<NSNumber *, NSString *> *activeBundleIDs = [NSMutableDictionary dictionary];
  for (NSDictionary<NSString *, id> *info in [XCUIApplication fb_activeAppsInfo]) {
    activeBundleIDs[(NSNumber *)info[@"pid"]] = (NSString *)info[@"bundleId"];
  }
  observation.activeBundleIDs = activeBundleIDs;
  return observation;
}

+ (BOOL)isPasteSnapshot:(id<FBXCElementSnapshot>)snapshot
{
  return [MTLAccessPolicy isPasteLabel:snapshot.label] || [MTLAccessPolicy isPasteLabel:snapshot.title]
    || [MTLAccessPolicy isPasteLabel:snapshot.identifier];
}

// The elements in the order of the points. NSNull stands for a failed or late answer.
+ (NSArray *)elementsAtPoints:(NSArray<NSValue *> *)points
{
  NSMutableDictionary<NSNumber *, id> *found = [NSMutableDictionary dictionary];
  __block NSUInteger answers = 0;
  NSUInteger expected = points.count;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  id<XCTMessagingChannel_RunnerToDaemon> proxy = [FBXCTestDaemonsProxy testRunnerProxy];
  [points enumerateObjectsUsingBlock:^(NSValue *point, NSUInteger index, BOOL *stop) {
    [proxy _XCT_requestElementAtPoint:point.CGPointValue reply:^(id element, NSError *error) {
      @synchronized (found) {
        if (nil == error && nil != element) {
          found[@(index)] = element;
        }
        answers++;
        if (answers == expected) {
          dispatch_semaphore_signal(done);
        }
      }
    }];
  }];
  if (expected > 0) {
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MTLHitTestTimeout * NSEC_PER_SEC)));
  }
  NSMutableArray *result = [NSMutableArray array];
  @synchronized (found) {
    for (NSUInteger index = 0; index < expected; index++) {
      [result addObject:found[@(index)] ?: NSNull.null];
    }
  }
  return result.copy;
}

+ (NSArray<NSNumber *> *)ownersOfElements:(NSArray *)elements
{
  NSMutableArray<NSNumber *> *result = [NSMutableArray array];
  for (id element in elements) {
    [result addObject:@(element == NSNull.null ? 0 : [(id<FBXCAccessibilityElement>)element processIdentifier])];
  }
  return result.copy;
}

+ (NSArray<NSNumber *> *)ownersOfUnlockedPoints:(NSArray<NSValue *> *)points
{
  BOOL isLocked = YES;
  if (![self readLockState:&isLocked] || isLocked) {
    return @[];
  }
  return [self ownersOfElements:[self elementsAtPoints:points]];
}

+ (NSDictionary<NSNumber *, NSString *> *)bundleIDsOfElements:(NSArray *)elements
                                                       except:(NSDictionary<NSNumber *, NSString *> *)known
{
  NSMutableDictionary<NSNumber *, NSString *> *result = [NSMutableDictionary dictionary];
  for (id element in elements) {
    if (element == NSNull.null) {
      continue;
    }
    NSNumber *pid = @([(id<FBXCAccessibilityElement>)element processIdentifier]);
    if (nil == known[pid] && nil == result[pid]) {
      result[pid] = [XCUIApplication fb_appsInfoWithAxElements:@[element]].firstObject[@"bundleId"];
    }
  }
  return result.copy;
}

// Which application is in front is private on a device. A simulator only has test data.
+ (void)logOwnersOfObservation:(MTLForegroundObservation *)observation points:(NSArray<NSValue *> *)points
{
#if TARGET_OS_SIMULATOR
  NSMutableArray<NSString *> *others = [NSMutableArray array];
  for (NSUInteger index = 0; index < observation.pointPIDs.count && index < points.count; index++) {
    NSNumber *pid = observation.pointPIDs[index];
    if (pid.intValue == observation.frontPID || others.count >= 24) {
      continue;
    }
    CGPoint point = points[index].CGPointValue;
    NSString *owner = observation.activeBundleIDs[pid] ?: observation.ownerBundleIDs[pid] ?: @"-";
    [others addObject:[NSString stringWithFormat:@"%.0f,%.0f=%d:%@", point.x, point.y, pid.intValue, owner]];
  }
  NSLog(@"Simulator only. Refused screen: front %d %@, system %d, portrait %d, screen %@, points elsewhere %@ of %@: %@",
        observation.frontPID, observation.activeBundleIDs[@(observation.frontPID)] ?: @"-", observation.systemPID,
        observation.isPortrait ? 1 : 0, NSStringFromCGSize([self screenSize]), @(others.count),
        @(observation.pointPIDs.count), [others componentsJoinedByString:@" "]);
#else
  (void)observation;
  (void)points;
#endif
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
