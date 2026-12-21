#import <Foundation/Foundation.h>

@class HAEntity;
@class HAConnectionManager;
@class HALovelaceDashboard;
@class HAFloor;

extern NSString *const HAConnectionManagerDidConnectNotification;
extern NSString *const HAConnectionManagerDidDisconnectNotification;
extern NSString *const HAConnectionManagerEntityDidUpdateNotification;        // userInfo: @{@"entity": HAEntity}
extern NSString *const HAConnectionManagerDidReceiveAllStatesNotification;    // userInfo: @{@"entities": NSDictionary}
extern NSString *const HAConnectionManagerDidReceiveLovelaceNotification;     // userInfo: @{@"dashboard": HALovelaceDashboard}
extern NSString *const HAConnectionManagerDidReceiveDashboardListNotification; // userInfo: @{@"dashboards": NSArray}
extern NSString *const HAConnectionManagerDidReceiveRegistriesNotification;    // userInfo: nil (registries ready)
extern NSString *const HAConnectionManagerHADidStartNotification;              // userInfo: nil (HA fully started, all integrations loaded)
extern NSString *const HAConnectionManagerDidReceiveCurrentUserNotification;   // userInfo: nil (see currentUserId, currentUserIsAdmin)

@protocol HAConnectionManagerDelegate <NSObject>
@optional
- (void)connectionManagerDidConnect:(HAConnectionManager *)manager;
- (void)connectionManager:(HAConnectionManager *)manager didDisconnectWithError:(NSError *)error;
- (void)connectionManager:(HAConnectionManager *)manager didUpdateEntity:(HAEntity *)entity;
- (void)connectionManager:(HAConnectionManager *)manager didReceiveAllStates:(NSDictionary<NSString *, HAEntity *> *)entities;
- (void)connectionManager:(HAConnectionManager *)manager didReceiveLovelaceDashboard:(HALovelaceDashboard *)dashboard;
- (void)connectionManager:(HAConnectionManager *)manager didReceiveDashboardList:(NSArray<NSDictionary *> *)dashboards;
- (void)connectionManagerDidFailToLoadLovelaceDashboard:(HAConnectionManager *)manager;
@end


@interface HAConnectionManager : NSObject

@property (nonatomic, weak) id<HAConnectionManagerDelegate> delegate;
@property (nonatomic, readonly, getter=isConnected) BOOL connected;

/// YES when the dashboard is rendering from cached data (before first live update).
@property (nonatomic, readonly) BOOL showingCachedData;

+ (instancetype)sharedManager;

/// Home Assistant id of the signed-in user, requested on every connection.
/// Until the answer arrives this is the id last seen on the same server, if
/// any, which may be another user's; see currentUserIsKnown.
@property (nonatomic, copy, readonly) NSString *currentUserId;

/// Whether the signed-in user is an administrator. NO while currentUserIsKnown is NO.
@property (nonatomic, readonly) BOOL currentUserIsAdmin;

/// YES once Home Assistant has described the user on this connection.
@property (nonatomic, readonly) BOOL currentUserIsKnown;

/// Load cached entity states and dashboard config from disk into memory.
/// Call before connect to enable instant launch from cache.
/// Returns YES if cached data was loaded.
- (BOOL)loadCachedStateIfAvailable;

/// Configure and connect using stored auth credentials
- (void)connect;
- (void)disconnect;

/// Remove all in-memory entities and dashboard config (used by "Clear Cache").
- (void)clearEntityStore;

/// Fetch all entity states via REST, then subscribe via WebSocket
- (void)fetchAllStates;

/// Fetch Lovelace dashboard config. Pass nil for default dashboard.
- (void)fetchLovelaceConfig:(NSString *)urlPath;

/// Last fetched Lovelace dashboard
@property (nonatomic, strong, readonly) HALovelaceDashboard *lovelaceDashboard;

/// Fetch the list of available dashboards
- (void)fetchDashboardList;

/// Last fetched dashboard list. Each entry has "url_path" and "title" keys.
/// The default dashboard is prepended with url_path=nil, title="Default".
@property (nonatomic, copy, readonly) NSArray<NSDictionary *> *availableDashboards;

/// Call a service (uses WebSocket if connected, falls back to REST)
- (void)callService:(NSString *)service
           inDomain:(NSString *)domain
           withData:(NSDictionary *)data
    entityId:(NSString *)entityId;

/// Send a WebSocket command and receive the result via completion handler.
/// The completion block is called on the main queue with (result, error).
- (void)sendCommand:(NSDictionary *)command
         completion:(void (^)(id result, NSError *error))completion;

/// Render a Jinja template through the authenticated Home Assistant API.
/// The completion is called on the main queue with rendered plain text.
- (void)renderTemplate:(NSString *)templateString
            completion:(void (^)(NSString *rendered, NSError *error))completion;

/// Get a cached entity by ID
- (HAEntity *)entityForId:(NSString *)entityId;

/// Get all cached entities
- (NSDictionary<NSString *, HAEntity *> *)allEntities;

/// Area name for an entity (nil if entity has no area assignment)
- (NSString *)areaNameForEntityId:(NSString *)entityId;

/// Area ID for an entity (nil if entity has no area assignment)
- (NSString *)areaIdForEntityId:(NSString *)entityId;

/// Raw entity registry entries (NSArray of NSDictionary), available after registries load
@property (nonatomic, strong, readonly) NSArray *entityRegistryEntries;

/// Area names dictionary: area_id -> area name
@property (nonatomic, strong, readonly) NSDictionary<NSString *, NSString *> *areaNamesByAreaId;

/// Entity area map: entity_id -> area_id
@property (nonatomic, strong, readonly) NSDictionary<NSString *, NSString *> *entityAreaMap;

/// Device area map: device_id -> area_id
@property (nonatomic, strong, readonly) NSDictionary<NSString *, NSString *> *deviceAreaMapping;

/// Device name map: device_id -> display name
@property (nonatomic, strong, readonly) NSDictionary<NSString *, NSString *> *deviceNamesByDeviceId;

/// Entity device map: entity_id -> device_id
@property (nonatomic, strong, readonly) NSDictionary<NSString *, NSString *> *entityDeviceMapping;

/// Entity's own name as stored in the entity registry (user-set "name",
/// else the integration-provided "original_name") — before any device-name
/// prefix is stripped. Empty if registries aren't loaded.
@property (nonatomic, strong, readonly) NSDictionary<NSString *, NSString *> *entityRegistryNamesByEntityId;

/// Floor registry entries (available after registries load, nil if HA doesn't support floors)
@property (nonatomic, copy, readonly) NSArray<HAFloor *> *floors;

/// Look up the floor for a given area_id (nil if area has no floor assignment)
- (HAFloor *)floorForAreaId:(NSString *)areaId;

/// Floor name map: area_id -> floor display name. Empty if floors aren't
/// loaded or HA doesn't support them (older versions).
@property (nonatomic, strong, readonly) NSDictionary<NSString *, NSString *> *floorNamesByAreaId;

/// Whether area/entity/device registries have been loaded
@property (nonatomic, readonly) BOOL registriesLoaded;

/// Subscribe to a WebSocket event type. Returns subscription message ID.
/// The handler is called on the main queue for each matching event.
/// Call unsubscribeFromEventWithId: to stop.
- (NSInteger)subscribeToEventType:(NSString *)eventType
                          handler:(void (^)(NSDictionary *eventData))handler;

/// Subscribe with an arbitrary WebSocket command (e.g. mobile_app/push_notification_channel).
/// Returns subscription message ID. The handler receives the raw `event`
/// object for each message on that subscription.
- (NSInteger)subscribeWithCommand:(NSDictionary *)command
                          handler:(void (^)(NSDictionary *eventData))handler;

/// Subscribe with an arbitrary command and report whether Home Assistant
/// accepted the subscription. The event handler remains registered only after
/// a successful result response.
- (NSInteger)subscribeWithCommand:(NSDictionary *)command
                          handler:(void (^)(NSDictionary *eventData))handler
                       completion:(void (^)(BOOL success, NSError *error))completion;

/// Unsubscribe from a previously registered event subscription.
- (void)unsubscribeFromEventWithId:(NSInteger)subscriptionId;

@end
