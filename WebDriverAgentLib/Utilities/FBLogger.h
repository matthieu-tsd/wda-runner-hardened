/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/**
 Logger that never writes runtime values: the device log can be read by other tools, and upstream
 messages include element descriptions, typed text and bundle identifiers.
 */
@interface FBLogger : NSObject

/**
 Logs a fixed message. Only pass string literals.
 */
+ (void)log:(NSString *)message;

/**
 Logs the format string itself. The arguments are dropped.
 */
+ (void)logFmt:(NSString *)format, ... NS_FORMAT_FUNCTION(1,2);

/**
 Does nothing. Kept for the existing callers.
 */
+ (void)verboseLog:(NSString *)message;
+ (void)verboseLogFmt:(NSString *)format, ... NS_FORMAT_FUNCTION(1,2);

@end

NS_ASSUME_NONNULL_END
