/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "MTLCommands.h"

#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>

@import UniformTypeIdentifiers;

#import "FBConfiguration.h"
#import "FBResponsePayload.h"
#import "FBRoute.h"
#import "FBRouteRequest.h"
#import "FBScreenshot.h"
#import "FBSession.h"
#import "FBXCAXClientProxy.h"
#import "FBXCAccessibilityElement.h"
#import "FBXCElementSnapshotWrapper+Helpers.h"
#import "FBXCTestDaemonsProxy.h"
#import "FBXCodeCompatibility.h"
#import "MTLAccessPolicy.h"
#import "MTLForegroundGuard.h"
#import "MTLLifetime.h"
#import "XCPointerEventPath.h"
#import "XCSynthesizedEventRecord.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIApplication+FBTouchAction.h"
#import "XCUIApplication.h"
#import "XCUIElement+FBTyping.h"
#import "XCUIElement+FBUID.h"
#import "XCUIElement+FBUtilities.h"
#import "XCUIElement+FBWebDriverAttributes.h"
#import "XCUIElement.h"
#import "XCUIScreen.h"

static const NSInteger MTLProtocolVersion = 2;
static NSString *const MTLUpstreamVersion = @"16.15.3";

static const NSTimeInterval MTLLaunchTimeout = 10.;
static const NSTimeInterval MTLLaunchPollInterval = .3;
static const NSTimeInterval MTLScreenshotTimeout = 20.;
static const CGFloat MTLJPEGQuality = (CGFloat)0.8;
static const NSTimeInterval MTLTapDuration = 0.05;
static const CGFloat MTLDragPointsPerSecond = 500;
static const NSUInteger MTLMaxTextLength = 1000;
static const NSUInteger MTLTypingChunkLength = 40;

@interface XCUIApplication (MTLCommands)
// Implemented by XCUIApplication+FBHelpers.
+ (NSDictionary *)dictionaryForElement:(id<FBXCElementSnapshot>)snapshot
                             recursive:(BOOL)recursive
                    excludedAttributes:(nullable NSSet<NSString *> *)excludedAttributes;
@end

#pragma mark - Responses

static id<FBResponsePayload> MTLInvalidArgument(void)
{
  return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:nil traceback:nil]);
}

static id<FBResponsePayload> MTLForbidden(NSString *error, NSString *message)
{
  return FBResponseWithStatus([FBCommandStatus errorWithCode:error
                                                  statusCode:kHTTPStatusCodeForbidden
                                                     message:message]);
}

static id<FBResponsePayload> MTLBundleNotAllowed(void)
{
  return MTLForbidden(@"bundle not allowed", @"This bundle id is not in the allowed list");
}

static id<FBResponsePayload> MTLTouchBlocked(void)
{
  return MTLForbidden(@"touch blocked", @"The touch is not entirely on the application, is in a system edge zone, or is on a paste command");
}

static id<FBResponsePayload> MTLApplicationChanged(void)
{
  return MTLForbidden(@"application changed", @"The process in front is not the expected one");
}

static id<FBResponsePayload> MTLAlertNotAllowed(void)
{
  return MTLForbidden(@"alert not allowed", @"The alert cannot be attributed to the allowed application in front");
}

static id<FBResponsePayload> MTLStopping(void)
{
  return MTLForbidden(@"runner stopping", @"The runner is ending");
}

static id<FBResponsePayload> MTLFailure(void)
{
  return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
}

static id<FBResponsePayload> MTLRefusal(MTLForegroundState *state)
{
  if (MTLForegroundVerdictNotPortrait == state.verdict) {
    return MTLForbidden(@"orientation not supported", @"The application in front is not in portrait or does not fill the screen");
  }
  return MTLForegroundVerdictNotAllowed == state.verdict
    ? MTLForbidden(@"foreground not allowed", @"Something other than the allowed application is on the screen")
    : MTLForbidden(@"foreground undetermined", @"What is on the screen cannot be determined");
}

#pragma mark - Arguments

// Refuses everything which is not listed, so that a typo or an upstream option is never ignored silently.
static BOOL MTLHasOnly(FBRouteRequest *request, NSArray<NSString *> *arguments, NSArray<NSString *> *parameters)
{
  NSMutableSet *extraArguments = [NSMutableSet setWithArray:request.arguments.allKeys];
  [extraArguments minusSet:[NSSet setWithArray:arguments]];
  // "sessionID" comes from the path: FBHTTPServer refuses a query with this name.
  NSMutableSet *extraParameters = [NSMutableSet setWithArray:request.parameters.allKeys];
  [extraParameters minusSet:[NSSet setWithArray:[parameters arrayByAddingObject:@"sessionID"]]];
  return 0 == extraArguments.count && 0 == extraParameters.count;
}

static BOOL MTLReadNumber(id value, double minimum, double maximum, double *result)
{
  if (![value isKindOfClass:NSNumber.class]
      || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
    return NO;
  }
  double number = [(NSNumber *)value doubleValue];
  if (!isfinite(number) || number < minimum || number > maximum) {
    return NO;
  }
  *result = number;
  return YES;
}

static BOOL MTLReadPoint(NSDictionary *arguments, NSString *xKey, NSString *yKey, CGSize screen, CGPoint *point)
{
  double x = 0;
  double y = 0;
  if (!MTLReadNumber(arguments[xKey], 0, screen.width, &x) || !MTLReadNumber(arguments[yKey], 0, screen.height, &y)
      || x >= screen.width || y >= screen.height) {
    return NO;
  }
  *point = CGPointMake((CGFloat)x, (CGFloat)y);
  return YES;
}

static BOOL MTLReadPID(id value, int *pid)
{
  double number = 0;
  if (!MTLReadNumber(value, 1, INT_MAX, &number) || number > floor(number)) {
    return NO;
  }
  *pid = (int)number;
  return YES;
}

static NSString *MTLReadString(id value)
{
  return [value isKindOfClass:NSString.class] && [(NSString *)value length] > 0 ? value : nil;
}

#pragma mark - Snapshots

static int MTLOwner(id<FBXCElementSnapshot> snapshot)
{
  return snapshot.accessibilityElement.processIdentifier;
}

static BOOL MTLIsOwnedByPID(id<FBXCElementSnapshot> root, int pid)
{
  __block BOOL isOwned = pid > 0 && MTLOwner(root) == pid;
  [root enumerateDescendantsUsingBlock:^(id<FBXCElementSnapshot> snapshot) {
    isOwned = isOwned && MTLOwner(snapshot) == pid;
  }];
  return isOwned;
}

// Elements of other processes (a remote view, a web page) are left out with everything inside them.
static NSDictionary *_Nullable MTLTree(id<FBXCElementSnapshot> snapshot, int pid, NSUInteger *omitted)
{
  if (MTLOwner(snapshot) != pid) {
    *omitted += 1;
    return nil;
  }
  NSMutableDictionary *info = [XCUIApplication dictionaryForElement:snapshot recursive:NO excludedAttributes:nil].mutableCopy;
  NSMutableArray *children = [NSMutableArray array];
  for (id<FBXCElementSnapshot> child in snapshot.children) {
    @autoreleasepool {
      NSDictionary *childInfo = MTLTree(child, pid, omitted);
      if (nil != childInfo) {
        [children addObject:(NSDictionary * _Nonnull)childInfo];
      }
    }
  }
  if (children.count > 0) {
    info[@"children"] = children;
  }
  return info.copy;
}

static NSData *_Nullable MTLMaskedImageData(NSData *data, BOOL isJPEG)
{
  UIImage *image = [UIImage imageWithData:data];
  CGSize screen = MTLForegroundGuard.screenSize;
  if (nil == image || screen.width <= 0 || image.size.width <= 0) {
    return nil;
  }
  CGFloat scale = image.size.width / screen.width;
  CGRect mask = CGRectApplyAffineTransform([MTLAccessPolicy maskedRectForScreenSize:screen], CGAffineTransformMakeScale(scale, scale));
  UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat new];
  format.scale = image.scale;
  format.opaque = YES;
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:image.size format:format];
  UIImage *masked = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
    [image drawAtPoint:CGPointZero];
    [UIColor.blackColor setFill];
    [context fillRect:mask];
  }];
  return isJPEG ? UIImageJPEGRepresentation(masked, MTLJPEGQuality) : UIImagePNGRepresentation(masked);
}

#pragma mark - Alert

/** One reading of one alert, which can be compared with a later one */
@interface MTLAlert : NSObject
@property (nonatomic) BOOL isSystem;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic) int ownerPID;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSArray<NSString *> *buttons;
@property (nonatomic, copy) NSArray<NSValue *> *buttonFrames;
@property (nonatomic, copy) NSString *uid;
@end

@implementation MTLAlert

+ (nullable instancetype)alertWithSnapshot:(id<FBXCElementSnapshot>)snapshot ownerPID:(int)ownerPID isSystem:(BOOL)isSystem
{
  NSString *uid = [FBXCElementSnapshotWrapper wdUIDWithSnapshot:snapshot];
  if (nil == uid || !MTLIsOwnedByPID(snapshot, ownerPID)) {
    return nil;
  }
  NSMutableArray<NSString *> *texts = [NSMutableArray array];
  NSMutableArray<NSString *> *buttons = [NSMutableArray array];
  NSMutableArray<NSValue *> *frames = [NSMutableArray array];
  [snapshot enumerateDescendantsUsingBlock:^(id<FBXCElementSnapshot> descendant) {
    FBXCElementSnapshotWrapper *wrapper = [FBXCElementSnapshotWrapper ensureWrapped:descendant];
    XCUIElementType type = descendant.elementType;
    NSString *label = wrapper.wdLabel;
    if (XCUIElementTypeButton == type) {
      [buttons addObject:label ?: @""];
      [frames addObject:[NSValue valueWithCGRect:descendant.frame]];
    } else if ((XCUIElementTypeStaticText == type || XCUIElementTypeTextView == type)
               && nil == [wrapper fb_parentMatchingType:XCUIElementTypeButton]) {
      NSString *text = label ?: wrapper.wdValue;
      if (text.length > 0 && ![texts containsObject:(NSString * _Nonnull)text]) {
        [texts addObject:(NSString * _Nonnull)text];
      }
    }
  }];
  MTLAlert *alert = [self new];
  alert.isSystem = isSystem;
  alert.ownerPID = ownerPID;
  alert.uid = (NSString * _Nonnull)uid;
  alert.text = [texts componentsJoinedByString:@"\n"];
  alert.buttons = buttons;
  alert.buttonFrames = frames;
  return alert;
}

- (NSString *)source
{
  return self.isSystem ? @"system" : @"app";
}

// The only buttons which may be pressed.
- (NSArray<NSString *> *)allowedButtons
{
  NSMutableArray<NSString *> *result = [NSMutableArray array];
  for (NSString *button in self.buttons) {
    BOOL isAllowed = self.isSystem ? [MTLAccessPolicy isRefusalLabel:button] : ![MTLAccessPolicy isPasteLabel:button];
    if (isAllowed && button.length > 0) {
      [result addObject:button];
    }
  }
  return result.copy;
}

// The salt makes it useless in another run, and it tells nothing about the content.
- (nullable NSString *)identifierWithSalt:(NSString *)salt
{
  NSArray *parts = @[salt, self.source, self.bundleID, @(self.ownerPID), self.uid, self.text, self.buttons];
  NSData *data = [NSJSONSerialization dataWithJSONObject:parts options:(NSJSONWritingOptions)0 error:NULL];
  if (nil == data) {
    return nil;
  }
  NSMutableData *digest = [NSMutableData dataWithLength:CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes, (CC_LONG)data.length, digest.mutableBytes);
  return [digest base64EncodedStringWithOptions:(NSDataBase64EncodingOptions)0];
}

@end

#pragma mark -

typedef id<FBResponsePayload> _Nonnull (^MTLGuardedBlock)(XCUIApplication *application, MTLForegroundState *state);

@interface MTLCommands ()
@property (nonatomic, readonly) MTLAccessPolicy *policy;
@property (nonatomic, readonly) MTLLifetime *lifetime;
@property (nonatomic, readonly) MTLForegroundGuard *foregroundGuard;
@property (nonatomic, copy, readonly) NSString *alertSalt;
@end

@implementation MTLCommands

- (instancetype)initWithPolicy:(MTLAccessPolicy *)policy lifetime:(MTLLifetime *)lifetime
{
  if ((self = [super init])) {
    _policy = policy;
    _lifetime = lifetime;
    _alertSalt = NSUUID.UUID.UUIDString;
    _foregroundGuard = [[MTLForegroundGuard alloc] initWithPolicy:policy];
  }
  return self;
}

- (NSArray<FBRoute *> *)routes
{
  return @[
    [[FBRoute GET:@"/status"].withoutSession.standalone respondWithTarget:self action:@selector(handleStatus:)],
    [[FBRoute POST:@"/session"].withoutSession respondWithTarget:self action:@selector(handleCreateSession:)],
    [[FBRoute DELETE:@""].standalone respondWithTarget:self action:@selector(handleDeleteSession:)],
    [[FBRoute POST:@"/wda/apps/launch"] respondWithTarget:self action:@selector(handleLaunch:)],
    [[FBRoute POST:@"/wda/apps/terminate"] respondWithTarget:self action:@selector(handleTerminate:)],
    [[FBRoute GET:@"/wda/activeAppInfo"] respondWithTarget:self action:@selector(handleActiveApp:)],
    [[FBRoute GET:@"/window/rect"] respondWithTarget:self action:@selector(handleWindowRect:)],
    [[FBRoute GET:@"/screenshot"] respondWithTarget:self action:@selector(handleScreenshot:)],
    [[FBRoute GET:@"/source"] respondWithTarget:self action:@selector(handleSource:)],
    [[FBRoute POST:@"/wda/tap"] respondWithTarget:self action:@selector(handleTap:)],
    [[FBRoute POST:@"/wda/touchAndHold"] respondWithTarget:self action:@selector(handleTouchAndHold:)],
    [[FBRoute POST:@"/wda/dragfromtoforduration"] respondWithTarget:self action:@selector(handleDrag:)],
    [[FBRoute POST:@"/wda/keys"] respondWithTarget:self action:@selector(handleKeys:)],
    [[FBRoute GET:@"/alert"] respondWithTarget:self action:@selector(handleAlert:)],
    [[FBRoute POST:@"/alert/press"] respondWithTarget:self action:@selector(handleAlertPress:)],
  ];
}

#pragma mark - Guard

- (id<FBResponsePayload>)whenAllowed:(MTLGuardedBlock)block
{
  if (!self.lifetime.allowsActions) {
    return MTLStopping();
  }
  MTLForegroundState *state = [self.foregroundGuard currentState];
  NSString *bundleID = state.bundleID;
  if (MTLForegroundVerdictAllowed != state.verdict || nil == bundleID) {
    return MTLRefusal(state);
  }
  return block([MTLForegroundGuard applicationWithBundleID:(NSString * _Nonnull)bundleID], state);
}

// For the routes which read the screen: what was read is dropped unless the same process is still in front.
- (id<FBResponsePayload>)whenAllowedBeforeAndAfter:(MTLGuardedBlock)block
{
  return [self whenAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    id<FBResponsePayload> response = block(application, state);
    MTLForegroundState *stateAfter = [self.foregroundGuard currentState];
    if (MTLForegroundVerdictAllowed != stateAfter.verdict) {
      return MTLRefusal(stateAfter);
    }
    return [stateAfter isSameApplicationAsState:state] ? response : MTLApplicationChanged();
  }];
}

// For the routes which act: the client names the process it has seen, with the `pid` argument.
- (id<FBResponsePayload>)whenProcess:(int)pid isAllowed:(MTLGuardedBlock)block
{
  return [self whenAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    return state.processIdentifier == pid ? block(application, state) : MTLApplicationChanged();
  }];
}

- (NSDictionary *)value:(NSDictionary *)value withState:(MTLForegroundState *)state
{
  NSMutableDictionary *result = value.mutableCopy;
  BOOL isAllowed = MTLForegroundVerdictAllowed == state.verdict;
  result[@"bundleId"] = state.bundleID ?: (id)NSNull.null;
  result[@"pid"] = isAllowed ? @(state.processIdentifier) : (id)NSNull.null;
  result[@"owners"] = state.owners;
  return result.copy;
}

#pragma mark - Without a session

- (id<FBResponsePayload>)handleStatus:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
  NSString *osVersion = [NSString stringWithFormat:@"%ld.%ld", (long)version.majorVersion, (long)version.minorVersion];
  if (version.patchVersion > 0) {
    osVersion = [osVersion stringByAppendingFormat:@".%ld", (long)version.patchVersion];
  }
  return FBResponseWithObject(@{
    @"ready": self.lifetime.allowsActions ? @YES : @NO,
    @"protocol": @(MTLProtocolVersion),
    @"wdaVersion": MTLUpstreamVersion,
    @"osVersion": osVersion,
    @"remainingSeconds": @([self.lifetime remainingSecondsAtTime:MTLLifetime.now]),
    @"screenshots": self.policy.allowsScreenshots ? @YES : @NO,
  });
}

- (id<FBResponsePayload>)handleCreateSession:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  if (!self.lifetime.allowsActions) {
    return MTLStopping();
  }
  FBSession *session = [FBSession initWithApplication:nil];
  return FBResponseWithObject(@{@"sessionId": session.identifier});
}

#pragma mark - Session and applications

- (id<FBResponsePayload>)handleDeleteSession:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  [request.session kill];
  return FBResponseWithOK();
}

- (id<FBResponsePayload>)handleLaunch:(FBRouteRequest *)request
{
  NSString *bundleID = MTLReadString(request.arguments[@"bundleId"]);
  if (!MTLHasOnly(request, @[@"bundleId"], @[]) || nil == bundleID) {
    return MTLInvalidArgument();
  }
  if (![self.policy allowsBundleID:bundleID]) {
    return MTLBundleNotAllowed();
  }
  if (!self.lifetime.allowsActions) {
    return MTLStopping();
  }

  XCUIApplication *application = [MTLForegroundGuard applicationWithBundleID:bundleID];
  if (application.state <= XCUIApplicationStateNotRunning) {
    application.launchArguments = @[];
    application.launchEnvironment = @{};
    [application launch];
  } else {
    [application activate];
  }

  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MTLLaunchTimeout];
  MTLForegroundState *state = [self.foregroundGuard currentState];
  while (![state.bundleID isEqualToString:bundleID] && deadline.timeIntervalSinceNow > 0 && self.lifetime.allowsActions) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:MTLLaunchPollInterval]];
    state = [self.foregroundGuard currentState];
  }
  if (application.state <= XCUIApplicationStateNotRunning) {
    return MTLFailure();
  }
  // Another allowed application may still be in front: it is not the one which was asked.
  BOOL isInFront = [state.bundleID isEqualToString:bundleID];
  return FBResponseWithObject(@{
    @"bundleId": bundleID,
    @"state": isInFront || MTLForegroundVerdictAllowed != state.verdict ? state.name : @"not allowed",
    @"pid": isInFront ? @(state.processIdentifier) : (id)NSNull.null,
  });
}

- (id<FBResponsePayload>)handleTerminate:(FBRouteRequest *)request
{
  NSString *bundleID = MTLReadString(request.arguments[@"bundleId"]);
  if (!MTLHasOnly(request, @[@"bundleId"], @[]) || nil == bundleID) {
    return MTLInvalidArgument();
  }
  if (![self.policy allowsBundleID:bundleID]) {
    return MTLBundleNotAllowed();
  }
  if (!self.lifetime.allowsActions) {
    return MTLStopping();
  }
  XCUIApplication *application = [MTLForegroundGuard applicationWithBundleID:bundleID];
  BOOL isRunning = application.state > XCUIApplicationStateNotRunning;
  if (isRunning) {
    [application terminate];
  }
  return FBResponseWithObject(isRunning ? @YES : @NO);
}

- (id<FBResponsePayload>)handleActiveApp:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  if (!self.lifetime.allowsActions) {
    return MTLStopping();
  }
  MTLForegroundState *state = [self.foregroundGuard currentState];
  return FBResponseWithObject([self value:@{@"state": state.name} withState:state]);
}

#pragma mark - Reading the screen

- (id<FBResponsePayload>)handleWindowRect:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  return [self whenAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    CGSize screen = MTLForegroundGuard.screenSize;
    return FBResponseWithObject([self value:@{
      @"x": @0,
      @"y": @0,
      @"width": @(screen.width),
      @"height": @(screen.height),
      @"scale": @(XCUIScreen.mainScreen.scale),
      @"orientation": @(UIInterfaceOrientationPortrait),
    } withState:state]);
  }];
}

- (id<FBResponsePayload>)handleScreenshot:(FBRouteRequest *)request
{
  NSString *format = request.parameters[@"format"] ?: @"png";
  BOOL isJPEG = [format isEqualToString:@"jpeg"];
  if (!MTLHasOnly(request, @[], @[@"format"]) || !(isJPEG || [format isEqualToString:@"png"])) {
    return MTLInvalidArgument();
  }
  if (!self.policy.allowsScreenshots) {
    return MTLForbidden(@"screenshots disabled", @"The runner was started without MTL_ALLOW_SCREENSHOTS=1");
  }
  return [self whenAllowedBeforeAndAfter:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    NSError *error;
    NSData *original = [FBScreenshot takeInOriginalResolutionWithScreenID:XCUIScreen.mainScreen.displayID
                                                       compressionQuality:1
                                                                      uti:UTTypePNG
                                                                  timeout:MTLScreenshotTimeout
                                                                    error:&error];
    NSData *data = nil == original ? nil : MTLMaskedImageData((NSData * _Nonnull)original, isJPEG);
    if (nil == data) {
      return FBResponseWithStatus([FBCommandStatus unableToCaptureScreenErrorWithMessage:nil traceback:nil]);
    }
    return FBResponseWithObject([self value:@{
      @"format": format,
      @"data": [(NSData * _Nonnull)data base64EncodedStringWithOptions:(NSDataBase64EncodingOptions)0],
    } withState:state]);
  }];
}

- (id<FBResponsePayload>)handleSource:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  return [self whenAllowedBeforeAndAfter:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    NSUInteger omitted = 0;
    NSDictionary *source = MTLTree([application fb_standardSnapshot], state.processIdentifier, &omitted);
    if (nil == source) {
      return MTLApplicationChanged();
    }
    return FBResponseWithObject([self value:@{
      @"source": (NSDictionary * _Nonnull)source,
      @"omitted": @(omitted),
    } withState:state]);
  }];
}

#pragma mark - Acting

- (id<FBResponsePayload>)handleTap:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[@"x", @"y", @"pid"], @[])) {
    return MTLInvalidArgument();
  }
  return [self pressWithArguments:request.arguments duration:MTLTapDuration];
}

- (id<FBResponsePayload>)handleTouchAndHold:(FBRouteRequest *)request
{
  double duration = 0;
  if (!MTLHasOnly(request, @[@"x", @"y", @"duration", @"pid"], @[])
      || !MTLReadNumber(request.arguments[@"duration"], 0.1, 10, &duration)) {
    return MTLInvalidArgument();
  }
  return [self pressWithArguments:request.arguments duration:duration];
}

- (id<FBResponsePayload>)pressWithArguments:(NSDictionary *)arguments duration:(NSTimeInterval)duration
{
  CGSize screen = MTLForegroundGuard.screenSize;
  CGPoint point = CGPointZero;
  int pid = 0;
  if (!MTLReadPoint(arguments, @"x", @"y", screen, &point) || !MTLReadPID(arguments[@"pid"], &pid)) {
    return MTLInvalidArgument();
  }
  return [self whenProcess:pid isAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    // The owner is checked last, as close as possible to the touch.
    if (![MTLAccessPolicy allowsTapAtPoint:point screenSize:screen]
        || ![self.foregroundGuard isFreeOfPasteAtPoint:point application:application]
        || ![self.foregroundGuard allowsTouchAtPoints:@[[NSValue valueWithCGPoint:point]] forState:state]) {
      return MTLTouchBlocked();
    }
    return [self pressAtPoint:point duration:duration];
  }];
}

- (id<FBResponsePayload>)handleDrag:(FBRouteRequest *)request
{
  NSDictionary *arguments = request.arguments;
  CGSize screen = MTLForegroundGuard.screenSize;
  CGPoint start = CGPointZero;
  CGPoint end = CGPointZero;
  double duration = 0;
  int pid = 0;
  if (!MTLHasOnly(request, @[@"fromX", @"fromY", @"toX", @"toY", @"duration", @"pid"], @[])
      || !MTLReadNumber(arguments[@"duration"], 0, 5, &duration)
      || !MTLReadPoint(arguments, @"fromX", @"fromY", screen, &start)
      || !MTLReadPoint(arguments, @"toX", @"toY", screen, &end)
      || !MTLReadPID(arguments[@"pid"], &pid)) {
    return MTLInvalidArgument();
  }
  return [self whenProcess:pid isAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    if (![MTLAccessPolicy allowsDragAtPoint:start screenSize:screen]
        || ![MTLAccessPolicy allowsDragAtPoint:end screenSize:screen]
        || ![self.foregroundGuard isFreeOfPasteAtPoint:start application:application]
        || ![self.foregroundGuard isFreeOfPasteAtPoint:end application:application]
        || ![self.foregroundGuard allowsTouchAtPoints:[MTLAccessPolicy pathFromPoint:start toPoint:end] forState:state]) {
      return MTLTouchBlocked();
    }
    return [self synthesizeEvent:[XCUIApplication fb_pressDragEventFromPoint:start
                                                                 forDuration:duration
                                                                     toPoint:end
                                                             pointsPerSecond:MTLDragPointsPerSecond
                                                         thenHoldForDuration:0
                                                                   displayID:XCUIScreen.mainScreen.displayID
                                                        interfaceOrientation:UIInterfaceOrientationPortrait]];
  }];
}

// Sent to the very point which was checked: XCUICoordinate would compute it again from a new snapshot.
- (id<FBResponsePayload>)pressAtPoint:(CGPoint)point duration:(NSTimeInterval)duration
{
  XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:point offset:0];
  [path liftUpAtOffset:duration];
  XCSynthesizedEventRecord *event = [[XCSynthesizedEventRecord alloc] initWithName:@"Press"
                                                              interfaceOrientation:UIInterfaceOrientationPortrait];
  [event addPointerEventPath:path];
  return [self synthesizeEvent:event];
}

- (id<FBResponsePayload>)synthesizeEvent:(XCSynthesizedEventRecord *)event
{
  if (!self.lifetime.allowsActions) {
    return MTLStopping();
  }
  NSError *error;
  return [FBXCTestDaemonsProxy synthesizeEventWithRecord:event error:&error] ? FBResponseWithOK() : MTLFailure();
}

- (id<FBResponsePayload>)handleKeys:(FBRouteRequest *)request
{
  NSString *text = MTLReadString(request.arguments[@"text"]);
  int pid = 0;
  if (!MTLHasOnly(request, @[@"text", @"pid"], @[]) || nil == text || text.length > MTLMaxTextLength
      || ![MTLAccessPolicy allowsTypingText:(NSString * _Nonnull)text] || !MTLReadPID(request.arguments[@"pid"], &pid)) {
    return MTLInvalidArgument();
  }
  NSString *field = nil;
  NSUInteger start = 0;
  while (start < text.length) {
    NSRange range = NSMakeRange(start, MIN(MTLTypingChunkLength, text.length - start));
    range = [text rangeOfComposedCharacterSequencesForRange:range];
    NSString *typedField = nil;
    id<FBResponsePayload> response = [self typeChunk:[text substringWithRange:range] intoField:field processIdentifier:pid typedField:&typedField];
    if (nil == typedField) {
      return response;
    }
    field = typedField;
    start = NSMaxRange(range);
  }
  return FBResponseWithOK();
}

// Keys go to whatever has the focus: it must be one field of the application, the same for the whole text.
// `typedField` is set only if the chunk was typed.
- (id<FBResponsePayload>)typeChunk:(NSString *)chunk
                         intoField:(nullable NSString *)expectedField
                 processIdentifier:(int)pid
                        typedField:(NSString *__autoreleasing _Nullable *)typedField
{
  __block NSString *result = nil;
  id<FBResponsePayload> response = [self whenProcess:pid isAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    XCUIElement *element = [application fb_activeElement];
    id<FBXCElementSnapshot> snapshot = nil == element ? nil : [element fb_standardSnapshot];
    NSString *field = nil == snapshot || MTLOwner(snapshot) != pid ? nil : [FBXCElementSnapshotWrapper wdUIDWithSnapshot:snapshot];
    if (nil == field || (nil != expectedField && ![field isEqualToString:(NSString * _Nonnull)expectedField])) {
      return MTLForbidden(@"focus not allowed", @"No field of the application has the focus, or it has changed");
    }
    if (!self.lifetime.allowsActions) {
      return MTLStopping();
    }
    NSError *error;
    if (!FBTypeText(chunk, FBConfiguration.sharedInstance.maxTypingFrequency, &error)) {
      return MTLFailure();
    }
    result = field;
    return FBResponseWithOK();
  }];
  *typedField = result;
  return response;
}

#pragma mark - Alerts

// Returns the alert which may be read, or nil with the refusal to answer. The system and the application are
// searched one after the other, and every element of the alert must belong to the process which was searched.
- (nullable MTLAlert *)alertWithRefusal:(id<FBResponsePayload> *)refusal
{
  if (!self.lifetime.allowsActions) {
    *refusal = MTLStopping();
    return nil;
  }
  XCUIApplication *system = XCUIApplication.fb_systemApplication;
  NSArray<XCUIElement *> *systemAlerts = [system.fb_query descendantsMatchingType:XCUIElementTypeAlert].allElementsBoundByIndex;
  if (systemAlerts.count > 0) {
    *refusal = MTLAlertNotAllowed();
    XCUIElement *element = systemAlerts.firstObject;
    if (1 != systemAlerts.count || nil == element) {
      return nil;
    }
    MTLAlert *alert = [MTLAlert alertWithSnapshot:[element fb_standardSnapshot]
                                         ownerPID:[FBXCAXClientProxy.sharedClient systemApplication].processIdentifier
                                         isSystem:YES];
    NSString *bundleID = [self.foregroundGuard applicationForSystemAlertText:alert.text].bundleID;
    if (nil == alert || nil == bundleID) {
      return nil;
    }
    alert.bundleID = (NSString * _Nonnull)bundleID;
    return alert;
  }

  MTLForegroundState *state = [self.foregroundGuard currentState];
  NSString *bundleID = state.bundleID;
  if (MTLForegroundVerdictAllowed != state.verdict || nil == bundleID) {
    *refusal = MTLRefusal(state);
    return nil;
  }
  XCUIApplication *application = [MTLForegroundGuard applicationWithBundleID:(NSString * _Nonnull)bundleID];
  NSArray<id<FBXCElementSnapshot>> *found = [self.class alertsInSnapshot:[application fb_standardSnapshot]];
  id<FBXCElementSnapshot> snapshot = found.firstObject;
  MTLAlert *alert = 1 != found.count || nil == snapshot
    ? nil
    : [MTLAlert alertWithSnapshot:(id<FBXCElementSnapshot> _Nonnull)snapshot ownerPID:state.processIdentifier isSystem:NO];
  MTLForegroundState *stateAfter = [self.foregroundGuard currentState];
  if (![stateAfter isSameApplicationAsState:state]) {
    *refusal = MTLForegroundVerdictAllowed == stateAfter.verdict ? MTLApplicationChanged() : MTLRefusal(stateAfter);
    return nil;
  }
  *refusal = 0 == found.count
    ? FBResponseWithStatus([FBCommandStatus noAlertOpenErrorWithMessage:nil traceback:nil])
    : MTLAlertNotAllowed();
  alert.bundleID = (NSString * _Nonnull)bundleID;
  return alert;
}

// Alerts and action sheets, without those inside another one.
+ (NSArray<id<FBXCElementSnapshot>> *)alertsInSnapshot:(id<FBXCElementSnapshot>)root
{
  NSMutableArray<id<FBXCElementSnapshot>> *result = [NSMutableArray array];
  for (id<FBXCElementSnapshot> child in root.children) {
    if (XCUIElementTypeAlert == child.elementType || XCUIElementTypeSheet == child.elementType) {
      [result addObject:child];
    } else {
      [result addObjectsFromArray:[self alertsInSnapshot:child]];
    }
  }
  return result.copy;
}

- (id<FBResponsePayload>)handleAlert:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  id<FBResponsePayload> refusal = MTLAlertNotAllowed();
  MTLAlert *alert = [self alertWithRefusal:&refusal];
  NSString *alertID = [alert identifierWithSalt:self.alertSalt];
  if (nil == alert || nil == alertID) {
    return refusal;
  }
  return FBResponseWithObject(@{
    @"alertId": (NSString * _Nonnull)alertID,
    @"source": alert.source,
    @"text": alert.text,
    @"buttons": alert.buttons,
    @"allowedButtons": alert.allowedButtons,
    @"bundleId": alert.bundleID,
  });
}

- (id<FBResponsePayload>)handleAlertPress:(FBRouteRequest *)request
{
  NSString *button = MTLReadString(request.arguments[@"button"]);
  NSString *expectedID = MTLReadString(request.arguments[@"alertId"]);
  if (!MTLHasOnly(request, @[@"button", @"alertId"], @[]) || nil == button || nil == expectedID) {
    return MTLInvalidArgument();
  }
  id<FBResponsePayload> refusal = MTLAlertNotAllowed();
  MTLAlert *alert = [self alertWithRefusal:&refusal];
  if (nil == alert) {
    return refusal;
  }
  if (![[alert identifierWithSalt:self.alertSalt] isEqualToString:(NSString * _Nonnull)expectedID]) {
    return MTLForbidden(@"alert changed", @"The alert is not the one which was read");
  }
  NSIndexSet *matches = [alert.buttons indexesOfObjectsPassingTest:^BOOL(NSString *label, NSUInteger index, BOOL *stop) {
    return [label isEqualToString:(NSString * _Nonnull)button];
  }];
  if (1 != matches.count) {
    return MTLInvalidArgument();
  }
  if (![alert.allowedButtons containsObject:(NSString * _Nonnull)button]) {
    return MTLForbidden(@"button not allowed", @"Only a person may press this button");
  }
  CGRect frame = alert.buttonFrames[matches.firstIndex].CGRectValue;
  CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
  if (![MTLAccessPolicy allowsTapAtPoint:center screenSize:MTLForegroundGuard.screenSize]
      || ![MTLForegroundGuard isPoint:center ownedByPID:alert.ownerPID]) {
    return MTLTouchBlocked();
  }
  return [self pressAtPoint:center duration:MTLTapDuration];
}

@end
