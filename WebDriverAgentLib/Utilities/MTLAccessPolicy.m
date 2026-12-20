/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "MTLAccessPolicy.h"

#import <CommonCrypto/CommonHMAC.h>
#import <UIKit/UIKit.h>

#include <math.h>
#include <stdlib.h>
#include <string.h>

static NSString *const MTLTokenVariable = @"MTL_TOKEN";
static NSString *const MTLAllowedBundlesVariable = @"MTL_ALLOWED_BUNDLES";
static NSString *const MTLAllowScreenshotsVariable = @"MTL_ALLOW_SCREENSHOTS";
static NSString *const MTLAuthorizationPrefix = @"Bearer ";
static NSString *const MTLProofPrefix = @"mtl-runner-proof:";
static NSString *const MTLKeyboardBundleID = @"com.apple.InputUI";
static NSString *const MTLUnknownBundleID = @"unknown";
static const NSUInteger MTLTokenLength = 64;
static const NSUInteger MTLMaxBundleIDLength = 155;

// The status bar and the Dynamic Island end at 59 points on the largest models.
static const CGFloat MTLStatusBarHeight = 62;
static const CGFloat MTLDragTopMargin = 72;
static const CGFloat MTLDragBottomMargin = 44;
static const CGFloat MTLGridMargin = 6;
static const CGFloat MTLGridStep = 44;
static const CGFloat MTLPathStep = 20;
// The corners of the display are rounded: 62 points on the largest models. Nothing is shown outside.
static const CGFloat MTLCornerRadius = 62;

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

static BOOL MTLIsFinitePoint(CGPoint point)
{
  return isfinite(point.x) && isfinite(point.y);
}

// Values from `start` to `end`, both included, at most `step` apart.
// A point outside the rounded display has no owner: it is moved inside, along the diagonal of its corner.
static CGPoint MTLInsideCorners(CGPoint point, CGSize size)
{
  CGFloat centerX = MIN(MAX(point.x, MTLCornerRadius), size.width - MTLCornerRadius);
  CGFloat centerY = MIN(MAX(point.y, MTLCornerRadius), size.height - MTLCornerRadius);
  CGFloat dx = point.x - centerX;
  CGFloat dy = point.y - centerY;
  CGFloat distance = hypot(dx, dy);
  CGFloat limit = MTLCornerRadius - MTLGridMargin;
  if (distance <= limit + (CGFloat)0.5) {
    return point;
  }
  return CGPointMake(centerX + dx * limit / distance, centerY + dy * limit / distance);
}

static NSArray<NSNumber *> *MTLSteps(CGFloat start, CGFloat end, CGFloat step)
{
  NSUInteger intervals = MAX((NSUInteger)ceil((end - start) / step), (NSUInteger)1);
  NSMutableArray<NSNumber *> *result = [NSMutableArray array];
  for (NSUInteger index = 0; index <= intervals; index++) {
    [result addObject:@(start + (end - start) * (CGFloat)index / (CGFloat)intervals)];
  }
  return result.copy;
}

@implementation MTLForegroundObservation

- (instancetype)init
{
  if ((self = [super init])) {
    _activeBundleIDs = @{};
    _pointPIDs = @[];
    _ownerBundleIDs = @{};
  }
  return self;
}

@end

@interface MTLAccessPolicy ()
@property (nonatomic, copy, readonly) NSData *expectedHeader;
@property (nonatomic, copy, readonly) NSData *tokenBytes;
@end

@implementation MTLAccessPolicy

+ (NSString *)keyboardBundleID
{
  return MTLKeyboardBundleID;
}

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
  NSString *screenshots = environment[MTLAllowScreenshotsVariable] ?: @"0";
  BOOL allowsScreenshots = [screenshots isEqualToString:@"1"];
  if (!allowsScreenshots && ![screenshots isEqualToString:@"0"]) {
    return nil;
  }
  return [[self alloc] initWithToken:token bundleIDs:bundleIDs allowsScreenshots:allowsScreenshots];
}

+ (instancetype)policyByConsumingProcessEnvironment
{
  MTLAccessPolicy *policy = [self policyWithEnvironment:NSProcessInfo.processInfo.environment];
  unsetenv("MTL_TOKEN");
  return policy;
}

- (instancetype)initWithToken:(NSString *)token bundleIDs:(NSArray<NSString *> *)bundleIDs allowsScreenshots:(BOOL)allowsScreenshots
{
  if ((self = [super init])) {
    NSString *header = [MTLAuthorizationPrefix stringByAppendingString:token];
    _expectedHeader = (NSData * _Nonnull)[header dataUsingEncoding:NSUTF8StringEncoding];
    _tokenBytes = (NSData * _Nonnull)[token dataUsingEncoding:NSUTF8StringEncoding];
    _allowedBundleIDs = [NSSet setWithArray:bundleIDs];
    _allowsScreenshots = allowsScreenshots;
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

- (NSString *)proofForChallenge:(NSString *)challenge
{
  if (nil == challenge || MTLTokenLength != challenge.length || !MTLMatches((NSString * _Nonnull)challenge, @"[0-9a-f]+")) {
    return nil;
  }
  NSString *message = [MTLProofPrefix stringByAppendingString:(NSString * _Nonnull)challenge];
  NSData *data = (NSData * _Nonnull)[message dataUsingEncoding:NSUTF8StringEncoding];
  NSMutableData *digest = [NSMutableData dataWithLength:CC_SHA256_DIGEST_LENGTH];
  CCHmac(kCCHmacAlgSHA256, self.tokenBytes.bytes, self.tokenBytes.length, data.bytes, data.length, digest.mutableBytes);
  NSMutableString *result = [NSMutableString string];
  const unsigned char *bytes = digest.bytes;
  for (NSUInteger index = 0; index < digest.length; index++) {
    [result appendFormat:@"%02x", (unsigned int)bytes[index]];
  }
  return result.copy;
}

- (BOOL)allowsBundleID:(NSString *)bundleID
{
  return nil != bundleID && [self.allowedBundleIDs containsObject:(NSString * _Nonnull)bundleID];
}

#pragma mark - Foreground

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
  NSString *frontBundleID = observation.activeBundleIDs[@(frontPID)];
  if (![self allowsBundleID:frontBundleID]) {
    return [self.class refusalForBundleID:frontBundleID];
  }

  // Another application may be active without owning a point: it is refused, as nothing tells what it shows.
  for (NSNumber *pid in observation.activeBundleIDs) {
    NSString *otherBundleID = observation.activeBundleIDs[pid];
    if (pid.intValue == frontPID || pid.intValue == systemPID || pid.intValue == observation.runnerPID
        || [otherBundleID isEqualToString:MTLKeyboardBundleID]) {
      continue;
    }
    return [self.class refusalForBundleID:otherBundleID];
  }

  if (!observation.isPortrait) {
    return MTLForegroundVerdictNotPortrait;
  }

  if (0 == observation.pointPIDs.count) {
    return MTLForegroundVerdictUndetermined;
  }
  MTLForegroundVerdict verdict = MTLForegroundVerdictAllowed;
  for (NSNumber *pid in observation.pointPIDs) {
    if (pid.intValue == frontPID) {
      continue;
    }
    if (pid.intValue == systemPID) {
      return MTLForegroundVerdictNotAllowed;
    }
    NSString *ownerBundleID = pid.intValue > 0 ? [self.class bundleIDOfOwner:pid inObservation:observation] : nil;
    if ([ownerBundleID isEqualToString:MTLKeyboardBundleID]) {
      continue;
    }
    if (MTLForegroundVerdictNotAllowed == [self.class refusalForBundleID:ownerBundleID]) {
      return MTLForegroundVerdictNotAllowed;
    }
    // Keep looking for an owner which makes the refusal final.
    verdict = MTLForegroundVerdictUndetermined;
  }
  if (MTLForegroundVerdictAllowed != verdict) {
    return verdict;
  }

  if (NULL != bundleID) {
    *bundleID = frontBundleID;
  }
  if (NULL != processIdentifier) {
    *processIdentifier = frontPID;
  }
  return MTLForegroundVerdictAllowed;
}

// A process without a name may be read again. One which has a name is refused.
+ (MTLForegroundVerdict)refusalForBundleID:(nullable NSString *)bundleID
{
  return nil == bundleID || 0 == bundleID.length || [bundleID isEqualToString:MTLUnknownBundleID]
    ? MTLForegroundVerdictUndetermined
    : MTLForegroundVerdictNotAllowed;
}

+ (nullable NSString *)bundleIDOfOwner:(NSNumber *)pid inObservation:(MTLForegroundObservation *)observation
{
  return observation.activeBundleIDs[pid] ?: observation.ownerBundleIDs[pid];
}

+ (NSArray<NSString *> *)ownersInObservation:(MTLForegroundObservation *)observation
{
  NSMutableSet<NSString *> *owners = [NSMutableSet set];
  for (NSNumber *pid in observation.pointPIDs) {
    [owners addObject:[self bundleIDOfOwner:pid inObservation:observation] ?: MTLUnknownBundleID];
  }
  return [owners.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

+ (BOOL)areAllOwners:(NSArray<NSNumber *> *)owners equalToPID:(int)processIdentifier
{
  if (processIdentifier <= 0 || 0 == owners.count) {
    return NO;
  }
  for (NSNumber *pid in owners) {
    if (pid.intValue != processIdentifier) {
      return NO;
    }
  }
  return YES;
}

#pragma mark - Geometry

+ (NSArray<NSValue *> *)gridForScreenSize:(CGSize)size
{
  NSMutableArray<NSValue *> *result = [NSMutableArray array];
  if (!isfinite(size.width) || !isfinite(size.height)
      || size.width <= 2 * MTLGridMargin || size.height <= MTLStatusBarHeight + 2 * MTLGridMargin) {
    return result.copy;
  }
  NSArray<NSNumber *> *columns = MTLSteps(MTLGridMargin, size.width - MTLGridMargin, MTLGridStep);
  for (NSNumber *y in MTLSteps(MTLStatusBarHeight + MTLGridMargin, size.height - MTLGridMargin, MTLGridStep)) {
    for (NSNumber *x in columns) {
      CGPoint point = MTLInsideCorners(CGPointMake(x.doubleValue, y.doubleValue), size);
      [result addObject:[NSValue valueWithCGPoint:point]];
    }
  }
  return result.copy;
}

+ (NSArray<NSValue *> *)pathFromPoint:(CGPoint)start toPoint:(CGPoint)end
{
  NSMutableArray<NSValue *> *result = [NSMutableArray array];
  if (!MTLIsFinitePoint(start) || !MTLIsFinitePoint(end)) {
    return result.copy;
  }
  CGFloat distance = hypot(end.x - start.x, end.y - start.y);
  for (NSNumber *offset in MTLSteps(0, distance, MTLPathStep)) {
    CGFloat ratio = distance > 0 ? offset.doubleValue / distance : 0;
    [result addObject:[NSValue valueWithCGPoint:CGPointMake(start.x + (end.x - start.x) * ratio,
                                                            start.y + (end.y - start.y) * ratio)]];
  }
  return result.copy;
}

+ (BOOL)allowsTapAtPoint:(CGPoint)point screenSize:(CGSize)size
{
  return MTLIsFinitePoint(point) && point.x >= 0 && point.x < size.width
    && point.y >= MTLStatusBarHeight && point.y < size.height;
}

+ (BOOL)allowsDragAtPoint:(CGPoint)point screenSize:(CGSize)size
{
  return [self allowsTapAtPoint:point screenSize:size]
    && point.y >= MTLDragTopMargin && point.y <= size.height - MTLDragBottomMargin;
}

+ (CGRect)maskedRectForScreenSize:(CGSize)size
{
  return CGRectMake(0, 0, size.width, MTLStatusBarHeight);
}

#pragma mark - Labels

// Lower case, one kind of apostrophe and of space.
static NSString *MTLNormalized(NSString *label)
{
  NSString *result = label.lowercaseString;
  for (NSString *apostrophe in @[@"\u2019", @"\u2018", @"\u02bc"]) {
    result = [result stringByReplacingOccurrencesOfString:apostrophe withString:@"'"];
  }
  NSArray<NSString *> *words = [result componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  NSPredicate *isNotEmpty = [NSPredicate predicateWithFormat:@"length > 0"];
  return [[words filteredArrayUsingPredicate:isNotEmpty] componentsJoinedByString:@" "];
}

+ (BOOL)isPasteLabel:(NSString *)label
{
  if (nil == label || 0 == label.length) {
    return NO;
  }
  static NSRegularExpression *expression;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    // Whole words, without accents: en, fr, es, de, it, pt, nl, then the autofill commands.
    NSString *words = @"paste|coller|collez|pegar|einsetzen|einfugen|incolla|colar|plak|plakken"
      "|autofill|auto-fill|remplissage auto|remplissage automatique|remplir automatiquement|autorrelleno|autorrellenar"
      "|automatisch ausfullen|autom\\. ausfullen|compilazione automatica|preenchimento automatico|preencher automaticamente";
    expression = [NSRegularExpression regularExpressionWithPattern:[NSString stringWithFormat:@"(?<![\\p{L}\\p{N}])(?:%@)(?![\\p{L}\\p{N}])", words]
                                                           options:(NSRegularExpressionOptions)0
                                                             error:NULL];
  });
  NSString *folded = [MTLNormalized((NSString * _Nonnull)label) stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:nil];
  return nil == expression
    || nil != [expression firstMatchInString:folded options:(NSMatchingOptions)0 range:NSMakeRange(0, folded.length)];
}

+ (BOOL)isRefusalLabel:(NSString *)label
{
  static NSSet<NSString *> *labels;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    labels = [NSSet setWithArray:@[
      @"don't allow", @"ask app not to track", @"don't allow paste", @"cancel", @"not now", @"deny",
      @"ne pas autoriser", @"demander à l'app de ne pas me suivre", @"demander à l'app de ne pas suivre mes activités",
      @"refuser", @"annuler", @"pas maintenant",
      @"no permitir", @"pedir a la app que no rastree", @"solicitar a la app que no rastree", @"cancelar", @"ahora no",
      @"nicht erlauben", @"app-tracking ablehnen", @"ablehnen", @"abbrechen", @"nicht jetzt", @"jetzt nicht",
      @"non consentire", @"chiedi all'app di non tracciare", @"richiedi all'app di non tracciare", @"annulla", @"non ora",
      @"não permitir", @"pedir ao app para não rastrear", @"pedir à app para não seguir", @"agora não",
    ]];
  });
  return nil != label && [labels containsObject:MTLNormalized((NSString * _Nonnull)label)];
}

- (NSString *)bundleIDForSystemAlertText:(NSString *)text
                             observation:(MTLForegroundObservation *)observation
                         foregroundNames:(NSDictionary<NSString *, NSString *> *)foregroundNames
{
  NSString *bundleID = foregroundNames.allKeys.firstObject;
  if (observation.systemPID <= 0 || 1 != foregroundNames.count || ![self allowsBundleID:bundleID]) {
    return nil;
  }
  // iOS can drop the application under the alert from this list, but nothing else may be in it.
  for (NSNumber *pid in observation.activeBundleIDs) {
    NSString *activeBundleID = observation.activeBundleIDs[pid];
    if (pid.intValue != observation.systemPID && pid.intValue != observation.runnerPID
        && ![activeBundleID isEqualToString:(NSString * _Nonnull)bundleID]
        && ![activeBundleID isEqualToString:MTLKeyboardBundleID]) {
      return nil;
    }
  }
  NSString *name = foregroundNames[(NSString * _Nonnull)bundleID];
  NSString *quoted = nil == text ? nil : [self.class firstQuotedNameInText:(NSString * _Nonnull)text];
  return name.length > 0 && [quoted isEqualToString:(NSString * _Nonnull)name] ? bundleID : nil;
}

// iOS quotes the name of the application which asks before any other name.
+ (nullable NSString *)firstQuotedNameInText:(NSString *)text
{
  NSString *pattern = @"[\\u201c\\u201d\\u201e\\u00ab\\u00bb\\u2039\\u203a\"]([^\\u201c\\u201d\\u201e\\u00ab\\u00bb\\u2039\\u203a\"]*)"
    "[\\u201c\\u201d\\u00ab\\u00bb\\u2039\\u203a\"]";
  NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                              options:(NSRegularExpressionOptions)0
                                                                                error:NULL];
  NSTextCheckingResult *match = [expression firstMatchInString:text
                                                       options:(NSMatchingOptions)0
                                                         range:NSMakeRange(0, text.length)];
  if (nil == match) {
    return nil;
  }
  // French quotes are followed by a no-break space.
  return [[text substringWithRange:[match rangeAtIndex:1]]
          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

+ (BOOL)allowsTypingText:(NSString *)text
{
  if (0 == text.length) {
    return NO;
  }
  // A lone half of a surrogate pair cannot be typed: check the pairs, without trusting a conversion.
  for (NSUInteger index = 0; index < text.length; index++) {
    unichar unit = [text characterAtIndex:index];
    if (CFStringIsSurrogateHighCharacter(unit)) {
      if (index + 1 >= text.length || !CFStringIsSurrogateLowCharacter([text characterAtIndex:index + 1])) {
        return NO;
      }
      index++;
    } else if (CFStringIsSurrogateLowCharacter(unit)) {
      return NO;
    }
  }
  // Other control characters and the private use area stand for hardware keys in XCTest.
  NSMutableCharacterSet *refused = NSCharacterSet.controlCharacterSet.mutableCopy;
  [refused removeCharactersInString:@"\n\t\b\u200d\u200c"];
  [refused addCharactersInRange:NSMakeRange(0xE000, 0x1900)];
  return NSNotFound == [text rangeOfCharacterFromSet:refused].location;
}

@end
