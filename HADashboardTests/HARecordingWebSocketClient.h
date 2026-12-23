#import "HAConnectionManager.h"
#import "HAWebSocketClient.h"

@interface HAConnectionManager (RecordingClientTestAccess)
@property (nonatomic, strong) HAWebSocketClient *wsClient;
@end

/// An authenticated client that records commands instead of sending them.
@interface HARecordingWebSocketClient : HAWebSocketClient
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *commands; // message id = index + 1
@end
