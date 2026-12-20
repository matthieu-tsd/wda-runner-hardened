/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <Foundation/Foundation.h>

@class RouteResponse, FBExceptionHandler;
@protocol FBWebServerDelegate;

NS_ASSUME_NONNULL_BEGIN

/**
 HTTP service wrapper, handling requests and responses
 */
@interface FBWebServer : NSObject

/**
 Server delegate.
 */
@property (weak, nonatomic) id<FBWebServerDelegate> delegate;

/**
 Starts WebDriverAgent service by booting the HTTP server.
 The server does not start, and this method returns, if the launch environment has no valid token or
 list of allowed bundle ids, or if the port cannot be bound. It also returns after a long time without
 any authorized request. See MTL_ROUTES.md.
 */
- (void)startServing;

/**
 Stops WebDriverAgent service, shutting down the HTTP server.
 */
- (void)stopServing;

@end

/**
 The protocol allowing the server delegate to handle messages from the server.
 */
@protocol FBWebServerDelegate <NSObject>

/**
 The server requested WebDriverAgent service shutdown.

 @param webServer Server instance.
 */
- (void)webServerDidRequestShutdown:(FBWebServer *)webServer;

@end

NS_ASSUME_NONNULL_END
