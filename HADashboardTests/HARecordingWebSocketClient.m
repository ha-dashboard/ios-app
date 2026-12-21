#import "HARecordingWebSocketClient.h"

@implementation HARecordingWebSocketClient
- (instancetype)init {
    self = [super initWithURL:[NSURL URLWithString:@"ws://127.0.0.1:1"] token:@"test"];
    if (self) _commands = [NSMutableArray array];
    return self;
}
- (BOOL)isAuthenticated { return YES; }
- (NSInteger)sendCommand:(NSDictionary *)command {
    [self.commands addObject:command];
    return (NSInteger)self.commands.count;
}
@end
