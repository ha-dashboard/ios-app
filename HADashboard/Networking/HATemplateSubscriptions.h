#import <Foundation/Foundation.h>

@class HAConnectionManager;

/// Keeps Jinja templates rendered by Home Assistant, one WebSocket
/// subscription per distinct template.
///
/// Home Assistant re-renders a template when an entity it uses changes and
/// pushes the result. Unlike the REST endpoint, which is for administrators
/// only, this is open to every user. Use on the main thread.
@interface HATemplateSubscriptions : NSObject

- (instancetype)initWithConnectionManager:(HAConnectionManager *)manager NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Templates to keep rendered. Those already active keep their subscription
/// and text; the others are unsubscribed and forgotten.
- (void)setActiveTemplates:(NSSet<NSString *> *)templates;

/// The last rendered text; empty until the first result. If Home Assistant
/// refuses a template that was never rendered, this is its source, as in Home
/// Assistant's own Markdown card.
- (NSString *)textForTemplate:(NSString *)templateString;

/// Called when the text of an active template changes.
@property (nonatomic, copy) void (^onChange)(void);

/// Text for a result, which Home Assistant converts to a native type when it
/// looks like one.
+ (NSString *)textForResult:(id)result;

@end
