/**
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <XCTest/XCTest.h>

#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import <unistd.h>

#import "FBHTTPServer.h"
#import "FBSession.h"
#import "MTLAccessPolicy.h"
#import "MTLLifetime.h"

static NSString *const MTLToken = @"00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
static NSString *const MTLWrongToken = @"00112233445566778899aabbccddeeff00112233445566778899aabbccddeefe";

static atomic_int gAuthorizedHits;

// Raw sockets, to control what is sent on a connection which stays open.
@interface MTLHTTPAuthorizationTests : XCTestCase
@property (nonatomic) FBHTTPServer *server;
@property (nonatomic) uint16_t port;
@end

@implementation MTLHTTPAuthorizationTests

- (void)setUp
{
  [super setUp];
  atomic_store(&gAuthorizedHits, 0);
  self.server = [FBHTTPServer new];
  self.server.accessPolicy = [MTLAccessPolicy policyWithEnvironment:@{
    @"MTL_TOKEN": MTLToken,
    @"MTL_ALLOWED_BUNDLES": @"com.example.app",
  }];
  self.server.lifetime = [MTLLifetime lifetimeWithEnvironment:@{@"MTL_MAX_SECONDS": @"7200"} startTime:MTLLifetime.now];
  [self.server get:@"/items/:sessionID/probe" withBlock:^(RouteRequest *request, RouteResponse *response) {
    atomic_fetch_add(&gAuthorizedHits, 1);
    [response respondWithString:[@"param-" stringByAppendingString:request.params[@"sessionID"] ?: @"none"]];
  }];
  for (NSString *verb in @[@"GET", @"POST"]) {
    [self.server handleMethod:verb withPath:@"/probe" block:^(RouteRequest *request, RouteResponse *response) {
      atomic_fetch_add(&gAuthorizedHits, 1);
      [response respondWithString:@"probe-ok"];
    }];
  }
  self.server.port = 0;
  NSError *error;
  XCTAssertTrue([self.server start:&error], @"%@", error);
  self.port = [[self.server valueForKeyPath:@"socket.port"] unsignedShortValue];
}

- (void)tearDown
{
  [self.server stop:NO];
  [FBSession.activeSession kill];
  [super tearDown];
}

#pragma mark - Client

- (int)socketConnectedToAddress:(in_addr_t)address
{
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    return -1;
  }
  int noSigpipe = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, sizeof(noSigpipe));
  struct timeval timeout = { .tv_sec = 5, .tv_usec = 0 };
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
  struct sockaddr_in addr = { .sin_family = AF_INET, .sin_port = htons(self.port) };
  addr.sin_addr.s_addr = address;
  if (0 != connect(fd, (struct sockaddr *)&addr, sizeof(addr))) {
    close(fd);
    return -1;
  }
  return fd;
}

- (int)connectedSocket
{
  return [self socketConnectedToAddress:htonl(INADDR_LOOPBACK)];
}

- (void)send:(NSString *)text toSocket:(int)fd
{
  NSData *data = (NSData * _Nonnull)[text dataUsingEncoding:NSUTF8StringEncoding];
  XCTAssertEqual(send(fd, data.bytes, data.length, 0), (ssize_t)data.length);
}

// Reads until the text contains `marker`, the server closes the connection or 5 seconds pass.
- (NSString *)readSocket:(int)fd until:(NSString *)marker didClose:(BOOL *)didClose
{
  NSMutableData *received = [NSMutableData data];
  NSString *text = @"";
  char chunk[4096];
  while (nil == marker || ![text containsString:(NSString * _Nonnull)marker]) {
    ssize_t count = recv(fd, chunk, sizeof(chunk), 0);
    if (count <= 0) {
      if (NULL != didClose) {
        *didClose = 0 == count;
      }
      break;
    }
    [received appendBytes:chunk length:(NSUInteger)count];
    text = [[NSString alloc] initWithData:received encoding:NSUTF8StringEncoding] ?: @"";
  }
  return text;
}

- (NSString *)request:(NSString *)requestLine headers:(NSArray<NSString *> *)headers
{
  NSArray<NSString *> *lines = [[@[requestLine] arrayByAddingObjectsFromArray:headers] arrayByAddingObjectsFromArray:@[@"", @""]];
  return [lines componentsJoinedByString:@"\r\n"];
}

- (NSString *)authorizedProbe
{
  return [self request:@"GET /probe HTTP/1.1" headers:@[[@"Authorization: Bearer " stringByAppendingString:MTLToken]]];
}

- (void)assertRefusedWithoutLeak:(NSString *)response
{
  XCTAssertTrue([response containsString:@"HTTP/1.1 401 Unauthorized\r\n"], @"%@", response);
  XCTAssertTrue([response containsString:@"\"unauthorized\""], @"%@", response);
  XCTAssertFalse([response containsString:MTLToken], @"%@", response);
  XCTAssertFalse([response.lowercaseString containsString:@"access-control"], @"%@", response);
}

#pragma mark - Tests

- (void)testServerDoesNotStartWithoutAPolicy
{
  FBHTTPServer *server = [FBHTTPServer new];
  server.port = 0;
  NSError *error;
  XCTAssertFalse([server start:&error]);
  XCTAssertNotNil(error);
  XCTAssertFalse(server.isRunning);
}

- (void)testServerDoesNotStartWithoutALifetime
{
  FBHTTPServer *server = [FBHTTPServer new];
  server.accessPolicy = self.server.accessPolicy;
  server.port = 0;
  NSError *error;
  XCTAssertFalse([server start:&error]);
  XCTAssertFalse(server.isRunning);
}

// The client checks who answers before it sends the token: only a holder of the token can compute this.
- (void)testProofOfTheTokenBeforeAuthorization
{
  NSString *challenge = [@"" stringByPaddingToLength:64 withString:@"ab" startingAtIndex:0];
  int fd = [self connectedSocket];
  [self send:[self request:@"GET /probe HTTP/1.1" headers:@[[@"X-MTL-Challenge: " stringByAppendingString:challenge]]] toSocket:fd];
  NSString *response = [self readSocket:fd until:nil didClose:NULL];
  close(fd);
  [self assertRefusedWithoutLeak:response];
  XCTAssertTrue([response containsString:@"X-MTL-Proof: 35b7c5e51cedafa16b205cd4db24aeccab2c193271a8f14ffe2a6cdb319c097c\r\n"], @"%@", response);

  for (NSString *value in @[@"", @"ab", challenge.uppercaseString, [challenge stringByAppendingString:@"0"]]) {
    fd = [self connectedSocket];
    [self send:[self request:@"GET /probe HTTP/1.1" headers:@[[@"X-MTL-Challenge: " stringByAppendingString:value]]] toSocket:fd];
    response = [self readSocket:fd until:nil didClose:NULL];
    close(fd);
    [self assertRefusedWithoutLeak:response];
    XCTAssertFalse([response.lowercaseString containsString:@"x-mtl-proof"], @"%@", response);
  }

  fd = [self connectedSocket];
  NSString *header = [@"X-MTL-Challenge: " stringByAppendingString:challenge];
  [self send:[self request:@"GET /probe HTTP/1.1" headers:@[header, header]] toSocket:fd];
  response = [self readSocket:fd until:nil didClose:NULL];
  close(fd);
  XCTAssertTrue([response containsString:@"HTTP/1.1 400"], @"%@", response);
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 0);
}

// GPT, HTTP contract: a query parameter never stands for a path parameter, and appears once.
- (void)testAmbiguousQueriesAreRefused
{
  NSString *header = [@"Authorization: Bearer " stringByAppendingString:MTLToken];
  NSArray<NSString *> *refused = @[@"GET /items/abc/probe?sessionID=other HTTP/1.1", @"GET /probe?sessionID=other HTTP/1.1",
                                   @"GET /probe?a=1&a=2 HTTP/1.1", @"GET /probe?a&a HTTP/1.1"];
  for (NSString *line in refused) {
    int fd = [self connectedSocket];
    [self send:[self request:line headers:@[header]] toSocket:fd];
    NSString *response = [self readSocket:fd until:@"invalid argument" didClose:NULL];
    close(fd);
    XCTAssertTrue([response containsString:@"HTTP/1.1 400"], @"%@ %@", line, response);
  }
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 0);

  int fd = [self connectedSocket];
  [self send:[self request:@"GET /items/abc/probe?a=1&b=2 HTTP/1.1" headers:@[header]] toSocket:fd];
  NSString *response = [self readSocket:fd until:@"param-" didClose:NULL];
  close(fd);
  XCTAssertTrue([response containsString:@"param-abc"], @"%@", response);
}

// F5: connections are capped, before any token is read.
- (void)testConnectionsAreCapped
{
  NSMutableArray<NSNumber *> *sockets = [NSMutableArray array];
  for (NSUInteger index = 0; index < 16; index++) {
    int fd = [self connectedSocket];
    XCTAssertGreaterThanOrEqual(fd, 0);
    [sockets addObject:@(fd)];
  }
  [NSThread sleepForTimeInterval:0.5];
  int extra = [self connectedSocket];
  [self send:[self authorizedProbe] toSocket:extra];
  BOOL didClose = NO;
  NSString *response = [self readSocket:extra until:nil didClose:&didClose];
  close(extra);
  XCTAssertFalse([response containsString:@"probe-ok"], @"%@", response);
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 0);

  int first = sockets.firstObject.intValue;
  [self send:[self authorizedProbe] toSocket:first];
  XCTAssertTrue([[self readSocket:first until:@"probe-ok" didClose:NULL] containsString:@"probe-ok"]);
  for (NSNumber *fd in sockets) {
    close(fd.intValue);
  }
  [NSThread sleepForTimeInterval:0.5];
  int again = [self connectedSocket];
  [self send:[self authorizedProbe] toSocket:again];
  XCTAssertTrue([[self readSocket:again until:@"probe-ok" didClose:NULL] containsString:@"probe-ok"]);
  close(again);
}

- (void)testAuthorizedRequest
{
  int fd = [self connectedSocket];
  [self send:[self authorizedProbe] toSocket:fd];
  NSString *response = [self readSocket:fd until:@"probe-ok" didClose:NULL];
  close(fd);
  XCTAssertTrue([response containsString:@"HTTP/1.1 200"], @"%@", response);
  XCTAssertFalse([response.lowercaseString containsString:@"access-control"], @"%@", response);
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 1);
}

- (void)testRefusedRequestsCloseTheConnection
{
  NSString *sessionID = [FBSession initWithApplication:nil].identifier;
  NSArray<NSString *> *requests = @[
    [self request:@"GET /probe HTTP/1.1" headers:@[]],
    [self request:@"GET /probe HTTP/1.1" headers:@[[@"Authorization: Bearer " stringByAppendingString:MTLWrongToken]]],
    [self request:@"GET /probe HTTP/1.1" headers:@[[@"X-Authorization: Bearer " stringByAppendingString:MTLToken]]],
    [self request:@"GET /probe HTTP/1.1" headers:@[@"Authorization:"]],
    [self request:[NSString stringWithFormat:@"GET /probe?token=%@ HTTP/1.1", MTLToken] headers:@[]],
    [self request:@"GET /unknown HTTP/1.1" headers:@[]],
    [self request:@"OPTIONS /probe HTTP/1.1" headers:@[@"Origin: http://example.com"]],
    // Refused before the body arrives, and before its length is judged.
    [self request:@"POST /probe HTTP/1.1" headers:@[@"Content-Length: 1000"]],
    [self request:@"POST /probe HTTP/1.1" headers:@[@"Content-Length: 99999999999"]],
  ];
  for (NSString *request in requests) {
    int fd = [self connectedSocket];
    [self send:request toSocket:fd];
    BOOL didClose = NO;
    NSString *response = [self readSocket:fd until:nil didClose:&didClose];
    close(fd);
    [self assertRefusedWithoutLeak:response];
    XCTAssertFalse([response containsString:sessionID], @"%@", response);
    XCTAssertTrue(didClose, @"%@", request);
  }
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 0);
}

- (void)testRepeatedTokenIsRefused
{
  NSString *right = [@"Authorization: Bearer " stringByAppendingString:MTLToken];
  NSString *wrong = [@"authorization: Bearer " stringByAppendingString:MTLWrongToken];
  NSArray<NSArray<NSString *> *> *cases = @[@[right, wrong], @[wrong, right], @[right, right]];
  for (NSArray<NSString *> *headers in cases) {
    int fd = [self connectedSocket];
    [self send:[self request:@"GET /probe HTTP/1.1" headers:headers] toSocket:fd];
    BOOL didClose = NO;
    NSString *response = [self readSocket:fd until:nil didClose:&didClose];
    close(fd);
    XCTAssertTrue([response containsString:@"HTTP/1.1 400"], @"%@", response);
    XCTAssertTrue(didClose);
  }
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 0);
}

- (void)testEveryRequestOfAConnectionIsChecked
{
  int fd = [self connectedSocket];
  [self send:[self authorizedProbe] toSocket:fd];
  NSString *first = [self readSocket:fd until:@"probe-ok" didClose:NULL];
  XCTAssertTrue([first containsString:@"HTTP/1.1 200"], @"%@", first);
  [self send:[self request:@"GET /probe HTTP/1.1" headers:@[]] toSocket:fd];
  BOOL didClose = NO;
  NSString *response = [self readSocket:fd until:nil didClose:&didClose];
  close(fd);
  [self assertRefusedWithoutLeak:response];
  XCTAssertTrue(didClose);
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 1);
}

- (void)testPipelinedRequestsAreChecked
{
  int fd = [self connectedSocket];
  NSString *unauthorized = [self request:@"GET /probe HTTP/1.1" headers:@[]];
  [self send:[@[[self authorizedProbe], unauthorized, [self authorizedProbe]] componentsJoinedByString:@""] toSocket:fd];
  BOOL didClose = NO;
  NSString *response = [self readSocket:fd until:nil didClose:&didClose];
  close(fd);
  XCTAssertTrue([response hasPrefix:@"HTTP/1.1 200"], @"%@", response);
  [self assertRefusedWithoutLeak:response];
  XCTAssertTrue(didClose);
  // The last one is dropped with the connection.
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 1);
}

- (void)testAuthorizedErrorsAndOptions
{
  NSString *header = [@"Authorization: Bearer " stringByAppendingString:MTLToken];
  for (NSString *line in @[@"OPTIONS /probe HTTP/1.1", @"OPTIONS * HTTP/1.1", @"GET /health HTTP/1.1", @"DELETE /probe HTTP/1.1"]) {
    int fd = [self connectedSocket];
    [self send:[self request:line headers:@[header, @"Origin: http://example.com"]] toSocket:fd];
    NSString *response = [self readSocket:fd until:@"unknown command" didClose:NULL];
    close(fd);
    XCTAssertTrue([response containsString:@"HTTP/1.1 404"], @"%@", response);
    XCTAssertTrue([response containsString:@"unknown command"], @"%@", response);
    XCTAssertFalse([response.lowercaseString containsString:@"access-control"], @"%@", response);
  }
  XCTAssertEqual(atomic_load(&gAuthorizedHits), 0);
}

- (void)testOnlyAuthorizedRequestsCountAsActivity
{
  uint64_t start = self.server.lifetime.lastRequestTime;
  XCTAssertTrue(start > 0);
  int fd = [self connectedSocket];
  [self send:[self request:@"GET /probe HTTP/1.1" headers:@[]] toSocket:fd];
  [self readSocket:fd until:nil didClose:NULL];
  close(fd);
  XCTAssertEqual(self.server.lifetime.lastRequestTime, start);

  fd = [self connectedSocket];
  [self send:[self authorizedProbe] toSocket:fd];
  [self readSocket:fd until:@"probe-ok" didClose:NULL];
  close(fd);
  XCTAssertTrue(self.server.lifetime.lastRequestTime > start);
}

- (void)testServerIsNotReachableFromTheNetwork
{
  struct ifaddrs *interfaces = NULL;
  XCTAssertEqual(getifaddrs(&interfaces), 0);
  NSUInteger checked = 0;
  for (struct ifaddrs *current = interfaces; NULL != current; current = current->ifa_next) {
    if (NULL == current->ifa_addr || AF_INET != current->ifa_addr->sa_family
        || 0 != (current->ifa_flags & (unsigned int)IFF_LOOPBACK) || 0 == (current->ifa_flags & (unsigned int)IFF_UP)) {
      continue;
    }
    struct sockaddr_in address;
    memcpy(&address, current->ifa_addr, sizeof(address));
    int fd = [self socketConnectedToAddress:address.sin_addr.s_addr];
    XCTAssertLessThan(fd, 0);
    if (fd >= 0) {
      close(fd);
    }
    checked++;
  }
  freeifaddrs(interfaces);
  if (0 == checked) {
    XCTSkip(@"No network interface besides loopback");
  }
}

@end
