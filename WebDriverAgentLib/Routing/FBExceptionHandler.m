/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "FBExceptionHandler.h"

#import "RouteResponse.h"

#import "FBResponsePayload.h"
#import "FBExceptions.h"

@implementation FBExceptionHandler

- (void)handleException:(NSException *)exception forResponse:(RouteResponse *)response
{
  FBCommandStatus *commandStatus;
  // Neither the reason nor the stack trace is returned: reasons quote element descriptions, alert
  // labels and bundle identifiers. Each error keeps its code and its default message.
  if ([exception.name isEqualToString:FBSessionDoesNotExistException]) {
    commandStatus = [FBCommandStatus noSuchDriverErrorWithMessage:nil
                                                        traceback:nil];
  } else if ([exception.name isEqualToString:FBInvalidArgumentException]
             || [exception.name isEqualToString:FBElementAttributeUnknownException]
             || [exception.name isEqualToString:FBApplicationMissingException]) {
    commandStatus = [FBCommandStatus invalidArgumentErrorWithMessage:nil
                                                           traceback:nil];
  } else if ([exception.name isEqualToString:FBApplicationCrashedException]
             || [exception.name isEqualToString:FBApplicationDeadlockDetectedException]
             || [exception.name isEqualToString:FBAlertActionFailedException]) {
    commandStatus = [FBCommandStatus invalidElementStateErrorWithMessage:nil
                                                               traceback:nil];
  } else if ([exception.name isEqualToString:FBAlertSetTextFailedException]) {
    commandStatus = [FBCommandStatus unsupportedOperationErrorWithMessage:nil
                                                                traceback:nil];
  } else if ([exception.name isEqualToString:FBInvalidXPathException]
             || [exception.name isEqualToString:FBClassChainQueryParseException]) {
    commandStatus = [FBCommandStatus invalidSelectorErrorWithMessage:nil
                                                           traceback:nil];
  } else if ([exception.name isEqualToString:FBElementNotVisibleException]) {
    commandStatus = [FBCommandStatus elementNotVisibleErrorWithMessage:nil
                                                             traceback:nil];
  } else if ([exception.name isEqualToString:FBStaleElementException]) {
    commandStatus = [FBCommandStatus staleElementReferenceErrorWithMessage:nil
                                                                 traceback:nil];
  } else if ([exception.name isEqualToString:FBTimeoutException]) {
    commandStatus = [FBCommandStatus timeoutErrorWithMessage:nil
                                                   traceback:nil];
  } else if ([exception.name isEqualToString:FBSessionCreationException]) {
    commandStatus = [FBCommandStatus sessionNotCreatedError:nil
                                                  traceback:nil];
  } else if ([exception.name isEqualToString:FBAlertNotPresentException]) {
    commandStatus = [FBCommandStatus noAlertOpenErrorWithMessage:nil
                                                       traceback:nil];
  } else {
    commandStatus = [FBCommandStatus unknownErrorWithMessage:nil
                                                   traceback:nil];
  }
  id<FBResponsePayload> payload = FBResponseWithStatus(commandStatus);
  [payload dispatchWithResponse:response];
}

@end
