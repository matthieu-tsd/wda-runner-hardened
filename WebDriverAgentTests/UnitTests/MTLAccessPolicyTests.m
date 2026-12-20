/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <XCTest/XCTest.h>

#include <stdlib.h>

#import "FBRoute.h"
#import "MTLAccessPolicy.h"
#import "MTLCommands.h"

static NSString *const MTLToken = @"0123456789abcdef0123456789ABCDEF0123456789abcdef0123456789abcdef";
static const int MTLSystemPID = 50;
static const int MTLAppPID = 100;
static const int MTLOtherPID = 200;
static const int MTLHelperPID = 300;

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
  observation.frontPID = MTLAppPID;
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app"};
  observation.otherPointPIDs = @[@(MTLAppPID), @(MTLAppPID)];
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

- (void)testAllowedApplicationInFront
{
  NSString *bundleID = nil;
  int processIdentifier = 0;
  XCTAssertEqual([self.policy verdictForObservation:[self observation] bundleID:&bundleID processIdentifier:&processIdentifier],
                 MTLForegroundVerdictAllowed);
  XCTAssertEqualObjects(bundleID, @"com.example.app");
  XCTAssertEqual(processIdentifier, MTLAppPID);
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
  observation.otherPointPIDs = @[@(MTLAppPID), @0];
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
  observation.activeBundleIDs = @{@(MTLSystemPID): @"com.apple.springboard"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

- (void)testSystemAlertOverTheApplicationIsRefused
{
  MTLForegroundObservation *observation = [self observation];
  observation.activeBundleIDs = @{@(MTLSystemPID): @"com.apple.springboard", @(MTLAppPID): @"com.example.app"};
  observation.otherPointPIDs = @[@(MTLSystemPID), @(MTLAppPID)];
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
  observation.otherPointPIDs = @[@(MTLAppPID), @(MTLOtherPID)];
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

- (void)testKeyboardOverTheApplicationIsAccepted
{
  MTLForegroundObservation *observation = [self observation];
  observation.otherPointPIDs = @[@(MTLAppPID), @(MTLHelperPID)];
  XCTAssertEqual([self.policy verdictForObservation:observation bundleID:NULL processIdentifier:NULL], MTLForegroundVerdictAllowed);
}

- (void)testWebContent
{
  MTLForegroundObservation *observation = [self observation];
  observation.frontPID = MTLHelperPID;
  observation.frontOwnerBundleID = @"com.apple.WebKit.WebContent";
  NSString *bundleID = nil;
  int processIdentifier = 0;
  XCTAssertEqual([self.policy verdictForObservation:observation bundleID:&bundleID processIdentifier:&processIdentifier],
                 MTLForegroundVerdictAllowed);
  XCTAssertEqualObjects(bundleID, @"com.example.app");
  XCTAssertEqual(processIdentifier, MTLAppPID);

  // Two applications: it could belong to any of them.
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"com.example.other"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];

  // The single application is not allowed.
  observation.activeBundleIDs = @{@(MTLOtherPID): @"com.example.other"};
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictNotAllowed];
}

- (void)testOtherProcessInFrontIsUndetermined
{
  MTLForegroundObservation *observation = [self observation];
  observation.frontPID = MTLHelperPID;
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];
  observation.frontOwnerBundleID = @"com.apple.mobileslideshow.photospicker";
  [self assertObservation:observation isRefusedWith:MTLForegroundVerdictUndetermined];
}

#pragma mark - Touches

- (void)testTouches
{
  MTLForegroundObservation *observation = [self observation];
  observation.activeBundleIDs = @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"com.example.other"};
  XCTAssertTrue([MTLAccessPolicy allowsTouchOwnedByPID:MTLAppPID forApplicationPID:MTLAppPID observation:observation]);
  XCTAssertTrue([MTLAccessPolicy allowsTouchOwnedByPID:MTLHelperPID forApplicationPID:MTLAppPID observation:observation]);
  XCTAssertFalse([MTLAccessPolicy allowsTouchOwnedByPID:MTLSystemPID forApplicationPID:MTLAppPID observation:observation]);
  XCTAssertFalse([MTLAccessPolicy allowsTouchOwnedByPID:MTLOtherPID forApplicationPID:MTLAppPID observation:observation]);
  XCTAssertFalse([MTLAccessPolicy allowsTouchOwnedByPID:0 forApplicationPID:MTLAppPID observation:observation]);
  XCTAssertFalse([MTLAccessPolicy allowsTouchOwnedByPID:MTLAppPID forApplicationPID:0 observation:observation]);
}

#pragma mark - System alerts

- (void)testSystemAlertIsRefusedIfAnotherApplicationIsActive
{
  MTLForegroundObservation *observation = [self observation];
  XCTAssertTrue([self.policy allowsSystemAlertForObservation:observation]);

  NSArray<NSDictionary<NSNumber *, NSString *> *> *accepted = @[
    @{},
    @{@(MTLSystemPID): @"com.apple.springboard"},
    @{@(MTLSystemPID): @"com.apple.springboard", @(MTLAppPID): @"com.example.app"},
  ];
  for (NSDictionary<NSNumber *, NSString *> *activeBundleIDs in accepted) {
    observation.activeBundleIDs = activeBundleIDs;
    XCTAssertTrue([self.policy allowsSystemAlertForObservation:observation], @"%@", activeBundleIDs);
  }

  NSArray<NSDictionary<NSNumber *, NSString *> *> *refused = @[
    @{@(MTLAppPID): @"unknown"},
    @{@(MTLAppPID): @"com.example.other"},
    @{@(MTLAppPID): @"com.example.app", @(MTLOtherPID): @"com.example.other"},
  ];
  for (NSDictionary<NSNumber *, NSString *> *activeBundleIDs in refused) {
    observation.activeBundleIDs = activeBundleIDs;
    XCTAssertFalse([self.policy allowsSystemAlertForObservation:observation], @"%@", activeBundleIDs);
  }

  observation = [self observation];
  observation.systemPID = 0;
  XCTAssertFalse([self.policy allowsSystemAlertForObservation:observation]);
}

- (void)testAlertTextNamesTheApplication
{
  for (NSString *text in @[@"\u201cNotes\u201d Would Like to Send You Notifications", @"Notes", @"Autoriser \u00ab\u00a0Notes\u00a0\u00bb ?", @"NotesX and Notes"]) {
    XCTAssertTrue([MTLAccessPolicy alertText:text namesApplication:@"Notes"], @"%@", text);
  }
  for (NSString *text in @[@"", @"Trust This Computer?", @"NotesX", @"MyNotes", @"notes", @"20% battery remaining"]) {
    XCTAssertFalse([MTLAccessPolicy alertText:text namesApplication:@"Notes"], @"%@", text);
  }
  XCTAssertFalse([MTLAccessPolicy alertText:nil namesApplication:@"Notes"]);
  XCTAssertFalse([MTLAccessPolicy alertText:@"a" namesApplication:nil]);
  XCTAssertFalse([MTLAccessPolicy alertText:@"a" namesApplication:@""]);
  XCTAssertFalse([MTLAccessPolicy alertText:@"a" namesApplication:@"a"]);
}

#pragma mark - Routes

- (void)testRouteListIsTheDocumentedOne
{
  NSMutableArray<NSString *> *actual = [NSMutableArray array];
  for (FBRoute *route in [[[MTLCommands alloc] initWithPolicy:self.policy] routes]) {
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
