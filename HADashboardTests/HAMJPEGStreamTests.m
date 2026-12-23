#import <XCTest/XCTest.h>
#import "HAMJPEGStreamParser.h"
#import "HAEntity.h"
#import "HAAuthManager.h"
#import "HACameraEntityCell.h"
#import <objc/runtime.h>

#pragma mark - HAMJPEGStreamParser Test Access

@interface HAMJPEGStreamParser (TestAccess)
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic, copy) NSData *boundaryData;
- (void)extractBoundaryFromContentType:(NSString *)contentType;
- (void)extractFrames;
- (void)decodeJPEGFromChunk:(NSData *)chunk;
@end

#pragma mark - MJPEG Parser Tests

@interface HAMJPEGStreamParserTests : XCTestCase
@property (nonatomic, strong) HAMJPEGStreamParser *parser;
@end

@implementation HAMJPEGStreamParserTests

- (void)setUp {
    [super setUp];
    self.parser = [[HAMJPEGStreamParser alloc] init];
}

- (void)tearDown {
    [self.parser stop];
    self.parser = nil;
    [super tearDown];
}

- (void)testInitCreatesParser {
    XCTAssertNotNil(self.parser);
    XCTAssertFalse(self.parser.isStreaming);
}

- (void)testStopWithoutStartDoesNotCrash {
    XCTAssertNoThrow([self.parser stop]);
}

- (void)testBoundaryExtractionStandard {
    // Standard HA MJPEG Content-Type
    [self.parser extractBoundaryFromContentType:@"multipart/x-mixed-replace; boundary=frame"];
    NSString *boundary = [[NSString alloc] initWithData:self.parser.boundaryData encoding:NSUTF8StringEncoding];
    XCTAssertTrue([boundary containsString:@"--frame"], @"Boundary should contain '--frame', got: %@", boundary);
}

- (void)testBoundaryExtractionWithDashes {
    [self.parser extractBoundaryFromContentType:@"multipart/x-mixed-replace;boundary=--myboundary"];
    NSString *boundary = [[NSString alloc] initWithData:self.parser.boundaryData encoding:NSUTF8StringEncoding];
    XCTAssertTrue([boundary containsString:@"--myboundary"], @"Boundary should contain '--myboundary', got: %@", boundary);
}

- (void)testBoundaryExtractionQuoted {
    [self.parser extractBoundaryFromContentType:@"multipart/x-mixed-replace; boundary=\"frameboundary\""];
    NSString *boundary = [[NSString alloc] initWithData:self.parser.boundaryData encoding:NSUTF8StringEncoding];
    XCTAssertTrue([boundary containsString:@"--frameboundary"], @"Boundary should contain '--frameboundary', got: %@", boundary);
}

- (void)testBoundaryExtractionNilContentType {
    [self.parser extractBoundaryFromContentType:nil];
    XCTAssertNotNil(self.parser.boundaryData, @"Should use fallback boundary when Content-Type is nil");
}

- (void)testBoundaryExtractionNoBoundaryParam {
    [self.parser extractBoundaryFromContentType:@"multipart/x-mixed-replace"];
    XCTAssertNotNil(self.parser.boundaryData, @"Should use fallback boundary when no boundary= param");
}

- (void)testFrameExtractionWithValidJPEG {
    // Build a mock MJPEG multipart response with a minimal JPEG
    // JPEG SOI marker = FF D8, EOI = FF D9
    uint8_t miniJPEG[] = {
        0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00,
        0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9
    };
    NSData *jpegData = [NSData dataWithBytes:miniJPEG length:sizeof(miniJPEG)];

    // Build multipart body: headers + JPEG + boundary
    NSString *boundary = @"--frame";
    NSMutableData *body = [NSMutableData data];

    // First frame
    NSString *headers = [NSString stringWithFormat:@"Content-Type: image/jpeg\r\nContent-Length: %lu\r\n\r\n", (unsigned long)jpegData.length];
    [body appendData:[headers dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:jpegData];
    [body appendData:[[NSString stringWithFormat:@"\r\n%@\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];

    // Second frame (to verify extraction stops at boundary)
    [body appendData:[headers dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:jpegData];

    // Set up parser
    self.parser.buffer = [body mutableCopy];
    self.parser.boundaryData = [[NSString stringWithFormat:@"\r\n%@\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding];

    // Track frame delivery
    __block NSInteger frameCount = 0;
    self.parser.frameHandler = ^(UIImage *frame) {
        frameCount++;
    };

    // Need to set streaming=YES for extractFrames to work
    [self.parser setValue:@YES forKey:@"streaming"];

    // Extract frames
    [self.parser extractFrames];

    // The first frame should be extracted (between start and boundary)
    // The second frame has no trailing boundary yet, so stays in buffer
    // Frame decoding is async, so we just verify the buffer was consumed
    XCTAssertTrue(self.parser.buffer.length < body.length,
                  @"Buffer should be partially consumed after frame extraction");
}

- (void)testDecodeJPEGFromChunkWithNoJPEGMarker {
    // Chunk without JPEG SOI marker should be silently ignored
    uint8_t garbage[] = {0x00, 0x01, 0x02, 0x03, 0x04};
    NSData *chunk = [NSData dataWithBytes:garbage length:sizeof(garbage)];

    // Should not crash
    [self.parser setValue:@YES forKey:@"streaming"];
    XCTAssertNoThrow([self.parser decodeJPEGFromChunk:chunk]);
}

- (void)testDecodeJPEGFromChunkWithHeadersBeforeSOI {
    // Simulate a chunk that has HTTP headers before the JPEG SOI
    NSMutableData *chunk = [NSMutableData data];
    [chunk appendData:[@"Content-Type: image/jpeg\r\nContent-Length: 22\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding]];
    // Minimal JPEG
    uint8_t miniJPEG[] = {0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x02, 0xFF, 0xD9};
    [chunk appendData:[NSData dataWithBytes:miniJPEG length:sizeof(miniJPEG)]];

    [self.parser setValue:@YES forKey:@"streaming"];
    // Should find the SOI and not crash
    XCTAssertNoThrow([self.parser decodeJPEGFromChunk:chunk]);
}

@end

#pragma mark - Stream Lifetime Tests

@interface HACameraEntityCell (MJPEGTestAccess)
@property (nonatomic, copy) NSString *currentEntityId;
@property (nonatomic, strong) HAMJPEGStreamParser *streamParser;
- (void)startMJPEGStream;
- (void)stopRefresh;
@end

/// A camera that keeps dropping its stream starts a new parser on every
/// reconnect, so each finished parser and its URL session must be released.
@interface HAMJPEGStreamLifetimeTests : XCTestCase
@property (nonatomic, assign) IMP originalIsConfigured;
@property (nonatomic, assign) IMP originalServerURL;
@property (nonatomic, strong) HAEntity *entity; // the cell holds its entity weakly
@end

@implementation HAMJPEGStreamLifetimeTests

- (void)setUp {
    [super setUp];
    // Nothing listens on port 9, so every stream fails at once.
    self.originalIsConfigured = [self replace:@selector(isConfigured) with:imp_implementationWithBlock(^BOOL(id auth) {
        return YES;
    })];
    self.originalServerURL = [self replace:@selector(serverURL) with:imp_implementationWithBlock(^NSString *(id auth) {
        return @"http://127.0.0.1:9";
    })];
}

- (void)tearDown {
    [self replace:@selector(isConfigured) with:self.originalIsConfigured];
    [self replace:@selector(serverURL) with:self.originalServerURL];
    [super tearDown];
}

- (IMP)replace:(SEL)selector with:(IMP)implementation {
    return method_setImplementation(class_getInstanceMethod([HAAuthManager class], selector), implementation);
}

- (HACameraEntityCell *)cameraCell {
    HACameraEntityCell *cell = [[HACameraEntityCell alloc] initWithFrame:CGRectMake(0, 0, 320, 200)];
    self.entity = [[HAEntity alloc] initWithDictionary:@{
        @"entity_id": @"camera.front_door", @"state": @"idle", @"attributes": @{}
    }];
    cell.entity = self.entity;
    cell.currentEntityId = cell.entity.entityId;
    return cell;
}

- (void)waitUntil:(BOOL (^)(void))condition description:(NSString *)description {
    XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc]
        initWithPredicate:[NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
            return condition();
        }] object:nil];
    expectation.expectationDescription = description;
    [self waitForExpectations:@[expectation] timeout:10.0];
}

- (void)testParserIsReleasedAfterStreamError {
    __weak HAMJPEGStreamParser *weakParser = nil;
    XCTestExpectation *failed = [self expectationWithDescription:@"stream failed"];
    @autoreleasepool {
        HAMJPEGStreamParser *parser = [[HAMJPEGStreamParser alloc] init];
        weakParser = parser;
        parser.errorHandler = ^(NSError *error) { [failed fulfill]; };
        [parser startWithURL:[NSURL URLWithString:@"http://127.0.0.1:9/stream"] authToken:nil];
    }
    [self waitForExpectations:@[failed] timeout:10.0];
    [self waitUntil:^BOOL{ return weakParser == nil; }
        description:@"The URL session must let go of the parser once the stream has failed"];
}

- (void)testCameraCellReleasesParserAfterStreamError {
    HACameraEntityCell *cell = [self cameraCell];
    __weak HAMJPEGStreamParser *weakParser = nil;
    @autoreleasepool {
        [cell startMJPEGStream];
        weakParser = cell.streamParser;
        XCTAssertNotNil(weakParser);
    }
    [self waitUntil:^BOOL{ return weakParser == nil; }
        description:@"A failed stream's parser must be released"];
    XCTAssertNil(cell.streamParser);
}

- (void)testCameraCellReleasesParserAfterStop {
    HACameraEntityCell *cell = [self cameraCell];
    __weak HAMJPEGStreamParser *weakParser = nil;
    @autoreleasepool {
        [cell startMJPEGStream];
        weakParser = cell.streamParser;
        XCTAssertNotNil(weakParser);
        [cell stopRefresh];
    }
    [self waitUntil:^BOOL{ return weakParser == nil; }
        description:@"A stopped stream's parser must be released"];
}

@end

#pragma mark - Camera Entity Tests

@interface HACameraStreamPathTests : XCTestCase
@end

@implementation HACameraStreamPathTests

- (void)testCameraStreamPathFormat {
    HAEntity *entity = [[HAEntity alloc] initWithDictionary:@{
        @"entity_id": @"camera.front_door", @"state": @"idle",
        @"attributes": @{@"friendly_name": @"Front Door"}
    }];
    XCTAssertEqualObjects([entity cameraStreamPath], @"/api/camera_proxy_stream/camera.front_door");
}

- (void)testCameraStreamPathNilEntity {
    HAEntity *entity = [[HAEntity alloc] initWithDictionary:@{
        @"state": @"idle", @"attributes": @{}
    }];
    XCTAssertNil([entity cameraStreamPath]);
}

- (void)testCameraProxyPathStillWorks {
    HAEntity *entity = [[HAEntity alloc] initWithDictionary:@{
        @"entity_id": @"camera.back_yard", @"state": @"streaming",
        @"attributes": @{@"friendly_name": @"Back Yard"}
    }];
    XCTAssertEqualObjects([entity cameraProxyPath], @"/api/camera_proxy/camera.back_yard");
    XCTAssertEqualObjects([entity cameraStreamPath], @"/api/camera_proxy_stream/camera.back_yard");
}

@end

#pragma mark - Stream Mode Tests

@interface HACameraStreamModeTests : XCTestCase
@end

@implementation HACameraStreamModeTests

- (void)tearDown {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"HADevStreamMode"];
    [super tearDown];
}

- (void)testDefaultStreamModeIsAuto {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"HADevStreamMode"];
    NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:@"HADevStreamMode"];
    // nil defaults → auto (mode 0)
    XCTAssertNil(mode, @"Default should be nil (auto)");
}

- (void)testStreamModeSettings {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];

    [ud setObject:@"mjpeg" forKey:@"HADevStreamMode"];
    XCTAssertEqualObjects([ud stringForKey:@"HADevStreamMode"], @"mjpeg");

    [ud setObject:@"hls" forKey:@"HADevStreamMode"];
    XCTAssertEqualObjects([ud stringForKey:@"HADevStreamMode"], @"hls");

    [ud setObject:@"snapshot" forKey:@"HADevStreamMode"];
    XCTAssertEqualObjects([ud stringForKey:@"HADevStreamMode"], @"snapshot");

    [ud setObject:@"auto" forKey:@"HADevStreamMode"];
    XCTAssertEqualObjects([ud stringForKey:@"HADevStreamMode"], @"auto");
}

- (void)testEntityStreamFeatureFlag {
    // Entity with STREAM support (bit 1 = 2)
    HAEntity *streaming = [[HAEntity alloc] initWithDictionary:@{
        @"entity_id": @"camera.arlo", @"state": @"idle",
        @"attributes": @{@"supported_features": @3} // ON_OFF=1 + STREAM=2
    }];
    XCTAssertTrue(([streaming supportedFeatures] & 2) != 0, @"Should support STREAM");

    // Entity without STREAM support
    HAEntity *snapshot = [[HAEntity alloc] initWithDictionary:@{
        @"entity_id": @"camera.ring", @"state": @"idle",
        @"attributes": @{@"supported_features": @0}
    }];
    XCTAssertFalse(([snapshot supportedFeatures] & 2) != 0, @"Should not support STREAM");
}

@end
