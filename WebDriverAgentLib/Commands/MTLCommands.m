/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "MTLCommands.h"

#import <UIKit/UIKit.h>

@import UniformTypeIdentifiers;

#import "FBAlert.h"
#import "FBConfiguration.h"
#import "FBMathUtils.h"
#import "FBResponsePayload.h"
#import "FBRoute.h"
#import "FBRouteRequest.h"
#import "FBScreenshot.h"
#import "FBSession.h"
#import "FBXMLGenerationOptions.h"
#import "MTLAccessPolicy.h"
#import "MTLForegroundGuard.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIApplication+FBTouchAction.h"
#import "XCUIApplication.h"
#import "XCUICoordinate.h"
#import "XCUIElement+FBTyping.h"
#import "XCUIElement.h"
#import "XCUIScreen.h"

static const NSInteger MTLProtocolVersion = 1;
static NSString *const MTLUpstreamVersion = @"16.15.3";

static const NSTimeInterval MTLLaunchTimeout = 10.;
static const NSTimeInterval MTLLaunchPollInterval = .3;
static const NSTimeInterval MTLScreenshotTimeout = 20.;
static const CGFloat MTLJPEGQuality = (CGFloat)0.8;
static const double MTLTopEdge = 30.;
static const double MTLBottomEdge = 20.;
static const NSUInteger MTLMaxTextLength = 1000;
static const NSUInteger MTLTypingChunkLength = 40;

@interface FBAlert (MTLCommands)
// Implemented by FBAlert. Resolved once per instance, so the reads and the tap act on the same alert.
- (nullable XCUIElement *)alertElement;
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
  return MTLForbidden(@"touch blocked", @"This point does not belong to the application in front, or is in a system edge zone");
}

static id<FBResponsePayload> MTLRefusal(MTLForegroundState *state)
{
  return MTLForegroundVerdictNotAllowed == state.verdict
    ? MTLForbidden(@"foreground not allowed", @"The application in front is not in the allowed list")
    : MTLForbidden(@"foreground undetermined", @"The application in front cannot be determined");
}

#pragma mark - Arguments

// Refuses everything which is not listed, so that a typo or an upstream option is never ignored silently.
static BOOL MTLHasOnly(FBRouteRequest *request, NSArray<NSString *> *arguments, NSArray<NSString *> *parameters)
{
  NSMutableSet *extraArguments = [NSMutableSet setWithArray:request.arguments.allKeys];
  [extraArguments minusSet:[NSSet setWithArray:arguments]];
  NSMutableSet *extraParameters = [NSMutableSet setWithArray:request.parameters.allKeys];
  [extraParameters minusSet:[NSSet setWithArray:parameters]];
  [extraParameters removeObject:@"sessionID"];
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

static BOOL MTLReadPoint(NSDictionary *arguments, NSString *xKey, NSString *yKey, CGSize window, CGPoint *point)
{
  double x = 0;
  double y = 0;
  if (!MTLReadNumber(arguments[xKey], 0, window.width, &x) || !MTLReadNumber(arguments[yKey], 0, window.height, &y)
      || x >= window.width || y >= window.height) {
    return NO;
  }
  *point = CGPointMake((CGFloat)x, (CGFloat)y);
  return YES;
}

static NSString *MTLReadString(id value)
{
  return [value isKindOfClass:NSString.class] && [(NSString *)value length] > 0 ? value : nil;
}

static CGSize MTLWindowSize(XCUIApplication *application, UIInterfaceOrientation orientation)
{
  return FBAdjustDimensionsForApplication(application.frame.size, orientation);
}

static BOOL MTLIsUsableSize(CGSize size)
{
  return isfinite(size.width) && isfinite(size.height) && size.width >= 1 && size.height >= 1;
}

#pragma mark -

typedef id<FBResponsePayload> _Nonnull (^MTLGuardedBlock)(XCUIApplication *application, MTLForegroundState *state);
typedef id<FBResponsePayload> _Nonnull (^MTLWindowBlock)(XCUIApplication *application, MTLForegroundState *state, CGSize window, BOOL isPortrait);

@interface MTLCommands ()
@property (nonatomic, readonly) MTLAccessPolicy *policy;
@property (nonatomic, readonly) MTLForegroundGuard *foregroundGuard;
@end

@implementation MTLCommands

- (instancetype)initWithPolicy:(MTLAccessPolicy *)policy
{
  if ((self = [super init])) {
    _policy = policy;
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
  MTLForegroundState *state = [self.foregroundGuard currentState];
  NSString *bundleID = state.bundleID;
  if (MTLForegroundVerdictAllowed != state.verdict || nil == bundleID) {
    return MTLRefusal(state);
  }
  return block([MTLForegroundGuard applicationWithBundleID:(NSString * _Nonnull)bundleID], state);
}

// For the routes which read the screen: what was read is dropped unless the same application is still in front.
- (id<FBResponsePayload>)whenAllowedBeforeAndAfter:(MTLGuardedBlock)block
{
  return [self whenAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    id<FBResponsePayload> response = block(application, state);
    MTLForegroundState *stateAfter = [self.foregroundGuard currentState];
    if (MTLForegroundVerdictAllowed != stateAfter.verdict) {
      return MTLRefusal(stateAfter);
    }
    return [stateAfter.bundleID isEqualToString:(NSString * _Nonnull)state.bundleID]
      ? response
      : MTLRefusal([MTLForegroundState new]);
  }];
}

- (id<FBResponsePayload>)withWindow:(MTLWindowBlock)block
{
  return [self whenAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    UIInterfaceOrientation orientation = application.interfaceOrientation;
    CGSize window = MTLWindowSize(application, orientation);
    if (!MTLIsUsableSize(window)) {
      return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
    }
    return block(application, state, window, UIInterfaceOrientationPortrait == orientation);
  }];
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
    @"ready": @YES,
    @"protocol": @(MTLProtocolVersion),
    @"wdaVersion": MTLUpstreamVersion,
    @"osVersion": osVersion,
  });
}

- (id<FBResponsePayload>)handleCreateSession:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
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
  while (![state.bundleID isEqualToString:bundleID] && deadline.timeIntervalSinceNow > 0) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:MTLLaunchPollInterval]];
    state = [self.foregroundGuard currentState];
  }
  if (application.state <= XCUIApplicationStateNotRunning) {
    return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
  }
  return FBResponseWithObject(@{@"bundleId": bundleID, @"state": state.name});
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
  MTLForegroundState *state = [self.foregroundGuard currentState];
  return FBResponseWithObject(@{@"state": state.name, @"bundleId": state.bundleID ?: (id)NSNull.null});
}

#pragma mark - Reading the screen

- (id<FBResponsePayload>)handleWindowRect:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  return [self withWindow:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state, CGSize window, BOOL isPortrait) {
    return FBResponseWithObject(@{
      @"x": @0,
      @"y": @0,
      @"width": @(window.width),
      @"height": @(window.height),
      @"scale": @(XCUIScreen.mainScreen.scale),
      @"orientation": @(application.interfaceOrientation),
      @"bundleId": state.bundleID ?: (id)NSNull.null,
    });
  }];
}

- (id<FBResponsePayload>)handleScreenshot:(FBRouteRequest *)request
{
  NSString *format = request.parameters[@"format"] ?: @"png";
  BOOL isJPEG = [format isEqualToString:@"jpeg"];
  if (!MTLHasOnly(request, @[], @[@"format"]) || !(isJPEG || [format isEqualToString:@"png"])) {
    return MTLInvalidArgument();
  }
  return [self whenAllowedBeforeAndAfter:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    NSError *error;
    NSData *data = [FBScreenshot takeInOriginalResolutionWithScreenID:XCUIScreen.mainScreen.displayID
                                                   compressionQuality:isJPEG ? MTLJPEGQuality : 1
                                                                  uti:isJPEG ? UTTypeJPEG : UTTypePNG
                                                              timeout:MTLScreenshotTimeout
                                                                error:&error];
    if (nil == data) {
      return FBResponseWithStatus([FBCommandStatus unableToCaptureScreenErrorWithMessage:nil traceback:nil]);
    }
    return FBResponseWithObject(@{
      @"format": format,
      @"data": [data base64EncodedStringWithOptions:(NSDataBase64EncodingOptions)0],
      @"bundleId": state.bundleID ?: (id)NSNull.null,
    });
  }];
}

- (id<FBResponsePayload>)handleSource:(FBRouteRequest *)request
{
  NSString *format = request.parameters[@"format"] ?: @"json";
  BOOL isXML = [format isEqualToString:@"xml"];
  if (!MTLHasOnly(request, @[], @[@"format"]) || !(isXML || [format isEqualToString:@"json"])) {
    return MTLInvalidArgument();
  }
  return [self whenAllowedBeforeAndAfter:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
    id source = isXML
      ? [application fb_xmlRepresentationWithOptions:[FBXMLGenerationOptions new]]
      : [application fb_tree:nil];
    if (nil == source) {
      return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
    }
    return FBResponseWithObject(@{
      @"format": format,
      @"source": source,
      @"bundleId": state.bundleID ?: (id)NSNull.null,
    });
  }];
}

#pragma mark - Acting

- (id<FBResponsePayload>)handleTap:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[@"x", @"y"], @[])) {
    return MTLInvalidArgument();
  }
  return [self pressWithArguments:request.arguments duration:0];
}

- (id<FBResponsePayload>)handleTouchAndHold:(FBRouteRequest *)request
{
  double duration = 0;
  if (!MTLHasOnly(request, @[@"x", @"y", @"duration"], @[])
      || !MTLReadNumber(request.arguments[@"duration"], 0.1, 10, &duration)) {
    return MTLInvalidArgument();
  }
  return [self pressWithArguments:request.arguments duration:duration];
}

// A duration of 0 is a tap.
- (id<FBResponsePayload>)pressWithArguments:(NSDictionary *)arguments duration:(NSTimeInterval)duration
{
  return [self withWindow:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state, CGSize window, BOOL isPortrait) {
    CGPoint point = CGPointZero;
    if (!MTLReadPoint(arguments, @"x", @"y", window, &point)) {
      return MTLInvalidArgument();
    }
    XCUICoordinate *coordinate = [self coordinateAtPoint:point inApplication:application];
    if (nil == coordinate) {
      return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
    }
    if (isPortrait && ![self.foregroundGuard allowsTouchAtPoint:point forState:state]) {
      return MTLTouchBlocked();
    }
    if (duration > 0) {
      [coordinate pressForDuration:duration];
    } else {
      [coordinate tap];
    }
    return FBResponseWithOK();
  }];
}

- (id<FBResponsePayload>)handleDrag:(FBRouteRequest *)request
{
  NSDictionary *arguments = request.arguments;
  double duration = 0;
  if (!MTLHasOnly(request, @[@"fromX", @"fromY", @"toX", @"toY", @"duration"], @[])
      || !MTLReadNumber(arguments[@"duration"], 0, 5, &duration)) {
    return MTLInvalidArgument();
  }
  return [self withWindow:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state, CGSize window, BOOL isPortrait) {
    CGPoint from = CGPointZero;
    CGPoint to = CGPointZero;
    if (!MTLReadPoint(arguments, @"fromX", @"fromY", window, &from) || !MTLReadPoint(arguments, @"toX", @"toY", window, &to)) {
      return MTLInvalidArgument();
    }
    XCUICoordinate *start = [self coordinateAtPoint:from inApplication:application];
    XCUICoordinate *end = [self coordinateAtPoint:to inApplication:application];
    if (nil == start || nil == end) {
      return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
    }
    if (from.y < MTLTopEdge || from.y > window.height - MTLBottomEdge
        || (isPortrait && ![self.foregroundGuard allowsTouchAtPoint:from forState:state])) {
      return MTLTouchBlocked();
    }
    NSError *error;
    BOOL isDone = [application fb_pressAtCoordinate:start
                                        forDuration:duration
                               thenDragToCoordinate:end
                                       withVelocity:XCUIGestureVelocityDefault
                                thenHoldForDuration:0
                                              error:&error];
    return isDone
      ? FBResponseWithOK()
      : FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
  }];
}

- (nullable XCUICoordinate *)coordinateAtPoint:(CGPoint)point inApplication:(XCUIApplication *)application
{
  NSError *error;
  return FBCoordinateWithAnchorOffset(application, CGVectorMake(0, 0), CGVectorMake(point.x, point.y), &error);
}

- (id<FBResponsePayload>)handleKeys:(FBRouteRequest *)request
{
  NSString *text = MTLReadString(request.arguments[@"text"]);
  if (!MTLHasOnly(request, @[@"text"], @[]) || nil == text || text.length > MTLMaxTextLength) {
    return MTLInvalidArgument();
  }
  NSUInteger start = 0;
  while (start < text.length) {
    NSRange range = NSMakeRange(start, MIN(MTLTypingChunkLength, text.length - start));
    range = [text rangeOfComposedCharacterSequencesForRange:range];
    NSString *chunk = [text substringWithRange:range];
    __block BOOL isTyped = NO;
    id<FBResponsePayload> response = [self whenAllowed:^id<FBResponsePayload>(XCUIApplication *application, MTLForegroundState *state) {
      NSError *error;
      isTyped = FBTypeText(chunk, FBConfiguration.sharedInstance.maxTypingFrequency, &error);
      return isTyped
        ? FBResponseWithOK()
        : FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:nil traceback:nil]);
    }];
    if (!isTyped) {
      return response;
    }
    start = NSMaxRange(range);
  }
  return FBResponseWithOK();
}

#pragma mark - Alerts

// Returns the alert which may be read and pressed, or nil with the refusal to answer.
- (nullable FBAlert *)alertWithSource:(NSString **)source
                             bundleID:(NSString **)bundleID
                              refusal:(id<FBResponsePayload> *)refusal
{
  FBAlert *systemAlert = [FBAlert alertWithApplication:XCUIApplication.fb_systemApplication];
  XCUIElement *systemElement = systemAlert.alertElement;
  // Sheets and scroll views of SpringBoard are not alerts: they are its own interface.
  if (nil != systemElement && XCUIElementTypeAlert == systemElement.elementType) {
    XCUIApplication *application = [self.foregroundGuard applicationUnderSystemAlert];
    if (nil == application || ![MTLAccessPolicy alertText:systemAlert.text namesApplication:application.label]) {
      *refusal = MTLForbidden(@"alert not allowed", @"The system alert cannot be attributed to an allowed application");
      return nil;
    }
    *source = @"system";
    *bundleID = application.bundleID;
    return systemAlert;
  }

  MTLForegroundState *state = [self.foregroundGuard currentState];
  NSString *frontBundleID = state.bundleID;
  if (MTLForegroundVerdictAllowed != state.verdict || nil == frontBundleID) {
    *refusal = MTLRefusal(state);
    return nil;
  }
  FBAlert *alert = [FBAlert alertWithApplication:[MTLForegroundGuard applicationWithBundleID:(NSString * _Nonnull)frontBundleID]];
  if (!alert.isPresent) {
    *refusal = FBResponseWithStatus([FBCommandStatus noAlertOpenErrorWithMessage:nil traceback:nil]);
    return nil;
  }
  *source = @"app";
  *bundleID = frontBundleID;
  return alert;
}

- (id<FBResponsePayload>)handleAlert:(FBRouteRequest *)request
{
  if (!MTLHasOnly(request, @[], @[])) {
    return MTLInvalidArgument();
  }
  NSString *source = nil;
  NSString *bundleID = nil;
  id<FBResponsePayload> refusal = MTLRefusal([MTLForegroundState new]);
  FBAlert *alert = [self alertWithSource:&source bundleID:&bundleID refusal:&refusal];
  if (nil == alert) {
    return refusal;
  }
  return FBResponseWithObject(@{
    @"source": source ?: @"",
    @"text": alert.text ?: @"",
    @"buttons": alert.buttonLabels ?: @[],
    @"bundleId": bundleID ?: (id)NSNull.null,
  });
}

- (id<FBResponsePayload>)handleAlertPress:(FBRouteRequest *)request
{
  NSString *button = MTLReadString(request.arguments[@"button"]);
  id expectedText = request.arguments[@"expectedText"];
  if (!MTLHasOnly(request, @[@"button", @"expectedText"], @[]) || nil == button
      || (nil != expectedText && ![expectedText isKindOfClass:NSString.class])) {
    return MTLInvalidArgument();
  }
  NSString *source = nil;
  NSString *bundleID = nil;
  id<FBResponsePayload> refusal = MTLRefusal([MTLForegroundState new]);
  FBAlert *alert = [self alertWithSource:&source bundleID:&bundleID refusal:&refusal];
  if (nil == alert) {
    return refusal;
  }
  NSUInteger matches = 0;
  for (NSString *label in alert.buttonLabels) {
    matches += [label isEqualToString:button] ? 1 : 0;
  }
  if (1 != matches || (nil != expectedText && ![expectedText isEqualToString:alert.text ?: @""])) {
    return MTLInvalidArgument();
  }
  [alert clickAlertButton:button];
  return FBResponseWithOK();
}

@end
