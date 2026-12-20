/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** Whether the runner may still act. The zero value is a refusal. */
typedef NS_ENUM(NSInteger, MTLLifetimeState) {
  MTLLifetimeStateStopping = 0,
  MTLLifetimeStateExpired = 1,
  MTLLifetimeStateSilent = 2,
  MTLLifetimeStateRunning = 3,
};

/**
 How long the runner lives: never longer than MTL_MAX_SECONDS, nor without a recent request of its client.
 Nothing extends the deadline and nothing undoes a stop. Can be used from any queue.
 Times are in nanoseconds of CLOCK_MONOTONIC, which also counts the sleep of the device.
 */
@interface MTLLifetime : NSObject

/**
 Reads MTL_MAX_SECONDS, from 60 to 7200.

 @return nil if it is missing or invalid
 */
+ (nullable instancetype)lifetimeWithEnvironment:(NSDictionary<NSString *, NSString *> *)environment startTime:(uint64_t)startTime;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

+ (uint64_t)now;

/** Records an authorized request. */
- (void)recordRequestAtTime:(uint64_t)time;

/** When the last authorized request was received, or the start time */
@property (nonatomic, readonly) uint64_t lastRequestTime;

/** Blocks every later action. Cannot be undone. */
- (void)stop;

- (MTLLifetimeState)stateAtTime:(uint64_t)time;

/** Whether an action may start now. */
- (BOOL)allowsActions;

/** Seconds before the deadline, at least 0 */
- (NSUInteger)remainingSecondsAtTime:(uint64_t)time;

/**
 Ends the process once the lifetime is over, from a queue of its own: a stuck request or main thread does not delay it.
 */
- (void)startWatching;

/** Ends the process after a short delay, whatever the other threads do. */
+ (void)exitAfterSeconds:(int64_t)seconds;

@end

NS_ASSUME_NONNULL_END
