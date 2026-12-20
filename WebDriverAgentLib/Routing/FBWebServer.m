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
#import "MTLLifetime.h"

static const NSTimeInterval MTLRunLoopInterval = 5.;
static const int64_t MTLForcedExitDelaySec = 2;

@interface FBWebServer ()
@property (nonatomic, strong) FBExceptionHandler *exceptionHandler;
@property (nonatomic, strong) FBHTTPServer *server;
@property (nonatomic, nullable, strong) MTLAccessPolicy *accessPolicy;
@property (nonatomic, nullable, strong) MTLLifetime *lifetime;
@property (atomic, assign) BOOL keepAlive;
@end

@implementation FBWebServer

- (void)startServing
{
  // Read even if the server does not start, so that the token never stays in the environment.
  self.accessPolicy = [MTLAccessPolicy policyByConsumingProcessEnvironment];
  self.lifetime = [MTLLifetime lifetimeWithEnvironment:NSProcessInfo.processInfo.environment startTime:MTLLifetime.now];
  if (nil == self.accessPolicy || nil == self.lifetime) {
    [FBLogger log:@"The MTL_* environment is missing or invalid. The server does not start"];
    return;
  }
  // Before the server: the process ends on time even if the server, a request or this thread is stuck.
  [self.lifetime startWatching];
  self.exceptionHandler = [FBExceptionHandler new];
  if (![self startHTTPServerWithPolicy:(MTLAccessPolicy * _Nonnull)self.accessPolicy lifetime:(MTLLifetime * _Nonnull)self.lifetime]) {
    return;
  }

  self.keepAlive = YES;
  NSRunLoop *runLoop = [NSRunLoop mainRunLoop];
  BOOL isRunLoopAlive = YES;
  while (self.keepAlive && isRunLoopAlive) {
    isRunLoopAlive = [runLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:MTLRunLoopInterval]];
  }
}

- (BOOL)startHTTPServerWithPolicy:(MTLAccessPolicy *)policy lifetime:(MTLLifetime *)lifetime
{
  self.server = [[FBHTTPServer alloc] init];
  self.server.accessPolicy = policy;
  self.server.lifetime = lifetime;
  [self.server setRouteQueue:dispatch_get_main_queue()];
  [self.server setDefaultHeader:@"Server" value:@"WebDriverAgent/1.0"];

  [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(sessionWasKilled:)
                                              name:FBSessionWasKilledNotification
                                            object:nil];

  [self registerRoutes:[[[MTLCommands alloc] initWithPolicy:policy lifetime:lifetime] routes]];
  [self registerShutdownRouteWithLifetime:lifetime];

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

- (void)registerShutdownRouteWithLifetime:(MTLLifetime *)lifetime
{
  __weak typeof(self) weakSelf = self;
  // Standalone, so that it also answers while another request is stuck.
  [self.server handleMethod:@"POST" withPath:@"/wda/shutdown" standalone:YES block:^(RouteRequest *request, RouteResponse *response) {
    id arguments = 0 == request.body.length
      ? @{}
      : [NSJSONSerialization JSONObjectWithData:request.body options:(NSJSONReadingOptions)0 error:NULL];
    if (![arguments isEqual:@{}] || request.params.count > 0) {
      [FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:nil traceback:nil]) dispatchWithResponse:response];
      return;
    }
    // From here nothing acts anymore, not even a request which is already running.
    [lifetime stop];
    [MTLLifetime exitAfterSeconds:MTLForcedExitDelaySec];
    [FBResponseWithObject(@"shutting down") dispatchWithResponse:response];
    // Deferred so the response is written to the client before webServerDidRequestShutdown:
    // tears down the server's socket out from under it.
    dispatch_async(dispatch_get_main_queue(), ^{
      __strong typeof(weakSelf) strongSelf = weakSelf;
      if (nil != strongSelf) {
        [strongSelf.delegate webServerDidRequestShutdown:strongSelf];
      }
    });
  }];
}

@end
