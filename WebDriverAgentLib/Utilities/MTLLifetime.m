/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "MTLLifetime.h"

#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#import "FBLogger.h"

static NSString *const MTLMaxSecondsVariable = @"MTL_MAX_SECONDS";
static const uint64_t MTLMinimumLifetimeSec = 60;
static const uint64_t MTLMaximumLifetimeSec = 7200;
static const uint64_t MTLMaxSilenceNs = 20ull * NSEC_PER_SEC;

@interface MTLLifetime ()
@property (nonatomic, readonly) uint64_t deadline;
@property (nonatomic, readwrite) uint64_t lastRequestTime;
// Once it is not "running" anymore, it never changes.
@property (nonatomic) MTLLifetimeState state;
@property (nonatomic, nullable) dispatch_source_t timer;
@end

@implementation MTLLifetime

+ (instancetype)lifetimeWithEnvironment:(NSDictionary<NSString *, NSString *> *)environment startTime:(uint64_t)startTime
{
  NSString *value = environment[MTLMaxSecondsVariable];
  if (nil == value || NSNotFound == [value rangeOfString:@"\\A[1-9][0-9]{1,3}\\z" options:NSRegularExpressionSearch].location) {
    return nil;
  }
  uint64_t seconds = (uint64_t)value.longLongValue;
  if (seconds < MTLMinimumLifetimeSec || seconds > MTLMaximumLifetimeSec) {
    return nil;
  }
  return [[self alloc] initWithStartTime:startTime seconds:seconds];
}

- (instancetype)initWithStartTime:(uint64_t)startTime seconds:(uint64_t)seconds
{
  if ((self = [super init])) {
    _state = MTLLifetimeStateRunning;
    _lastRequestTime = startTime;
    _deadline = startTime + seconds * NSEC_PER_SEC;
  }
  return self;
}

+ (uint64_t)now
{
  return clock_gettime_nsec_np(CLOCK_MONOTONIC);
}

- (void)recordRequestAtTime:(uint64_t)time
{
  @synchronized (self) {
    self.lastRequestTime = MAX(self.lastRequestTime, time);
  }
}

- (void)stop
{
  @synchronized (self) {
    if (MTLLifetimeStateRunning == self.state) {
      self.state = MTLLifetimeStateStopping;
    }
  }
}

- (MTLLifetimeState)stateAtTime:(uint64_t)time
{
  @synchronized (self) {
    if (MTLLifetimeStateRunning != self.state) {
      return self.state;
    }
    if (time >= self.deadline) {
      self.state = MTLLifetimeStateExpired;
    } else if (time > self.lastRequestTime && time - self.lastRequestTime > MTLMaxSilenceNs) {
      // Compared before the subtraction: a request can be recorded after `time` was read.
      self.state = MTLLifetimeStateSilent;
    }
    return self.state;
  }
}

- (BOOL)allowsActions
{
  return MTLLifetimeStateRunning == [self stateAtTime:self.class.now];
}

- (NSUInteger)remainingSecondsAtTime:(uint64_t)time
{
  return time >= self.deadline ? 0 : (NSUInteger)((self.deadline - time) / NSEC_PER_SEC);
}

- (void)startWatching
{
  dispatch_queue_t queue = dispatch_queue_create("mtl.lifetime", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
  dispatch_source_set_event_handler(timer, ^{
    // Keeps self alive on purpose, as long as the process.
    MTLLifetimeState state = [self stateAtTime:self.class.now];
    if (MTLLifetimeStateRunning == state || MTLLifetimeStateStopping == state) {
      // A shutdown has its own exit, which leaves the time to answer.
      return;
    }
    [self.class exitAfterSeconds:2];
    [FBLogger log:@"The lifetime of the runner is over. The runner exits"];
    _exit(EXIT_SUCCESS);
  });
  self.timer = timer;
  dispatch_resume(timer);
}

+ (void)exitAfterSeconds:(int64_t)seconds
{
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * (int64_t)NSEC_PER_SEC),
                 dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    _exit(EXIT_SUCCESS);
  });
}

@end
