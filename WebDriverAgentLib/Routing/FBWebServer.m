/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "FBWebServer.h"

#import "FBHTTPServer.h"
#import "FBCommandStatus.h"
#import "FBExceptionHandler.h"
#import "FBResponsePayload.h"
#import "FBRoute.h"
#import "FBRouteRequest.h"
#import "FBSession.h"
#import "FBConfiguration.h"
#import "FBLogger.h"
#import "MTLAccessPolicy.h"
#import "MTLCommands.h"

#include <time.h>

static const uint64_t MTLMaxIdleTimeNs = 30ull * 60ull * NSEC_PER_SEC;
static const NSTimeInterval MTLIdleCheckInterval = 5.;
static const int64_t MTLForcedExitDelaySec = 5;

@interface FBWebServer ()
@property (nonatomic, strong) FBExceptionHandler *exceptionHandler;
@property (nonatomic, strong) FBHTTPServer *server;
@property (nonatomic, nullable, strong) MTLAccessPolicy *accessPolicy;
@property (atomic, assign) BOOL keepAlive;
@end

@implementation FBWebServer

- (void)startServing
{
  // Read even if the server does not start, so that the token never stays in the environment.
  self.accessPolicy = [MTLAccessPolicy policyByConsumingProcessEnvironment];
  if (nil == self.accessPolicy) {
    [FBLogger log:@"MTL_TOKEN or MTL_ALLOWED_BUNDLES is missing or invalid. The server does not start"];
    return;
  }
  self.exceptionHandler = [FBExceptionHandler new];
  if (![self startHTTPServerWithPolicy:(MTLAccessPolicy * _Nonnull)self.accessPolicy]) {
    return;
  }

  self.keepAlive = YES;
  NSRunLoop *runLoop = [NSRunLoop mainRunLoop];
  while (self.keepAlive
         && [runLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:MTLIdleCheckInterval]]) {
    if (self.keepAlive && clock_gettime_nsec_np(CLOCK_MONOTONIC) - self.server.lastAuthorizedRequestTime > MTLMaxIdleTimeNs) {
      [FBLogger log:@"No authorized request for a long time. The server stops"];
      [self stopServing];
    }
  }
}

- (BOOL)startHTTPServerWithPolicy:(MTLAccessPolicy *)policy
{
  self.server = [[FBHTTPServer alloc] init];
  self.server.accessPolicy = policy;
  [self.server setRouteQueue:dispatch_get_main_queue()];
  [self.server setDefaultHeader:@"Server" value:@"WebDriverAgent/1.0"];

  [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(sessionWasKilled:)
                                              name:FBSessionWasKilledNotification
                                            object:nil];

  [self registerRoutes:[[[MTLCommands alloc] initWithPolicy:policy] routes]];
  [self registerShutdownRoute];

  self.server.port = (UInt16)FBConfiguration.sharedInstance.bindingPortRange.location;
  NSError *error;
  if (![self.server start:&error]) {
    [FBLogger log:@"The port is not available. The server does not start"];
    [self stopServing];
    return NO;
  }
  // Clients wait for this line.
  [FBLogger log:@"MTL server ready"];
  return YES;
}

- (void)sessionWasKilled:(NSNotification *)notification
{
  FBSession *session = notification.object;
  if (![session isKindOfClass:FBSession.class]) {
    return;
  }
  // Same "invalid session id" shape a still-queued request would eventually get anyway, once
  // -routeQueue drains and FBRoute.decorateRequest: finds the session gone - just delivered now
  // instead of after however long the request would otherwise have been stuck waiting.
  id<FBResponsePayload> payload = FBResponseWithStatus([FBCommandStatus noSuchDriverErrorWithMessage:nil
                                                                                            traceback:nil]);
  RouteResponse *response = [RouteResponse new];
  [payload dispatchWithResponse:response];
  [self.server abandonPendingRequestsForSessionID:session.identifier withResponse:response];
}

- (void)stopServing
{
  [NSNotificationCenter.defaultCenter removeObserver:self name:FBSessionWasKilledNotification object:nil];
  [FBSession.activeSession kill];
  if (self.server.isRunning) {
    [self.server stop:NO];
  }
  self.server = nil;
  self.exceptionHandler = nil;
  self.keepAlive = NO;
}

- (void)registerRoutes:(NSArray<FBRoute *> *)routes
{
  __weak typeof(self) weakSelf = self;
  for (FBRoute *route in routes) {
    [self.server handleMethod:route.verb withPath:route.path standalone:route.isStandalone block:^(RouteRequest *request, RouteResponse *response) {
      __strong typeof(weakSelf) strongSelf = weakSelf;
      if (nil == strongSelf) {
        return;
      }
      id arguments = @{};
      if (request.body.length > 0) {
        arguments = [NSJSONSerialization JSONObjectWithData:request.body options:(NSJSONReadingOptions)0 error:NULL];
      }
      if (![arguments isKindOfClass:NSDictionary.class]) {
        [FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:nil traceback:nil]) dispatchWithResponse:response];
        return;
      }
      FBRouteRequest *routeParams = [FBRouteRequest routeRequestWithURL:request.url
                                                             parameters:request.params
                                                              arguments:(NSDictionary *)arguments];
      @try {
        [route mountRequest:routeParams intoResponse:response];
      }
      @catch (NSException *exception) {
        [strongSelf handleException:exception forResponse:response];
      }
    }];
  }
}

- (void)handleException:(NSException *)exception forResponse:(RouteResponse *)response
{
  [self.exceptionHandler handleException:exception forResponse:response];
}

- (void)registerShutdownRoute
{
  __weak typeof(self) weakSelf = self;
  for (NSString *verb in @[@"GET", @"POST"]) {
    // Standalone, so that it also answers while another request is stuck.
    [self.server handleMethod:verb withPath:@"/wda/shutdown" standalone:YES block:^(RouteRequest *request, RouteResponse *response) {
      [FBResponseWithObject(@"shutting down") dispatchWithResponse:response];
      // Deferred so the response is written to the client before webServerDidRequestShutdown:
      // tears down the server's socket out from under it.
      dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (nil != strongSelf) {
          [strongSelf.delegate webServerDidRequestShutdown:strongSelf];
        }
      });
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, MTLForcedExitDelaySec * (int64_t)NSEC_PER_SEC),
                     dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        exit(EXIT_SUCCESS);
      });
    }];
  }
}

@end
