/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <XCTest/XCTest.h>

#include <stdlib.h>

#import "FBRoute.h"
#import "MTLAccessPolicy.h"
#import "MTLCommands.h"
#import "MTLLifetime.h"

static NSString *const MTLToken = @"0123456789abcdef0123456789ABCDEF0123456789abcdef0123456789abcdef";
static const int MTLSystemPID = 50;
static const int MTLAppPID = 100;
static const int MTLOtherPID = 200;
static const int MTLHelperPID = 300;
static const int MTLKeyboardPID = 400;
static const int MTLRunnerPID = 500;

@interface MTLAccessPolicyTests : XCTestCase
@property (nonatomic) MTLAccessPolicy *policy;
@end

@implementation MTLAccessPolicyTests

- (void)setUp
{
  [super setUp];
  self.policy = [self policyWithToken:MTLToken bundles:@"com.example.app,com.example.app-two"];
}

- (MTLAccessPolicy *)policyWithToken:(NSString *)token bundles:(NSString *)bundles
{
  NSMutableDictionary<NSString *, NSString *> *environment = [NSMutableDictionary dictionary];
  environment[@"MTL_TOKEN"] = token;
  environment[@"MTL_ALLOWED_BUNDLES"] = bundles;
  return [MTLAccessPolicy policyWithEnvironment:environment];
}

#pragma mark - Environment

- (void)testValidEnvironment
{
  XCTAssertNotNil(self.policy);
}

- (void)testInvalidTokens
{
  XCTAssertNil([self policyWithToken:nil bundles:@"com.example.app"]);
  NSString *shorter = [MTLToken substringToIndex:63];
  NSArray<NSString *> *tokens = @[
    @"", @"secret", shorter, [MTLToken stringByAppendingString:@"0"], [shorter stringByAppendingString:@"g"],
    [shorter stringByAppendingString:@"\n"], [shorter stringByAppendingString:@" "], [shorter stringByAppendingString:@"\u0660"],
  ];
  for (NSString *token in tokens) {
    XCTAssertNil([self policyWithToken:token bundles:@"com.example.app"], @"%@", token);
  }
}

- (void)testInvalidBundleLists
{
  XCTAssertNil([self policyWithToken:MTLToken bundles:nil]);
  NSArray<NSString *> *lists = @[
    @"", @",", @"*", @"com.example.*", @"example", @"com.example.app,", @",com.example.app", @"com.example.app,,com.example.b",
    @"com.example.app, com.example.b", @"com.example.app\n", @"com..app", @".com.example", @"com.example.", @"com.example/app",
    @"com.apple.springboard", @"com.example.app,com.apple.mobilesafari", @"COM.Apple.Preferences",
    [@"com.example." stringByPaddingToLength:156 withString:@"a" startingAtIndex:0],
  ];
  for (NSString *bundles in lists) {
    XCTAssertNil([self policyWithToken:MTLToken bundles:bundles], @"%@", bundles);
  }
}

- (void)testProcessEnvironmentLosesTheToken
{
  setenv("MTL_TOKEN", MTLToken.UTF8String, 1);
  setenv("MTL_ALLOWED_BUNDLES", "com.example.app", 1);
  XCTAssertNotNil([MTLAccessPolicy policyByConsumingProcessEnvironment]);
  XCTAssertTrue(NULL == getenv("MTL_TOKEN"));
  XCTAssertNil(NSProcessInfo.processInfo.environment[@"MTL_TOKEN"]);
  XCTAssertNil([MTLAccessPolicy policyByConsumingProcessEnvironment]);
  unsetenv("MTL_ALLOWED_BUNDLES");
}

- (void)testInvalidProcessEnvironmentLosesTheTokenToo
{
  unsetenv("MTL_ALLOWED_BUNDLES");
  setenv("MTL_TOKEN", MTLToken.UTF8String, 1);
  XCTAssertNil([MTLAccessPolicy policyByConsumingProcessEnvironment]);
  XCTAssertTrue(NULL == getenv("MTL_TOKEN"));
}

#pragma mark - Token

- (void)testAuthorization
{
  XCTAssertTrue([self.policy isAuthorizedWithHeaderValue:[@"Bearer " stringByAppendingString:MTLToken]]);
}

- (void)testRefusedAuthorization
{
  XCTAssertFalse([self.policy isAuthorizedWithHeaderValue:nil]);
  NSString *lastDigitChanged = [[MTLToken substringToIndex:63] stringByAppendingString:@"e"];
  NSString *firstDigitChanged = [@"1" stringByAppendingString:[MTLToken substringFromIndex:1]];
  NSArray<NSString *> *values = @[
    @"", @"Bearer", @"Bearer ", MTLToken,
    [@"bearer " stringByAppendingString:MTLToken],
    [@"Basic  " stringByAppendingString:MTLToken],
    [@"Bearer  " stringByAppendingString:MTLToken],
    [NSString stringWithFormat:@"Bearer %@ ", MTLToken],
    [NSString stringWithFormat:@"Bearer %@,Bearer %@", MTLToken, MTLToken],
    [@"Bearer " stringByAppendingString:lastDigitChanged],
    [@"Bearer " stringByAppendingString:firstDigitChanged],
    [@"Bearer " stringByAppendingString:MTLToken.lowercaseString],
  ];
  for (NSString *value in values) {
    XCTAssertFalse([self.policy isAuthorizedWithHeaderValue:value], @"%@", value);
  }
}

- (void)testScreenshotsAreOffUnlessAsked
{
  XCTAssertFalse(self.policy.allowsScreenshots);
  NSMutableDictionary<NSString *, NSString *> *environment = [@{@"MTL_TOKEN": MTLToken, @"MTL_ALLOWED_BUNDLES": @"com.example.app"} mutableCopy];
  environment[@"MTL_ALLOW_SCREENSHOTS"] = @"1";
  XCTAssertTrue([MTLAccessPolicy policyWithEnvironment:environment].allowsScreenshots);
  environment[@"MTL_ALLOW_SCREENSHOTS"] = @"0";
  XCTAssertFalse([MTLAccessPolicy policyWithEnvironment:environment].allowsScreenshots);
  for (NSString *value in @[@"", @"yes", @"true", @"2", @" 1", @"1\n"]) {
    environment[@"MTL_ALLOW_SCREENSHOTS"] = value;
    XCTAssertNil([MTLAccessPolicy policyWithEnvironment:environment], @"%@", value);
  }
}

// HMAC-SHA256 computed outside of the runner.
- (void)testProofOfTheToken
{
  NSString *challenge = [@"" stringByPaddingToLength:64 withString:@"0f" startingAtIndex:0];
  XCTAssertEqualObjects([self.policy proofForChallenge:challenge], @"f22a6f583a937da22c74f4f52b626c272424260a8dbe23a30aff986323f967c5");
  XCTAssertFalse([[self.policy proofForChallenge:challenge] containsString:MTLToken.lowercaseString]);
  NSArray<NSString *> *invalid = @[@"", [challenge substringFromIndex:1], [challenge stringByAppendingString:@"0"], challenge.uppercaseString,
                                   [[challenge substringFromIndex:1] stringByAppendingString:@"g"], MTLToken];
  for (NSString *value in invalid) {
    XCTAssertNil([self.policy proofForChallenge:value], @"%@", value);
  }
  XCTAssertNil([self.policy proofForChallenge:nil]);
}

- (void)testDescriptionDoesNotHoldTheToken
{
  XCTAssertFalse([self.policy.description containsString:MTLToken]);
  XCTAssertFalse([self.policy.debugDescription containsString:MTLToken]);
}

#pragma mark - Bundle ids

- (void)testBundleIDsAreExact
{
  XCTAssertTrue([self.policy allowsBundleID:@"com.example.app"]);
  XCTAssertTrue([self.policy allowsBundleID:@"com.example.app-two"]);
  XCTAssertFalse([self.policy allowsBundleID:nil]);
  for (NSString *bundleID in @[@"", @"com.example", @"com.example.App", @"com.example.app.", @"com.example.app.extension", @"com.example.appx", @"unknown"]) {
    XCTAssertFalse([self.policy allowsBundleID:bundleID], @"%@", bundleID);
  }
}

#pragma mark - Foreground

// An allowed application which covers the whole screen.
- (MTLForegroundObservation *)observation
{
  MTLForegroundObservation *observation = [MTLForegroundObservation new];
  observation.systemPID = MTLSystemPID;
  observation.runnerPID = MTLRunnerPID;
  observation.frontPID = MTLAppPID;
  observation.isPortrait = YES;
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLSystemPID): @"com.apple.springboard"};
  observation.pointPIDs = @[@(MTLAppPID), @(MTLAppPID), @(MTLAppPID), @(MTLAppPID)];
  return observation;
}

- (void)assertObservation:(MTLForegroundObservation *)observation isRefusedWith:(MTLForegroundVerdict)expected
{
  NSString *bundleID = nil;
  int processIdentifier = 0;
  XCTAssertEqual([self.policy verdictForObservation:observation bundleID:&bundleID processIdentifier:&processIdentifier], expected);
  XCTAssertNil(bundleID);
  XCTAssertEqual(processIdentifier, 0);
}

- (void)assertObservationIsAllowed:(MTLForegroundObservation *)observation
{
  NSString *bundleID = nil;
  int processIdentifier = 0;
  XCTAssertEqual([self.policy verdictForObservation:observation bundleID:&bundleID processIdentifier:&processIdentifier],
                 MTLForegroundVerdictAllowed);
  XCTAssertEqualObjects(bundleID, @"com.example.app");
  XCTAssertEqual(processIdentifier, MTLAppPID);
}

- (void)testAllowedApplicationInFront
{
  [self assertObservationIsAllowed:[self observation]];
  XCTAssertEqualObjects([MTLAccessPolicy ownersInObservation:[self observation]], @[@"com.example.app"]);
}

- (void)testEmptyObservationIsUndetermined
{
  [self assertObservation:[MTLForegroundObservation new] isRefusedWith:MTLForegroundVerdictUndetermined];
}

- (void)testFailedLookupsAreUndetermined
{
  MTLForegroundObservation *observation = [self observation];
  observation.systemPID = 0;
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];

  observation = [self observation];
  observation.frontPID = 0;
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];

  observation = [self observation];
  observation.pointPIDs = @[@(MTLAppPID), @0, @(MTLAppPID)];
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];

  observation = [self observation];
  observation.pointPIDs = @[];
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];

  observation = [self observation];
  observation.activeBundleIDs = @{};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];

  observation = [self observation];
  observation.activeBundleIDs = @{@(MTLAppPID): @"unknown"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];
}

- (void)testHomeScreenIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.frontPID = MTLSystemPID;
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

- (void)testSystemAlertOverTheApplicationIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.pointPIDs = @[@(MTLAppPID), @(MTLSystemPID), @(MTLAppPID)];
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

- (void)testOtherApplicationIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.other"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

- (void)testOtherApplicationNextToTheAllowedOneIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"com.example.other"};
  observation.pointPIDs = @[@(MTLAppPID), @(MTLOtherPID)];
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

// C1: an application can be active and draw nothing that the points see.
- (void)testHiddenActiveApplicationIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"com.example.other"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"com.example.app-two"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"unknown"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];
}

- (void)testRunnerAndKeyboardMayBeActive
{
  MTLForegroundObservation *observation = [self observation];
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLRunnerPID): @"com.facebook.WebDriverAgentRunner.xctrunner",
                                  @(MTLKeyboardPID): @"com.apple.InputUI"};
  [self assertObservationIsAllowed:observation];
}

// C1: a process which is not an application, and is not the keyboard, is refused anywhere on the screen.
- (void)testUnknownProcessOnScreenIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.pointPIDs = @[@(MTLAppPID), @(MTLAppPID), @(MTLHelperPID)];
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];
  observation.ownerBundleIDs = @{@(MTLHelperPID): @"unknown"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];
  for (NSString *owner in @[@"com.apple.sharing.ShareSheetUI", @"com.apple.mobileslideshow.photospicker",
                            @"com.apple.SafariViewService", @"com.apple.AuthenticationServicesCore.AuthenticationServicesAgent",
                            @"com.apple.InputUI.extension", @"com.example.app"]) {
    observation.ownerBundleIDs = @{@(MTLHelperPID): owner};
    [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
  }
}

// C1, C6: the main point is checked like the others. Web content is never taken for the application.
- (void)testOtherProcessInFrontIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.frontPID = MTLHelperPID;
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];
  observation.ownerBundleIDs = @{@(MTLHelperPID): @"com.apple.WebKit.WebContent"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];

  observation = [self observation];
  observation.pointPIDs = @[@(MTLAppPID), @(MTLHelperPID)];
  observation.ownerBundleIDs = @{@(MTLHelperPID): @"com.apple.WebKit.WebContent"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

// The keyboard is the only other process which may be seen, and only when identified.
- (void)testKeyboardOverTheApplication
{
  MTLForegroundObservation *observation = [self observation];
  observation.pointPIDs = @[@(MTLAppPID), @(MTLKeyboardPID), @(MTLKeyboardPID)];
  observation.ownerBundleIDs = @{@(MTLKeyboardPID): @"com.apple.InputUI"};
  [self assertObservationIsAllowed:observation];
  XCTAssertEqualObjects([MTLAccessPolicy ownersInObservation:observation], (@[@"com.apple.InputUI", @"com.example.app"]));

  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLKeyboardPID): @"com.apple.InputUI"};
  observation.ownerBundleIDs = @{};
  [self assertObservationIsAllowed:observation];

  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app"};
  observation.ownerBundleIDs = @{@(MTLKeyboardPID): @"com.apple.inputui"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

// C4
- (void)testOnlyPortraitIsAllowed
{
  MTLForegroundObservation *observation = [self observation];
  observation.isPortrait = NO;
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotPortrait];
}

#pragma mark - Touches

- (void)testTouchesBelongToTheApplicationOnly
{
  XCTAssertTrue(([MTLAccessPolicy areAllOwners:@[@(MTLAppPID), @(MTLAppPID)] equalToPID:MTLAppPID]));
  XCTAssertFalse(([MTLAccessPolicy areAllOwners:@[@(MTLAppPID), @(MTLKeyboardPID)] equalToPID:MTLAppPID]));
  XCTAssertFalse(([MTLAccessPolicy areAllOwners:@[@(MTLAppPID), @(MTLHelperPID)] equalToPID:MTLAppPID]));
  XCTAssertFalse(([MTLAccessPolicy areAllOwners:@[@(MTLAppPID), @0] equalToPID:MTLAppPID]));
  XCTAssertFalse(([MTLAccessPolicy areAllOwners:@[@(MTLSystemPID)] equalToPID:MTLAppPID]));
  XCTAssertFalse(([MTLAccessPolicy areAllOwners:@[] equalToPID:MTLAppPID]));
  XCTAssertFalse(([MTLAccessPolicy areAllOwners:@[@0] equalToPID:0]));
}

- (void)testGridCoversTheScreenBelowTheStatusBar
{
  CGSize size = CGSizeMake(393, 852);
  NSArray<NSValue *> *grid = [MTLAccessPolicy gridForScreenSize:size];
  XCTAssertGreaterThan(grid.count, 100u);
  for (NSValue *value in grid) {
    CGPoint point = value.CGPointValue;
    XCTAssertTrue(point.x > 0 && point.x < size.width && point.y >= 62 && point.y < size.height, @"%@", value);
    // Inside the rounded display, whatever the radius of its corners up to 62 points.
    CGFloat centerX = MIN(MAX(point.x, (CGFloat)62), size.width - 62);
    CGFloat centerY = MIN(MAX(point.y, (CGFloat)62), size.height - 62);
    XCTAssertLessThanOrEqual(hypot(point.x - centerX, point.y - centerY), 56.5, @"%@", value);
  }
  // Every point below the status bar, corners included, has a sampled point near it.
  for (CGFloat y = 68; y <= size.height - 6; y += 7) {
    for (CGFloat x = 6; x <= size.width - 6; x += 7) {
      CGFloat nearest = INFINITY;
      for (NSValue *value in grid) {
        nearest = MIN(nearest, hypot(value.CGPointValue.x - x, value.CGPointValue.y - y));
      }
      XCTAssertLessThanOrEqual(nearest, 32.0, @"%@", NSStringFromCGPoint(CGPointMake(x, y)));
    }
  }
  // The bottom corners of the display have no owner: they are not sampled.
  for (NSValue *value in grid) {
    XCTAssertFalse(value.CGPointValue.y > 830 && (value.CGPointValue.x < 15 || value.CGPointValue.x > 378), @"%@", value);
  }
  XCTAssertEqual([MTLAccessPolicy gridForScreenSize:CGSizeZero].count, 0u);
  XCTAssertEqual([MTLAccessPolicy gridForScreenSize:CGSizeMake(INFINITY, 800)].count, 0u);
}

// The end and the way of a drag are checked, not only its start.
- (void)testPathOfADrag
{
  NSArray<NSValue *> *path = [MTLAccessPolicy pathFromPoint:CGPointMake(100, 700) toPoint:CGPointMake(100, 200)];
  XCTAssertTrue(CGPointEqualToPoint(path.firstObject.CGPointValue, CGPointMake(100, 700)));
  XCTAssertTrue(CGPointEqualToPoint(path.lastObject.CGPointValue, CGPointMake(100, 200)));
  for (NSUInteger index = 1; index < path.count; index++) {
    CGPoint a = path[index - 1].CGPointValue;
    CGPoint b = path[index].CGPointValue;
    XCTAssertLessThanOrEqual(hypot(b.x - a.x, b.y - a.y), 20.0001);
  }
  XCTAssertEqual([MTLAccessPolicy pathFromPoint:CGPointMake(5, 5) toPoint:CGPointMake(5, 5)].count, 2u);
  XCTAssertEqual([MTLAccessPolicy pathFromPoint:CGPointMake(NAN, 5) toPoint:CGPointMake(5, 5)].count, 0u);
}

// F1
- (void)testSystemEdgeZones
{
  CGSize size = CGSizeMake(393, 852);
  XCTAssertTrue([MTLAccessPolicy allowsTapAtPoint:CGPointMake(100, 62) screenSize:size]);
  XCTAssertTrue([MTLAccessPolicy allowsTapAtPoint:CGPointMake(100, 851) screenSize:size]);
  XCTAssertFalse([MTLAccessPolicy allowsTapAtPoint:CGPointMake(100, 61) screenSize:size]);
  XCTAssertFalse([MTLAccessPolicy allowsTapAtPoint:CGPointMake(100, 852) screenSize:size]);
  XCTAssertFalse([MTLAccessPolicy allowsTapAtPoint:CGPointMake(393, 400) screenSize:size]);
  XCTAssertFalse([MTLAccessPolicy allowsTapAtPoint:CGPointMake(NAN, 400) screenSize:size]);
  XCTAssertTrue([MTLAccessPolicy allowsDragAtPoint:CGPointMake(100, 72) screenSize:size]);
  XCTAssertTrue([MTLAccessPolicy allowsDragAtPoint:CGPointMake(100, 808) screenSize:size]);
  XCTAssertFalse([MTLAccessPolicy allowsDragAtPoint:CGPointMake(100, 71) screenSize:size]);
  XCTAssertFalse([MTLAccessPolicy allowsDragAtPoint:CGPointMake(100, 809) screenSize:size]);
  XCTAssertTrue(CGRectEqualToRect([MTLAccessPolicy maskedRectForScreenSize:size], CGRectMake(0, 0, 393, 62)));
}

#pragma mark - Labels

// C3
- (void)testPasteCommands
{
  for (NSString *label in @[@"Paste", @"paste", @"Coller", @"Pegar", @"Einsetzen", @"Einfügen", @"Incolla", @"Colar", @"Plakken",
                            @"Paste and Go", @"Coller et aller", @"AutoFill", @"Remplissage auto", @"Remplissage automatique",
                            @"Autorrelleno", @"Automatisch ausfüllen", @"Compilazione automatica", @"Preenchimento automático",
                            @"  Coller  ", @"Paste\u00a0and Match Style"]) {
    XCTAssertTrue([MTLAccessPolicy isPasteLabel:label], @"%@", label);
  }
  for (NSString *label in @[@"", @"Copy", @"Copier", @"Cut", @"Collection", @"Pastel", @"Colarinho", @"Select All", @"Share", @"Pegasus"]) {
    XCTAssertFalse([MTLAccessPolicy isPasteLabel:label], @"%@", label);
  }
  XCTAssertFalse([MTLAccessPolicy isPasteLabel:nil]);
}

// C2: the runner can refuse, never grant.
- (void)testRefusalLabels
{
  for (NSString *label in @[@"Don’t Allow", @"Don't Allow", @"don’t allow", @"Ne pas autoriser", @"Ne\u00a0pas autoriser",
                            @"Ask App Not to Track", @"Demander à l’app de ne pas me suivre", @"Cancel", @"Annuler", @"Not Now",
                            @"No permitir", @"Nicht erlauben", @"Non consentire", @"Não permitir", @"Don’t Allow Paste"]) {
    XCTAssertTrue([MTLAccessPolicy isRefusalLabel:label], @"%@", label);
  }
  for (NSString *label in @[@"", @"OK", @"Allow", @"Autoriser", @"Allow Full Access", @"Autoriser l’accès complet",
                            @"Limit Access…", @"Allow While Using App", @"Allow Once", @"Allow Paste", @"Autoriser le collage",
                            @"Continue", @"Settings", @"Réglages", @"Don’t Allow Allow", @"Keep Only While Using"]) {
    XCTAssertFalse([MTLAccessPolicy isRefusalLabel:label], @"%@", label);
  }
  XCTAssertFalse([MTLAccessPolicy isRefusalLabel:nil]);
}

#pragma mark - System alerts

- (MTLForegroundObservation *)alertObservation
{
  MTLForegroundObservation *observation = [MTLForegroundObservation new];
  observation.systemPID = MTLSystemPID;
  observation.runnerPID = MTLRunnerPID;
  observation.activeBundleIDs = @{@(MTLSystemPID): @"com.apple.springboard", @(MTLAppPID): @"com.example.app"};
  return observation;
}

// C2, GPT 2: the application must be the only one which can be named, and named first.
- (void)testSystemAlertAttribution
{
  NSDictionary *names = @{@"com.example.app": @"Notes"};
  MTLForegroundObservation *observation = [self alertObservation];
  for (NSString *text in @[@"\u201cNotes\u201d Would Like to Send You Notifications\nThey may include alerts.",
                           @"\u00ab\u00a0Notes\u00a0\u00bb souhaite acc\u00e9der \u00e0 vos photos",
                           @"Allow \u201cNotes\u201d to use your location?",
                           @"\u201eNotes\u201c m\u00f6chte dir Mitteilungen senden",
                           @"\u201cNotes\u201d would like to paste from \u201cMail\u201d"]) {
    XCTAssertEqualObjects([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:names], @"com.example.app", @"%@", text);
  }
  for (NSString *text in @[@"", @"Notes", @"Trust This Computer?", @"\u201cMail\u201d would like to paste from \u201cNotes\u201d",
                           @"\u201cMyNotes\u201d Would Like to Send You Notifications", @"Low Battery\n20% remaining",
                           @"\u201cnotes\u201d Would Like to Send You Notifications"]) {
    XCTAssertNil([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:names], @"%@", text);
  }
  XCTAssertNil([self.policy bundleIDForSystemAlertText:nil observation:observation foregroundNames:names]);
}

- (void)testSystemAlertNeedsASingleApplication
{
  NSString *text = @"\u201cNotes\u201d Would Like to Send You Notifications";
  NSDictionary *names = @{@"com.example.app": @"Notes"};
  MTLForegroundObservation *observation = [self alertObservation];

  // iOS can leave the application out of the list. The runner and the keyboard do not count.
  for (NSDictionary<NSNumber *, NSString *> *active in @[@{}, @{@(MTLSystemPID): @"com.apple.springboard"},
                                                         @{@(MTLRunnerPID): @"com.example.runner", @(MTLKeyboardPID): @"com.apple.InputUI"}]) {
    observation.activeBundleIDs = active;
    XCTAssertEqualObjects([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:names], @"com.example.app");
  }
  for (NSDictionary<NSNumber *, NSString *> *active in @[@{@(MTLOtherPID): @"unknown"}, @{@(MTLOtherPID): @"com.example.other"},
                                                         @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"com.example.app-two"}]) {
    observation.activeBundleIDs = active;
    XCTAssertNil([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:names], @"%@", active);
  }

  observation = [self alertObservation];
  XCTAssertNil([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:@{}]);
  XCTAssertNil([self.policy bundleIDForSystemAlertText:text observation:observation
                                       foregroundNames:(@{@"com.example.app": @"Notes", @"com.example.app-two": @"Mail"})]);
  XCTAssertNil([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:@{@"com.example.other": @"Notes"}]);
  XCTAssertNil([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:@{@"com.example.app": @""}]);
  observation.systemPID = 0;
  XCTAssertNil([self.policy bundleIDForSystemAlertText:text observation:observation foregroundNames:names]);
}

#pragma mark - Typing

- (void)testTypedText
{
  NSString *loneSurrogate = [NSString stringWithCharacters:(const unichar[]){0xD83D, 0x61} length:2];
  NSString *loneLowSurrogate = [NSString stringWithCharacters:(const unichar[]){0x61, 0xDE00} length:2];
  NSArray<NSString *> *allowed = @[@"hello", @"line\nnext\ttab\b", @"\u00e9t\u00e9 \U0001F600 \U0001F44D\U0001F3FD",
                                   @"\U0001F468\u200D\U0001F469\u200D\U0001F467"];
  for (NSUInteger index = 0; index < allowed.count; index++) {
    XCTAssertTrue([MTLAccessPolicy allowsTypingText:allowed[index]], @"allowed text %lu", (unsigned long)index);
  }
  NSArray<NSString *> *refused = @[@"", @"a\x01", @"\x1b", @"a\r", @"\uF700", @"\uE000", @"a\x7f", loneSurrogate, loneLowSurrogate];
  for (NSUInteger index = 0; index < refused.count; index++) {
    XCTAssertFalse([MTLAccessPolicy allowsTypingText:refused[index]], @"refused text %lu", (unsigned long)index);
  }
}

#pragma mark - Routes

- (void)testRouteListIsTheDocumentedOne
{
  MTLLifetime *lifetime = (MTLLifetime * _Nonnull)[MTLLifetime lifetimeWithEnvironment:@{@"MTL_MAX_SECONDS": @"60"} startTime:1];
  NSMutableArray<NSString *> *actual = [NSMutableArray array];
  for (FBRoute *route in [[[MTLCommands alloc] initWithPolicy:self.policy lifetime:lifetime] routes]) {
    [actual addObject:[NSString stringWithFormat:@"%@ %@", route.verb, route.path]];
  }
  NSArray<NSString *> *expected = @[
    @"GET /status",
    @"POST /session",
    @"DELETE /session/:sessionID",
    @"POST /session/:sessionID/wda/apps/launch",
    @"POST /session/:sessionID/wda/apps/terminate",
    @"GET /session/:sessionID/wda/activeAppInfo",
    @"GET /session/:sessionID/window/rect",
    @"GET /session/:sessionID/screenshot",
    @"GET /session/:sessionID/source",
    @"POST /session/:sessionID/wda/tap",
    @"POST /session/:sessionID/wda/touchAndHold",
    @"POST /session/:sessionID/wda/dragfromtoforduration",
    @"POST /session/:sessionID/wda/keys",
    @"GET /session/:sessionID/alert",
    @"POST /session/:sessionID/alert/press",
  ];
  XCTAssertEqualObjects(actual, expected);
}

@end

#pragma mark -

static const uint64_t MTLSecond = NSEC_PER_SEC;
static const uint64_t MTLStart = 1000ull * NSEC_PER_SEC;

@interface MTLLifetimeTests : XCTestCase
@end

@implementation MTLLifetimeTests

- (MTLLifetime *)lifetimeWithSeconds:(NSString *)seconds
{
  return (MTLLifetime * _Nonnull)[MTLLifetime lifetimeWithEnvironment:@{@"MTL_MAX_SECONDS": seconds} startTime:MTLStart];
}

- (void)testEnvironment
{
  for (NSString *value in @[@"60", @"600", @"7200"]) {
    XCTAssertNotNil([MTLLifetime lifetimeWithEnvironment:@{@"MTL_MAX_SECONDS": value} startTime:MTLStart], @"%@", value);
  }
  for (NSString *value in @[@"", @"59", @"7201", @"0", @"-60", @"60.5", @" 60", @"0060", @"6e2", @"abc", @"99999999999999999999"]) {
    XCTAssertNil([MTLLifetime lifetimeWithEnvironment:@{@"MTL_MAX_SECONDS": value} startTime:MTLStart], @"%@", value);
  }
  XCTAssertNil([MTLLifetime lifetimeWithEnvironment:@{} startTime:MTLStart]);
}

// C5: the runner ends at its deadline, whatever its client does.
- (void)testDeadline
{
  MTLLifetime *lifetime = [self lifetimeWithSeconds:@"60"];
  XCTAssertEqual([lifetime remainingSecondsAtTime:MTLStart], 60u);
  for (uint64_t second = 5; second < 60; second += 5) {
    [lifetime recordRequestAtTime:MTLStart + second * MTLSecond];
    XCTAssertEqual([lifetime stateAtTime:MTLStart + second * MTLSecond], MTLLifetimeStateRunning);
  }
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 60 * MTLSecond], MTLLifetimeStateExpired);
  [lifetime recordRequestAtTime:MTLStart + 60 * MTLSecond];
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 61 * MTLSecond], MTLLifetimeStateExpired);
  XCTAssertEqual([lifetime remainingSecondsAtTime:MTLStart + 61 * MTLSecond], 0u);
}

// C5: the runner ends soon without a request of its client, and a late request does not bring it back.
- (void)testSilence
{
  MTLLifetime *lifetime = [self lifetimeWithSeconds:@"600"];
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 20 * MTLSecond], MTLLifetimeStateRunning);
  [lifetime recordRequestAtTime:MTLStart + 15 * MTLSecond];
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 35 * MTLSecond], MTLLifetimeStateRunning);
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 36 * MTLSecond], MTLLifetimeStateSilent);
  [lifetime recordRequestAtTime:MTLStart + 37 * MTLSecond];
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 37 * MTLSecond], MTLLifetimeStateSilent);
}

// F4: a request recorded after the time was read must not look like a very long silence.
- (void)testRequestAfterTheReadingOfTheTime
{
  MTLLifetime *lifetime = [self lifetimeWithSeconds:@"600"];
  [lifetime recordRequestAtTime:MTLStart + 10 * MTLSecond];
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 9 * MTLSecond], MTLLifetimeStateRunning);
  [lifetime recordRequestAtTime:MTLStart + 5 * MTLSecond];
  XCTAssertEqual(lifetime.lastRequestTime, MTLStart + 10 * MTLSecond);
}

// C5: a stop cannot be undone.
- (void)testStop
{
  MTLLifetime *lifetime = [self lifetimeWithSeconds:@"600"];
  [lifetime stop];
  XCTAssertFalse(lifetime.allowsActions);
  [lifetime recordRequestAtTime:MTLStart + MTLSecond];
  XCTAssertEqual([lifetime stateAtTime:MTLStart + MTLSecond], MTLLifetimeStateStopping);
  XCTAssertEqual([lifetime stateAtTime:MTLStart + 700 * MTLSecond], MTLLifetimeStateStopping);
}

@end
