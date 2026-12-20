/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "FBLogger.h"

@implementation FBLogger

+ (void)log:(NSString *)message
{
  NSLog(@"%@", message);
}

+ (void)logFmt:(NSString *)format, ...
{
  NSLog(@"%@", format);
}

+ (void)verboseLog:(NSString *)message
{
}

+ (void)verboseLogFmt:(NSString *)format, ...
{
}

@end
