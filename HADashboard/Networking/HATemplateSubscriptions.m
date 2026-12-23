#import "HATemplateSubscriptions.h"
#import "HAConnectionManager.h"
#import "HALog.h"

/// Seconds Home Assistant may spend on the first render before refusing.
static const NSInteger kTemplateTimeout = 3;

@interface HATemplateSubscription : NSObject
@property (nonatomic, assign) NSInteger messageId; // 0 when not subscribed
@property (nonatomic, copy) NSString *text;        // nil until rendered or refused
@end

@implementation HATemplateSubscription
@end

@interface HATemplateSubscriptions ()
@property (nonatomic, strong) HAConnectionManager *manager;
@property (nonatomic, strong) NSMutableDictionary<NSString *, HATemplateSubscription *> *subscriptions;
@end

@implementation HATemplateSubscriptions

- (instancetype)initWithConnectionManager:(HAConnectionManager *)manager {
    self = [super init];
    if (self) {
        _manager = manager;
        _subscriptions = [NSMutableDictionary dictionary];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(managerDidConnect:)
                                                     name:HAConnectionManagerDidConnectNotification
                                                   object:manager];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(managerDidDisconnect:)
                                                     name:HAConnectionManagerDidDisconnectNotification
                                                   object:manager];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    for (HATemplateSubscription *subscription in _subscriptions.allValues) {
        if (subscription.messageId > 0) [_manager unsubscribeFromEventWithId:subscription.messageId];
    }
}

- (void)setActiveTemplates:(NSSet<NSString *> *)templates {
    for (NSString *templateString in self.subscriptions.allKeys) {
        if ([templates containsObject:templateString]) continue;
        NSInteger messageId = self.subscriptions[templateString].messageId;
        [self.subscriptions removeObjectForKey:templateString];
        if (messageId > 0) [self.manager unsubscribeFromEventWithId:messageId];
    }
    for (NSString *templateString in templates) {
        if (self.subscriptions[templateString]) continue;
        self.subscriptions[templateString] = [[HATemplateSubscription alloc] init];
        [self subscribeToTemplate:templateString];
    }
}

- (NSString *)textForTemplate:(NSString *)templateString {
    return self.subscriptions[templateString].text ?: @"";
}

#pragma mark - Connection

- (void)managerDidConnect:(NSNotification *)notification {
    for (NSString *templateString in self.subscriptions.allKeys) {
        [self subscribeToTemplate:templateString];
    }
}

- (void)managerDidDisconnect:(NSNotification *)notification {
    // Message ids start again on the next connection.
    for (HATemplateSubscription *subscription in self.subscriptions.allValues) {
        subscription.messageId = 0;
    }
}

/// Subscribes once; a refused template is tried again only on the next connection.
- (void)subscribeToTemplate:(NSString *)templateString {
    HATemplateSubscription *subscription = self.subscriptions[templateString];
    __weak typeof(self) weakSelf = self;
    __weak HATemplateSubscription *weakSubscription = subscription;
    void (^setText)(NSString *) = ^(NSString *text) {
        typeof(self) strongSelf = weakSelf;
        HATemplateSubscription *current = weakSubscription;
        // Ignore an answer that was on its way when the template was dropped.
        if (!current || strongSelf.subscriptions[templateString] != current) return;
        if ([current.text isEqualToString:text]) return;
        current.text = text;
        if (strongSelf.onChange) strongSelf.onChange();
    };
    subscription.messageId = [self.manager subscribeWithCommand:@{
        @"type": @"render_template",
        @"template": templateString,
        @"timeout": @(kTemplateTimeout),
    } handler:^(NSDictionary *event) {
        id result = event[@"result"];
        if (result) setText([HATemplateSubscriptions textForResult:result]);
    } completion:^(BOOL success, NSError *error) {
        if (success) return;
        weakSubscription.messageId = 0;
        if (error.code != HAConnectionManagerErrorCommandRefused) return; // the connection dropped
        HALogW(@"markdown", @"Template refused: %@", error.localizedDescription);
        if (!weakSubscription.text) setText(templateString);
    }];
}

#pragma mark - Results

+ (NSString *)textForResult:(id)result {
    if ([result isKindOfClass:[NSString class]]) return result;
    if ([result isKindOfClass:[NSNumber class]]) {
        if (CFGetTypeID((__bridge CFTypeRef)result) == CFBooleanGetTypeID()) {
            return [result boolValue] ? @"true" : @"false";
        }
        if (CFNumberIsFloatType((__bridge CFNumberRef)result)) {
            return [NSString stringWithFormat:@"%.15g", [result doubleValue]];
        }
        return [result stringValue];
    }
    if ([NSJSONSerialization isValidJSONObject:result]) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
        return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    }
    return @""; // null
}

@end
