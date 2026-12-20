/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <Foundation/Foundation.h>

@class FBRoute, MTLAccessPolicy, MTLLifetime;

NS_ASSUME_NONNULL_BEGIN

/**
 The whole list of routes of the runner, except the shutdown. See MTL_ROUTES.md.
 */
@interface MTLCommands : NSObject

- (instancetype)initWithPolicy:(MTLAccessPolicy *)policy lifetime:(MTLLifetime *)lifetime NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/**
 The routes keep a strong reference to the receiver.
 */
- (NSArray<FBRoute *> *)routes;

@end

NS_ASSUME_NONNULL_END
