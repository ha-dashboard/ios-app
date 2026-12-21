#import "HAConnectionManager.h"
#import "HAAPIClient.h"
#import "HAWebSocketClient.h"
#import "HAAuthManager.h"
#import "HAEntity.h"
#import "HAFloor.h"
#import "HALovelaceParser.h"
#import "HAStrategyResolver.h"
#import "HADemoDataProvider.h"
#import "HACacheManager.h"
#import "HAEntityStateCache.h"
#import "HADashboardConfigCache.h"
#import "HALog.h"
#import "HAStateLocalizer.h"
#import "HAStrings.h"
#import <SystemConfiguration/SCNetworkReachability.h>

NSString *const HAConnectionManagerDidConnectNotification           = @"HAConnectionManagerDidConnect";
NSString *const HAConnectionManagerDidDisconnectNotification        = @"HAConnectionManagerDidDisconnect";
NSString *const HAConnectionManagerEntityDidUpdateNotification      = @"HAConnectionManagerEntityDidUpdate";
NSString *const HAConnectionManagerDidReceiveAllStatesNotification  = @"HAConnectionManagerDidReceiveAllStates";
NSString *const HAConnectionManagerDidReceiveLovelaceNotification   = @"HAConnectionManagerDidReceiveLovelace";
NSString *const HAConnectionManagerDidReceiveDashboardListNotification = @"HAConnectionManagerDidReceiveDashboardList";
NSString *const HAConnectionManagerDidReceiveRegistriesNotification    = @"HAConnectionManagerDidReceiveRegistries";
NSString *const HAConnectionManagerHADidStartNotification             = @"HAConnectionManagerHADidStart";
NSString *const HAConnectionManagerDidReceiveCurrentUserNotification   = @"HAConnectionManagerDidReceiveCurrentUser";

static NSString *const kCurrentUserIdsKey = @"HACurrentUserIds"; // server URL -> user id

// Reconnect backoff: delay doubles each attempt (2, 4, 8, 16s...) until it
// reaches kReconnectCapInterval, then settles into a jittered steady state
// between kReconnectCapInterval and kReconnectMaxInterval so a fleet of
// kiosk iPads doesn't all reconnect in lockstep after an HA restart.
static const NSTimeInterval kReconnectBaseInterval = 2.0;
static const NSTimeInterval kReconnectCapInterval  = 30.0;
static const NSTimeInterval kReconnectMaxInterval  = 60.0;

@interface HAConnectionManager () <HAWebSocketClientDelegate>
@property (nonatomic, strong) HAAPIClient *apiClient;
@property (nonatomic, strong) HAWebSocketClient *wsClient;
@property (nonatomic, strong) NSMutableDictionary<NSString *, HAEntity *> *entityStore;
@property (nonatomic, assign, readwrite, getter=isConnected) BOOL connected;
@property (nonatomic, assign) NSInteger reconnectAttempt;
@property (nonatomic, strong) NSTimer *reconnectTimer;
@property (nonatomic, assign) BOOL intentionalDisconnect;
/// Returns a value in [0, 1). Isolated so tests can inject a deterministic
/// sequence via the TestAccess category instead of real randomness.
@property (nonatomic, copy) double (^reconnectJitterProvider)(void);
@property (nonatomic, assign) SCNetworkReachabilityRef reachabilityRef;
@property (nonatomic, strong, readwrite) HALovelaceDashboard *lovelaceDashboard;
@property (nonatomic, copy) NSDictionary *pendingStrategyConfig; // stored for re-resolution after states/registries load
@property (nonatomic, copy, readwrite) NSArray<NSDictionary *> *availableDashboards;
@property (nonatomic, assign) NSInteger lovelaceMessageId;
@property (nonatomic, copy) NSString *lovelaceRequestedPath; // dashboard path that lovelaceMessageId was sent for
@property (nonatomic, assign) NSInteger dashboardListMessageId;
@property (nonatomic, assign) NSInteger areaRegistryMessageId;
@property (nonatomic, assign) NSInteger entityRegistryMessageId;
@property (nonatomic, assign) NSInteger deviceRegistryMessageId;
@property (nonatomic, assign) NSInteger floorRegistryMessageId;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *areaNames;      // area_id -> area name
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *entityAreaMap;   // entity_id -> area_id
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *deviceAreaMap;   // device_id -> area_id
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *deviceNameMap;   // device_id -> name
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *entityDeviceMap; // entity_id -> device_id
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *entityRegistryNameMap; // entity_id -> registry name (before device-prefix stripping)
@property (nonatomic, copy, readwrite) NSArray<HAFloor *> *floors;
@property (nonatomic, strong) NSDictionary<NSString *, HAFloor *> *floorByAreaId;   // area_id -> HAFloor
@property (nonatomic, assign) BOOL areasLoaded;
@property (nonatomic, assign) BOOL entitiesRegistryLoaded;
@property (nonatomic, assign) BOOL devicesLoaded;
@property (nonatomic, assign) BOOL floorsLoaded;
@property (nonatomic, assign, readwrite) BOOL registriesLoaded;
@property (nonatomic, strong) id rawEntityRegistry; // stored for reprocessing after device registry
@property (nonatomic, strong) id rawAreaRegistry;   // stored for floor-area mapping
@property (nonatomic, strong) id rawFloorRegistry;  // processed once the area registry is also loaded
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, void (^)(id, NSError *)> *pendingCompletions;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, void (^)(NSDictionary *)> *eventHandlers; // subscriptionId -> handler
@property (nonatomic, assign, readwrite) BOOL showingCachedData;
@property (nonatomic, copy, readwrite) NSString *currentUserId;
@property (nonatomic, assign, readwrite) BOOL currentUserIsAdmin;
@property (nonatomic, assign, readwrite) BOOL currentUserIsKnown;
@property (nonatomic, copy) NSString *lastConnectedServerURL; // detect server URL change

- (void)openWebSocketConnection;
- (NSTimeInterval)reconnectDelayForAttempt:(NSInteger)attempt;
- (void)startReachabilityMonitoring;
- (void)stopReachabilityMonitoring;
- (void)reachabilityBecameReachable;
@end

static void HAConnectionManagerReachabilityCallback(SCNetworkReachabilityRef target,
                                                      SCNetworkReachabilityFlags flags,
                                                      void *info) {
    BOOL reachable = (flags & kSCNetworkReachabilityFlagsReachable) != 0 &&
                      (flags & kSCNetworkReachabilityFlagsConnectionRequired) == 0;
    if (!reachable) return;

    HAConnectionManager *manager = (__bridge HAConnectionManager *)info;
    dispatch_async(dispatch_get_main_queue(), ^{
        [manager reachabilityBecameReachable];
    });
}

@implementation HAConnectionManager

+ (instancetype)sharedManager {
    static HAConnectionManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[HAConnectionManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _entityStore = [NSMutableDictionary dictionary];
        _pendingCompletions = [NSMutableDictionary dictionary];
        _eventHandlers = [NSMutableDictionary dictionary];
        _reconnectJitterProvider = ^double {
            return (double)arc4random() / (double)UINT32_MAX;
        };
    }
    return self;
}

- (void)dealloc {
    [self.reconnectTimer invalidate];
    [self stopReachabilityMonitoring];
}

#pragma mark - Connection

- (void)connect {
    HAAuthManager *auth = [HAAuthManager sharedManager];

    // Demo mode: load bundled demo data instead of connecting to a real server
    if (auth.isDemoMode) {
        [self loadDemoData];
        return;
    }

    if (!auth.isConfigured) {
        HALogW(@"conn", @"Cannot connect — not configured");
        return;
    }

    // -connect is the explicit entry point: a user action (tap retry, pull
    // to refresh) or the app/scene becoming active. Any of those means the
    // outage situation may have changed, so cancel a pending backoff timer
    // and start a fresh attempt sequence. The timer-driven path
    // (-reconnectTimerFired) calls -openWebSocketConnection directly and
    // does NOT go through here, so it does not reset reconnectAttempt —
    // that was the bug: every timer-driven retry routed through -connect,
    // which reset the counter back to 0 before scheduleReconnect could
    // compute a grown delay from it.
    [self cancelReconnect];
    self.intentionalDisconnect = NO;
    self.reconnectAttempt = 0;

    [self startReachabilityMonitoring];

    [self openWebSocketConnection];
}

/// Opens the REST/WebSocket clients without touching reconnectAttempt or
/// intentionalDisconnect. Called by the public -connect (after it resets
/// the backoff state) and by -reconnectTimerFired (which must preserve the
/// attempt counter across retries).
- (void)openWebSocketConnection {
    HAAuthManager *auth = [HAAuthManager sharedManager];

    // Configure cache manager with current server URL
    NSString *serverURL = auth.serverURL;
    if (serverURL) {
        // If server URL changed, clear in-memory entity store (stale entities from old server)
        if (self.lastConnectedServerURL && ![self.lastConnectedServerURL isEqualToString:serverURL]) {
            HALogI(@"conn", @"Server URL changed, clearing stale entity store");
            @synchronized(self.entityStore) {
                [self.entityStore removeAllObjects];
            }
            self.lovelaceDashboard = nil;
        }
        self.lastConnectedServerURL = serverURL;
        [HACacheManager sharedManager].serverURL = serverURL;
    }
    [self restoreCurrentUserForServerURL:serverURL];

    // Set up REST client
    self.apiClient = [[HAAPIClient alloc] initWithBaseURL:auth.restBaseURL token:auth.accessToken];

    // Set up WebSocket client
    [self dropRequestsAndSubscriptions]; // a client being replaced reports no disconnect
    self.wsClient = [[HAWebSocketClient alloc] initWithURL:auth.webSocketURL token:auth.accessToken];
    self.wsClient.delegate = self;
    [self.wsClient connect];
}

- (BOOL)loadCachedStateIfAvailable {
    HAAuthManager *auth = [HAAuthManager sharedManager];
    if (auth.isDemoMode || !auth.isConfigured) return NO;

    NSString *serverURL = auth.serverURL;
    if (!serverURL) return NO;
    [HACacheManager sharedManager].serverURL = serverURL;
    self.lastConnectedServerURL = serverURL;
    [self restoreCurrentUserForServerURL:serverURL];

    BOOL loaded = NO;

    // Load cached entity states
    // Load any cached HA state translations synchronously, before the first
    // render (docs/plans/i18n-plan.md §2.7). The real HA profile language
    // isn't known until after connect (that needs a round trip), but we
    // persist the server's last-resolved language on every prior connect
    // (+[HAStateLocalizer lastResolvedLanguageCode]) and prefer that over
    // the device/app chrome language — a French HA on an English iPad
    // should show French states immediately offline, not just after the
    // first post-connect refresh. -refreshStateLocalizerLanguage corrects
    // this (and updates the persisted value) once connected.
    NSString *bestGuessLanguage = [HAStateLocalizer coldStartLanguageWithOverride:[HAStrings overrideLanguageCode]
                                                                  persistedLanguage:[HAStateLocalizer lastResolvedLanguageCode]
                                                                  appChromeLanguage:[HAStrings activeLanguageCode]];
    [[HAStateLocalizer sharedLocalizer] loadCachedStateForLanguage:bestGuessLanguage];

    NSDictionary<NSString *, NSDictionary *> *cachedStates = [[HAEntityStateCache sharedCache] loadCachedStates];
    if (cachedStates.count > 0) {
        @synchronized(self.entityStore) {
            for (NSString *entityId in cachedStates) {
                HAEntity *entity = [[HAEntity alloc] initWithDictionary:cachedStates[entityId]];
                self.entityStore[entityId] = entity;
            }
        }
        HALogI(@"conn", @"Loaded %lu cached entities for instant launch", (unsigned long)cachedStates.count);
        loaded = YES;
    }

    // Load cached dashboard config
    NSString *dashboardPath = auth.selectedDashboardPath;
    NSDictionary *cachedConfig = [[HADashboardConfigCache sharedCache] loadCachedConfigForDashboard:dashboardPath];
    if (cachedConfig) {
        self.lovelaceDashboard = [HALovelaceParser parseDashboardFromDictionary:cachedConfig];
        if (self.lovelaceDashboard) {
            HALogI(@"conn", @"Loaded cached dashboard config for instant launch");
            loaded = YES;
        }
    }

    if (loaded) {
        self.showingCachedData = YES;
    }
    return loaded;
}

- (void)loadDemoData {
    HALogI(@"conn", @"Loading demo data");
    [self restoreCurrentUserForServerURL:nil];

    HADemoDataProvider *demo = [HADemoDataProvider sharedProvider];

    // Populate entity store with demo entities
    @synchronized(self.entityStore) {
        [self.entityStore removeAllObjects];
        [self.entityStore addEntriesFromDictionary:demo.allEntities];
    }

    // Set demo dashboard — respect previously selected path if available
    NSString *selectedPath = [[HAAuthManager sharedManager] selectedDashboardPath];
    if (selectedPath) {
        self.lovelaceDashboard = [demo dashboardForPath:selectedPath];
    } else {
        self.lovelaceDashboard = demo.demoDashboard;
    }
    self.availableDashboards = demo.availableDashboards;

    // Mark as connected (for UI purposes)
    self.connected = YES;
    self.registriesLoaded = YES;

    // Start state simulation
    [demo startSimulation];

    // Post notifications to update UI
    [self.delegate connectionManagerDidConnect:self];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerDidConnectNotification
                      object:self];

    NSDictionary *entities = [self allEntities];
    [self.delegate connectionManager:self didReceiveAllStates:entities];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerDidReceiveAllStatesNotification
                      object:self
                    userInfo:@{@"entities": entities}];

    if (self.lovelaceDashboard) {
        [self.delegate connectionManager:self didReceiveLovelaceDashboard:self.lovelaceDashboard];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAConnectionManagerDidReceiveLovelaceNotification
                          object:self
                        userInfo:@{@"dashboard": self.lovelaceDashboard}];
    } else {
        if ([self.delegate respondsToSelector:@selector(connectionManagerDidFailToLoadLovelaceDashboard:)]) {
            [self.delegate connectionManagerDidFailToLoadLovelaceDashboard:self];
        }
    }

    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerDidReceiveDashboardListNotification
                      object:self
                    userInfo:@{@"dashboards": self.availableDashboards}];

    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerDidReceiveRegistriesNotification
                      object:self];
}

- (void)disconnect {
    // Stop demo simulation if running
    if ([[HAAuthManager sharedManager] isDemoMode]) {
        [[HADemoDataProvider sharedProvider] stopSimulation];
    }

    self.intentionalDisconnect = YES;
    [self cancelReconnect];
    [self stopReachabilityMonitoring];
    [self.wsClient disconnect];

    [self dropRequestsAndSubscriptions];
    self.wsClient = nil;
    self.apiClient = nil;
    self.connected = NO;

    // Keep entityStore and lovelaceDashboard in memory for cache-first launch.
    // They'll be replaced by fresh data on next connect. If the server URL
    // changes, connect() clears them.
    self.pendingStrategyConfig = nil;
    self.availableDashboards = nil;
    self.areaNames = nil;
    self.entityAreaMap = nil;
    self.deviceAreaMap = nil;
    self.entityRegistryNameMap = nil;
    self.floors = nil;
    self.floorByAreaId = nil;
    self.rawEntityRegistry = nil;
    self.rawAreaRegistry = nil;
    self.rawFloorRegistry = nil;
    self.registriesLoaded = NO;
    self.areasLoaded = NO;
    self.entitiesRegistryLoaded = NO;
    self.devicesLoaded = NO;
    self.floorsLoaded = NO;
    self.lovelaceMessageId = 0;
    self.lovelaceRequestedPath = nil;
    self.dashboardListMessageId = 0;
    self.areaRegistryMessageId = 0;
    self.entityRegistryMessageId = 0;
    self.deviceRegistryMessageId = 0;
    self.floorRegistryMessageId = 0;
}

/// Forget everything tied to the current socket. Message ids start at 1 again
/// on the next one, so a handler or completion left behind would receive an
/// unrelated subscription's events or another command's result.
- (void)dropRequestsAndSubscriptions {
    [self.eventHandlers removeAllObjects];

    // Fail pending completion handlers so callers don't hang indefinitely
    NSDictionary<NSNumber *, void (^)(id, NSError *)> *pending = [self.pendingCompletions copy];
    [self.pendingCompletions removeAllObjects];
    NSError *disconnectError = [NSError errorWithDomain:@"HAConnectionManager" code:-3
        userInfo:@{NSLocalizedDescriptionKey: @"Disconnected"}];
    for (NSNumber *key in pending) {
        void (^completion)(id, NSError *) = pending[key];
        completion(nil, disconnectError);
    }
}

- (void)clearEntityStore {
    @synchronized(self.entityStore) {
        [self.entityStore removeAllObjects];
    }
    self.lovelaceDashboard = nil;
    HALogI(@"conn", @"Entity store and dashboard cleared");
}

#pragma mark - Data

- (void)fetchAllStates {
    // Demo mode: entities are already in-memory, just re-deliver them
    if ([[HAAuthManager sharedManager] isDemoMode]) {
        NSDictionary *entities = [self allEntities];
        [self.delegate connectionManager:self didReceiveAllStates:entities];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAConnectionManagerDidReceiveAllStatesNotification
                          object:self
                        userInfo:@{@"entities": entities}];
        return;
    }
    if (!self.apiClient) return;

    [self.apiClient getStatesWithCompletion:^(id response, NSError *error) {
        if (error) {
            HALogE(@"conn", @"Failed to fetch states: %@", error);
            return;
        }

        if (![response isKindOfClass:[NSArray class]]) return;

        NSArray *stateArray = (NSArray *)response;
        @synchronized(self.entityStore) {
            for (NSDictionary *stateDict in stateArray) {
                if (![stateDict isKindOfClass:[NSDictionary class]]) continue;
                NSString *entityId = stateDict[@"entity_id"];
                if (!entityId) continue;

                HAEntity *existing = self.entityStore[entityId];
                if (existing) {
                    [existing updateWithDictionary:stateDict];
                } else {
                    HAEntity *entity = [[HAEntity alloc] initWithDictionary:stateDict];
                    self.entityStore[entityId] = entity;
                }
            }
        }

        NSDictionary *snapshot = [self allEntities];

        // Re-resolve pending strategy dashboard now that entities are available
        if (self.pendingStrategyConfig && snapshot.count > 0) {
            HALogD(@"conn", @"Re-resolving strategy dashboard with %lu entities", (unsigned long)snapshot.count);
            HALovelaceDashboard *resolved =
                [HAStrategyResolver resolveDashboardWithStrategy:self.pendingStrategyConfig
                                                       entities:snapshot
                                                      areaNames:self.areaNames ?: @{}
                                                  entityAreaMap:self.entityAreaMap ?: @{}
                                                 deviceAreaMap:self.deviceAreaMap ?: @{}
                                                         floors:self.floors
                                                 entityRegistry:self.entityRegistryEntries];
            if (resolved) {
                self.lovelaceDashboard = resolved;
                if ([self.delegate respondsToSelector:@selector(connectionManager:didReceiveLovelaceDashboard:)]) {
                    [self.delegate connectionManager:self didReceiveLovelaceDashboard:self.lovelaceDashboard];
                }
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:HAConnectionManagerDidReceiveLovelaceNotification
                                  object:self
                                userInfo:@{@"dashboard": self.lovelaceDashboard}];
            }
        }

        // Cache entity states to disk (debounced)
        self.showingCachedData = NO;
        [[HAEntityStateCache sharedCache] entitiesDidUpdate:snapshot];

        HALogI(@"conn", @"REST /api/states complete — %lu entities", (unsigned long)snapshot.count);
        [self.delegate connectionManager:self didReceiveAllStates:snapshot];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAConnectionManagerDidReceiveAllStatesNotification
                          object:self
                        userInfo:@{@"entities": snapshot}];
    }];
}

- (void)fetchDashboardList {
    // Demo mode: re-deliver the demo dashboard list
    if ([[HAAuthManager sharedManager] isDemoMode]) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAConnectionManagerDidReceiveDashboardListNotification
                          object:self
                        userInfo:@{@"dashboards": self.availableDashboards}];
        return;
    }
    if (self.wsClient.isAuthenticated) {
        self.dashboardListMessageId = [self.wsClient fetchDashboardList];
    } else {
        HALogW(@"conn", @"Cannot fetch dashboard list — WebSocket not authenticated");
    }
}

- (void)fetchLovelaceConfig:(NSString *)urlPath {
    // Demo mode: look up dashboard from demo provider and deliver via standard pipeline
    if ([[HAAuthManager sharedManager] isDemoMode]) {
        HALovelaceDashboard *dash = [[HADemoDataProvider sharedProvider] dashboardForPath:urlPath];
        if (dash) {
            self.lovelaceDashboard = dash;
            [self.delegate connectionManager:self didReceiveLovelaceDashboard:dash];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:HAConnectionManagerDidReceiveLovelaceNotification
                              object:self
                            userInfo:@{@"dashboard": dash}];
        }
        return;
    }

    if (self.wsClient.isAuthenticated) {
        // Clear any pending strategy from a previous dashboard so that a
        // concurrent fetchAllStates completion doesn't overwrite the new
        // dashboard with a stale strategy resolution.
        self.pendingStrategyConfig = nil;
        self.lovelaceRequestedPath = [urlPath copy];
        self.lovelaceMessageId = [self.wsClient fetchLovelaceConfigForDashboard:urlPath];
    } else {
        HALogW(@"conn", @"Cannot fetch Lovelace — WebSocket not authenticated");
    }
}

- (void)callService:(NSString *)service
           inDomain:(NSString *)domain
           withData:(NSDictionary *)data
    entityId:(NSString *)entityId {

    if (!service || !domain) {
        HALogW(@"conn", @"callService: missing service (%@) or domain (%@), ignoring", service, domain);
        return;
    }

    NSMutableDictionary *serviceData = data ? [data mutableCopy] : [NSMutableDictionary dictionary];
    if (entityId) {
        serviceData[@"entity_id"] = entityId;
    }

    // Apply optimistic state update before sending — UI refreshes immediately
    [self applyOptimisticUpdateForService:service domain:domain data:serviceData entityId:entityId];

    // In demo mode, just log and return (no actual service call)
    if ([[HAAuthManager sharedManager] isDemoMode]) {
        HALogD(@"conn", @"Demo mode: simulated %@.%@ for %@", domain, service, entityId);
        return;
    }

    // Prefer WebSocket if connected
    if (self.wsClient.isAuthenticated) {
        [self.wsClient callService:service inDomain:domain withData:serviceData];
    } else if (self.apiClient) {
        [self.apiClient callService:service inDomain:domain withData:serviceData completion:^(id response, NSError *error) {
            if (error) {
                HALogE(@"conn", @"Service call failed: %@", error);
            }
        }];
    }
}

#pragma mark - Optimistic Updates

- (void)applyOptimisticUpdateForService:(NSString *)service
                                 domain:(NSString *)domain
                                   data:(NSDictionary *)data
                               entityId:(NSString *)entityId {
    if (!entityId) return;

    HAEntity *entity;
    @synchronized(self.entityStore) {
        entity = self.entityStore[entityId];
    }
    if (!entity) return;

    NSString *optimisticState = nil;
    NSDictionary *attrOverrides = nil;

    // --- On/Off/Toggle for binary-state domains ---
    if ([service isEqualToString:@"turn_on"]) {
        optimisticState = @"on";
        // Light with brightness
        id brightness = data[@"brightness"];
        if (brightness && [domain isEqualToString:HAEntityDomainLight]) {
            attrOverrides = @{HAAttrBrightness: brightness};
        }
    } else if ([service isEqualToString:@"turn_off"]) {
        optimisticState = @"off";
    } else if ([service isEqualToString:@"toggle"]) {
        // Only apply optimistic toggle for domains that support it
        if ([domain isEqualToString:HAEntityDomainLight] ||
            [domain isEqualToString:HAEntityDomainSwitch] ||
            [domain isEqualToString:HAEntityDomainInputBoolean] ||
            [domain isEqualToString:HAEntityDomainFan] ||
            [domain isEqualToString:HAEntityDomainAutomation] ||
            [domain isEqualToString:HAEntityDomainSiren] ||
            [domain isEqualToString:HAEntityDomainHumidifier] ||
            [domain isEqualToString:HAEntityDomainCover]) {
            optimisticState = entity.isOn ? @"off" : @"on";
        }
    }
    // --- Climate ---
    else if ([service isEqualToString:@"set_temperature"] &&
             [domain isEqualToString:HAEntityDomainClimate]) {
        id temp = data[@"temperature"];
        if (temp) attrOverrides = @{@"temperature": temp};
    } else if ([service isEqualToString:@"set_hvac_mode"] &&
               [domain isEqualToString:HAEntityDomainClimate]) {
        id mode = data[@"hvac_mode"];
        if ([mode isKindOfClass:[NSString class]]) {
            optimisticState = mode;
            // Also update hvac_action to match the new mode for UI consistency
            // In real HA, hvac_action reflects actual HVAC activity and may differ
            // from mode (e.g., mode=heat but action=idle when target reached).
            // For optimistic UI, assume the unit is actively working in new mode.
            NSString *action;
            if ([mode isEqualToString:@"heat"]) {
                action = @"heating";
            } else if ([mode isEqualToString:@"cool"]) {
                action = @"cooling";
            } else if ([mode isEqualToString:@"dry"]) {
                action = @"drying";
            } else if ([mode isEqualToString:@"fan_only"]) {
                action = @"fan";
            } else if ([mode isEqualToString:@"off"]) {
                action = @"off";
            } else {
                action = @"idle"; // auto, heat_cool, or unknown
            }
            attrOverrides = @{@"hvac_action": action};
        }
    }
    // --- Cover ---
    else if ([service isEqualToString:@"open_cover"]) {
        optimisticState = @"open";
    } else if ([service isEqualToString:@"close_cover"]) {
        optimisticState = @"closed";
    } else if ([service isEqualToString:@"set_cover_position"]) {
        id position = data[@"position"];
        if (position) attrOverrides = @{@"current_position": position};
    }
    // --- Lock ---
    else if ([service isEqualToString:@"lock"]) {
        optimisticState = @"locked";
    } else if ([service isEqualToString:@"unlock"]) {
        optimisticState = @"unlocked";
    }
    // --- Input number / number ---
    else if ([service isEqualToString:@"set_value"] &&
             ([domain isEqualToString:HAEntityDomainInputNumber] ||
              [domain isEqualToString:HAEntityDomainNumber])) {
        id value = data[@"value"];
        if (value) optimisticState = [NSString stringWithFormat:@"%@", value];
    }
    // --- Input select / select ---
    else if ([service isEqualToString:@"select_option"] &&
             ([domain isEqualToString:HAEntityDomainInputSelect] ||
              [domain isEqualToString:HAEntityDomainSelect])) {
        id option = data[@"option"];
        if ([option isKindOfClass:[NSString class]]) optimisticState = option;
    }
    // --- Vacuum ---
    else if ([service isEqualToString:@"start"] &&
             [domain isEqualToString:HAEntityDomainVacuum]) {
        optimisticState = @"cleaning";
    } else if ([service isEqualToString:@"return_to_base"] &&
               [domain isEqualToString:HAEntityDomainVacuum]) {
        optimisticState = @"returning";
    }
    // --- Fan ---
    else if ([service isEqualToString:@"set_percentage"] &&
             [domain isEqualToString:HAEntityDomainFan]) {
        id pct = data[@"percentage"];
        if (pct) attrOverrides = @{@"percentage": pct};
    }
    // --- Humidifier ---
    else if ([service isEqualToString:@"set_humidity"] &&
             [domain isEqualToString:HAEntityDomainHumidifier]) {
        id humidity = data[@"humidity"];
        if (humidity) attrOverrides = @{@"humidity": humidity};
    }

    if (!optimisticState && !attrOverrides) return;

    @synchronized(self.entityStore) {
        [entity applyOptimisticState:optimisticState attributeOverrides:attrOverrides];
    }

    // Dispatch the standard entity update notification — existing reload pipeline handles the rest
    [self.delegate connectionManager:self didUpdateEntity:entity];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerEntityDidUpdateNotification
                      object:self
                    userInfo:@{@"entity": entity}];
}

- (void)sendCommand:(NSDictionary *)command
         completion:(void (^)(id result, NSError *error))completion {
    if (!self.wsClient.isAuthenticated) {
        if (completion) {
            NSError *err = [NSError errorWithDomain:@"HAConnectionManager" code:-1
                userInfo:@{NSLocalizedDescriptionKey: @"WebSocket not connected"}];
            completion(nil, err);
        }
        return;
    }
    NSInteger msgId = [self.wsClient sendCommand:command];
    if (completion) {
        self.pendingCompletions[@(msgId)] = [completion copy];
    }
}

- (void)renderTemplate:(NSString *)templateString
            completion:(void (^)(NSString *rendered, NSError *error))completion {
    if (!self.apiClient) {
        NSError *error = [NSError errorWithDomain:@"HAConnectionManager" code:-4
            userInfo:@{NSLocalizedDescriptionKey: @"Home Assistant is not connected"}];
        if (completion) completion(nil, error);
        return;
    }
    [self.apiClient renderTemplate:templateString completion:^(id response, NSError *error) {
        if (completion) {
            completion([response isKindOfClass:[NSString class]] ? response : nil, error);
        }
    }];
}

- (NSInteger)subscribeToEventType:(NSString *)eventType
                          handler:(void (^)(NSDictionary *eventData))handler {
    return [self subscribeWithCommand:@{
        @"type": @"subscribe_events",
        @"event_type": eventType,
    } handler:^(NSDictionary *event) {
        handler(event[@"data"] ?: event);
    }];
}

- (NSInteger)subscribeWithCommand:(NSDictionary *)command
                          handler:(void (^)(NSDictionary *eventData))handler {
    return [self subscribeWithCommand:command handler:handler completion:nil];
}

- (NSInteger)subscribeWithCommand:(NSDictionary *)command
                          handler:(void (^)(NSDictionary *eventData))handler
                       completion:(void (^)(BOOL success, NSError *error))completion {
    if (!self.wsClient.isAuthenticated || !handler) return 0;
    NSInteger msgId = [self.wsClient sendCommand:command];
    self.eventHandlers[@(msgId)] = [handler copy];
    if (completion) {
        __weak typeof(self) weakSelf = self;
        self.pendingCompletions[@(msgId)] = ^(id result, NSError *error) {
            (void)result;
            if (error) [weakSelf.eventHandlers removeObjectForKey:@(msgId)];
            completion(error == nil, error);
        };
    }
    return msgId;
}

- (void)unsubscribeFromEventWithId:(NSInteger)subscriptionId {
    [self.eventHandlers removeObjectForKey:@(subscriptionId)];
    if (self.wsClient.isAuthenticated && subscriptionId > 0) {
        [self.wsClient sendCommand:@{
            @"type": @"unsubscribe_events",
            @"subscription": @(subscriptionId),
        }];
    }
}

- (HAEntity *)entityForId:(NSString *)entityId {
    @synchronized(self.entityStore) {
        return self.entityStore[entityId];
    }
}

- (NSDictionary<NSString *, HAEntity *> *)allEntities {
    @synchronized(self.entityStore) {
        return [self.entityStore copy];
    }
}

#pragma mark - Registry Processing

- (void)processAreaRegistry:(id)result {
    if (![result isKindOfClass:[NSArray class]]) return;
    self.rawAreaRegistry = result;
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (NSDictionary *area in (NSArray *)result) {
        if (![area isKindOfClass:[NSDictionary class]]) continue;
        NSString *areaId = area[@"area_id"];
        NSString *name = area[@"name"];
        if (areaId && name) {
            map[areaId] = name;
        }
    }
    self.areaNames = [map copy];
    HALogD(@"conn", @"Loaded %lu areas", (unsigned long)map.count);
}

- (void)processDeviceRegistry:(id)result {
    if (![result isKindOfClass:[NSArray class]]) return;
    NSMutableDictionary *areaMap = [NSMutableDictionary dictionary];
    NSMutableDictionary *nameMap = [NSMutableDictionary dictionary];
    for (NSDictionary *device in (NSArray *)result) {
        if (![device isKindOfClass:[NSDictionary class]]) continue;
        NSString *deviceId = device[@"id"];
        if (![deviceId isKindOfClass:[NSString class]] || deviceId.length == 0) continue;
        NSString *areaId = device[@"area_id"];
        if ([areaId isKindOfClass:[NSString class]] && areaId.length > 0) {
            areaMap[deviceId] = areaId;
        }
        // "?:" only short-circuits on nil, not NSNull, so a JSON null name_by_user
        // (common when the user hasn't renamed the device) must be checked
        // explicitly or it masks the "name" fallback below.
        id nameByUser = device[@"name_by_user"];
        NSString *name = [nameByUser isKindOfClass:[NSString class]] ? nameByUser : device[@"name"];
        if ([name isKindOfClass:[NSString class]] && name.length > 0) {
            nameMap[deviceId] = name;
        }
    }
    self.deviceAreaMap = [areaMap copy];
    self.deviceNameMap = [nameMap copy];
    HALogD(@"conn", @"Loaded %lu device->area, %lu device->name mappings",
           (unsigned long)areaMap.count, (unsigned long)nameMap.count);
}

- (void)processEntityRegistry:(id)result {
    // Store raw result for reprocessing if device registry arrives later
    self.rawEntityRegistry = result;
    [self buildEntityAreaMap];
}

- (void)buildEntityAreaMap {
    id result = self.rawEntityRegistry;
    if (![result isKindOfClass:[NSArray class]]) return;
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSMutableDictionary *deviceMap = [NSMutableDictionary dictionary];
    NSMutableDictionary *registryNameMap = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in (NSArray *)result) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSString *entityId = entry[@"entity_id"];
        if (!entityId) continue;

        // The entity's own registry name (user-set "name", else the
        // integration-provided "original_name"), before any device-name
        // prefix is stripped — used by HAEntityNameResolver to compute the
        // "entity" part of a multi-item entity-name-config. Guard against
        // JSON null the same way as the device name map below.
        id registryNameRaw = entry[@"name"];
        NSString *registryName = [registryNameRaw isKindOfClass:[NSString class]] ? registryNameRaw : entry[@"original_name"];
        if ([registryName isKindOfClass:[NSString class]] && registryName.length > 0) {
            registryNameMap[entityId] = registryName;
        }

        // Enrich the entity with registry fields
        HAEntity *entity;
        @synchronized(self.entityStore) {
            entity = self.entityStore[entityId];
        }
        if (entity) {
            id entityCategory = entry[@"entity_category"];
            if ([entityCategory isKindOfClass:[NSString class]] && [entityCategory length] > 0) {
                entity.entityCategory = entityCategory;
            } else {
                entity.entityCategory = nil;
            }
            id hiddenBy = entry[@"hidden_by"];
            if ([hiddenBy isKindOfClass:[NSString class]] && [hiddenBy length] > 0) {
                entity.hiddenBy = hiddenBy;
            } else {
                entity.hiddenBy = nil;
            }
            id disabledBy = entry[@"disabled_by"];
            if ([disabledBy isKindOfClass:[NSString class]] && [disabledBy length] > 0) {
                entity.disabledBy = disabledBy;
            } else {
                entity.disabledBy = nil;
            }
            id platform = entry[@"platform"];
            if ([platform isKindOfClass:[NSString class]] && [platform length] > 0) {
                entity.platform = platform;
            } else {
                entity.platform = nil;
            }
        }

        // Direct area assignment takes priority
        NSString *areaId = entry[@"area_id"];
        if ([areaId isKindOfClass:[NSString class]] && areaId.length > 0) {
            map[entityId] = areaId;
            continue;
        }
        // Fall back to device's area
        NSString *deviceId = entry[@"device_id"];
        if ([deviceId isKindOfClass:[NSString class]] && deviceId.length > 0) {
            deviceMap[entityId] = deviceId;
            NSString *deviceArea = self.deviceAreaMap[deviceId];
            if (deviceArea) {
                map[entityId] = deviceArea;
            }
        }
    }

    // Second pass: infer area for scene entities from their controlled entities.
    // Scenes typically have no area_id/device_id in the entity registry, but their
    // state attributes contain an "entity_id" array listing the entities they control.
    // If all controlled entities share the same area, assign the scene to that area.
    @synchronized(self.entityStore) {
        for (NSString *entityId in self.entityStore) {
            if (map[entityId]) continue; // Already has area
            HAEntity *entity = self.entityStore[entityId];
            if (![[entity domain] isEqualToString:@"scene"]) continue;

            NSArray *controlledIds = entity.attributes[@"entity_id"];
            if (![controlledIds isKindOfClass:[NSArray class]] || controlledIds.count == 0) continue;

            NSString *inferredArea = nil;
            BOOL consistent = YES;
            for (NSString *cid in controlledIds) {
                if (![cid isKindOfClass:[NSString class]]) continue;
                NSString *cArea = map[cid];
                if (!cArea) continue;
                if (!inferredArea) {
                    inferredArea = cArea;
                } else if (![inferredArea isEqualToString:cArea]) {
                    consistent = NO;
                    break;
                }
            }
            if (consistent && inferredArea) {
                map[entityId] = inferredArea;
            }
        }
    }

    self.entityAreaMap = [map copy];
    self.entityDeviceMap = [deviceMap copy];
    self.entityRegistryNameMap = [registryNameMap copy];
    HALogD(@"conn", @"Built %lu entity->area, %lu entity->device mappings",
           (unsigned long)map.count, (unsigned long)deviceMap.count);
}

- (void)checkRegistriesComplete {
    // Floors are optional (older HA rejects the command), but the floor
    // response still marks floorsLoaded so dashboards rebuild with floor names.
    if (!self.areasLoaded || !self.devicesLoaded || !self.entitiesRegistryLoaded || !self.floorsLoaded) return;

    // Rebuild entity area map now that device registry is available for fallback
    [self buildEntityAreaMap];
    // Floor->area mapping needs the area registry, which may arrive after floors
    if (self.rawFloorRegistry) {
        [self processFloorRegistry:self.rawFloorRegistry];
    }

    self.registriesLoaded = YES;
    HALogI(@"conn", @"All registries loaded (%lu floors)", (unsigned long)self.floors.count);

    // Re-resolve pending strategy dashboard with updated area/entity maps
    if (self.pendingStrategyConfig) {
        NSDictionary *currentEntities = [self allEntities];
        if (currentEntities.count > 0) {
            HALogD(@"conn", @"Re-resolving strategy dashboard with registries (%lu areas)",
                  (unsigned long)self.areaNames.count);
            HALovelaceDashboard *resolved =
                [HAStrategyResolver resolveDashboardWithStrategy:self.pendingStrategyConfig
                                                       entities:currentEntities
                                                      areaNames:self.areaNames ?: @{}
                                                  entityAreaMap:self.entityAreaMap ?: @{}
                                                 deviceAreaMap:self.deviceAreaMap ?: @{}
                                                         floors:self.floors
                                                 entityRegistry:self.entityRegistryEntries];
            if (resolved) {
                self.lovelaceDashboard = resolved;
                if ([self.delegate respondsToSelector:@selector(connectionManager:didReceiveLovelaceDashboard:)]) {
                    [self.delegate connectionManager:self didReceiveLovelaceDashboard:self.lovelaceDashboard];
                }
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:HAConnectionManagerDidReceiveLovelaceNotification
                                  object:self
                                userInfo:@{@"dashboard": self.lovelaceDashboard}];
            }
        }
    }

    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerDidReceiveRegistriesNotification
                      object:self];
}

- (void)processFloorRegistry:(id)result {
    if (![result isKindOfClass:[NSArray class]]) {
        HALogW(@"conn", @"Floor registry not available (older HA version)");
        return;
    }

    // Build floor objects from registry response
    NSMutableDictionary<NSString *, HAFloor *> *floorById = [NSMutableDictionary dictionary];
    for (NSDictionary *floorDict in (NSArray *)result) {
        if (![floorDict isKindOfClass:[NSDictionary class]]) continue;
        HAFloor *floor = [[HAFloor alloc] initWithDictionary:floorDict];
        if (floor.floorId) {
            floorById[floor.floorId] = floor;
        }
    }

    // The WebSocket floor registry may not include area lists.
    // Build floor->area mapping from the area registry (rawAreaRegistry)
    // where each area has a floor_id field.
    if ([self.rawAreaRegistry isKindOfClass:[NSArray class]]) {
        NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *floorAreas = [NSMutableDictionary dictionary];
        for (NSDictionary *areaDict in (NSArray *)self.rawAreaRegistry) {
            if (![areaDict isKindOfClass:[NSDictionary class]]) continue;
            NSString *areaId = areaDict[@"area_id"];
            NSString *floorId = areaDict[@"floor_id"];
            if ([areaId isKindOfClass:[NSString class]] && [floorId isKindOfClass:[NSString class]] && floorId.length > 0) {
                if (!floorAreas[floorId]) {
                    floorAreas[floorId] = [NSMutableArray array];
                }
                [floorAreas[floorId] addObject:areaId];
            }
        }
        // Assign area IDs to floors (overrides any existing areaIds if floor didn't come with them)
        for (NSString *floorId in floorAreas) {
            HAFloor *floor = floorById[floorId];
            if (floor && floor.areaIds.count == 0) {
                floor.areaIds = [floorAreas[floorId] copy];
            }
        }
    }

    NSMutableArray<HAFloor *> *floorList = [[floorById allValues] mutableCopy];
    NSMutableDictionary<NSString *, HAFloor *> *areaLookup = [NSMutableDictionary dictionary];
    for (HAFloor *floor in floorList) {
        for (NSString *areaId in floor.areaIds) {
            areaLookup[areaId] = floor;
        }
    }

    self.floors = [floorList copy];
    self.floorByAreaId = [areaLookup copy];
    HALogD(@"conn", @"Loaded %lu floors with %lu area mappings",
          (unsigned long)floorList.count, (unsigned long)areaLookup.count);
}

- (HAFloor *)floorForAreaId:(NSString *)areaId {
    if (!areaId) return nil;
    return self.floorByAreaId[areaId];
}

- (NSDictionary<NSString *, NSString *> *)floorNamesByAreaId {
    if (self.floorByAreaId.count == 0) return @{};
    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionaryWithCapacity:self.floorByAreaId.count];
    for (NSString *areaId in self.floorByAreaId) {
        HAFloor *floor = self.floorByAreaId[areaId];
        if ([floor.name isKindOfClass:[NSString class]] && floor.name.length > 0) {
            map[areaId] = floor.name;
        }
    }
    return [map copy];
}

- (NSString *)areaNameForEntityId:(NSString *)entityId {
    NSString *areaId = self.entityAreaMap[entityId];
    if (!areaId) return nil;
    return self.areaNames[areaId];
}

- (NSString *)areaIdForEntityId:(NSString *)entityId {
    return self.entityAreaMap[entityId];
}

- (NSArray *)entityRegistryEntries {
    if ([self.rawEntityRegistry isKindOfClass:[NSArray class]]) {
        return (NSArray *)self.rawEntityRegistry;
    }
    return @[];
}

- (NSDictionary<NSString *, NSString *> *)areaNamesByAreaId {
    return self.areaNames ?: @{};
}

- (NSDictionary<NSString *, NSString *> *)deviceAreaMapping {
    return self.deviceAreaMap ?: @{};
}

- (NSDictionary<NSString *, NSString *> *)deviceNamesByDeviceId {
    return self.deviceNameMap ?: @{};
}

- (NSDictionary<NSString *, NSString *> *)entityDeviceMapping {
    return self.entityDeviceMap ?: @{};
}

- (NSDictionary<NSString *, NSString *> *)entityRegistryNamesByEntityId {
    return self.entityRegistryNameMap ?: @{};
}

#pragma mark - Reconnection

- (void)scheduleReconnect {
    if (self.intentionalDisconnect) return;

    [self cancelReconnect];

    self.reconnectAttempt++;
    NSTimeInterval delay = [self reconnectDelayForAttempt:self.reconnectAttempt];

    HALogI(@"conn", @"Reconnecting in %.1fs (attempt %ld)", delay, (long)self.reconnectAttempt);

    self.reconnectTimer = [NSTimer scheduledTimerWithTimeInterval:delay
                                                          target:self
                                                        selector:@selector(reconnectTimerFired)
                                                        userInfo:nil
                                                         repeats:NO];
}

/// Pure backoff-delay computation: exponential growth (2, 4, 8, 16s...)
/// until it reaches kReconnectCapInterval, then a jittered steady state in
/// [kReconnectCapInterval, kReconnectMaxInterval]. Small jitter is applied
/// while ramping up too, so a fleet of devices that all lost the connection
/// at the same moment doesn't retry in lockstep.
- (NSTimeInterval)reconnectDelayForAttempt:(NSInteger)attempt {
    if (attempt < 1) attempt = 1;
    double jitter = self.reconnectJitterProvider ? self.reconnectJitterProvider() : 0.0;
    if (jitter < 0.0) jitter = 0.0;
    if (jitter >= 1.0) jitter = 0.999999;

    NSTimeInterval uncapped = kReconnectBaseInterval * pow(2.0, (double)(attempt - 1));
    if (uncapped >= kReconnectCapInterval) {
        return kReconnectCapInterval + jitter * (kReconnectMaxInterval - kReconnectCapInterval);
    }

    NSTimeInterval jitterFactor = 0.85 + jitter * 0.30; // ±15%
    return uncapped * jitterFactor;
}

- (void)reconnectTimerFired {
    if (self.intentionalDisconnect) return;
    [self openWebSocketConnection];
}

- (void)cancelReconnect {
    [self.reconnectTimer invalidate];
    self.reconnectTimer = nil;
}

#pragma mark - Reachability

/// Starts monitoring the configured HA server's reachability so a
/// WiFi/network drop that recovers reconnects immediately instead of
/// waiting out whatever backoff delay happens to be pending.
- (void)startReachabilityMonitoring {
    if (self.reachabilityRef) return;

    NSString *host = [[HAAuthManager sharedManager] restBaseURL].host;
    if (host.length == 0) return;

    SCNetworkReachabilityRef ref = SCNetworkReachabilityCreateWithName(NULL, host.UTF8String);
    if (!ref) return;

    SCNetworkReachabilityContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
    if (SCNetworkReachabilitySetCallback(ref, HAConnectionManagerReachabilityCallback, &context) &&
        SCNetworkReachabilityScheduleWithRunLoop(ref, CFRunLoopGetMain(), kCFRunLoopDefaultMode)) {
        self.reachabilityRef = ref;
    } else {
        CFRelease(ref);
    }
}

- (void)stopReachabilityMonitoring {
    if (!self.reachabilityRef) return;
    SCNetworkReachabilityUnscheduleFromRunLoop(self.reachabilityRef, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    CFRelease(self.reachabilityRef);
    self.reachabilityRef = NULL;
}

/// Called (on the main queue) when the server's host becomes reachable
/// again. Only acts while we're disconnected and not intentionally so —
/// i.e. mid-outage — in which case it resets the backoff and reconnects
/// right away via the public -connect path.
- (void)reachabilityBecameReachable {
    if (self.connected || self.intentionalDisconnect) return;
    HALogI(@"conn", @"Network reachable again — reconnecting immediately");
    [self connect];
}

#pragma mark - State Localizer (Phase 2 i18n — docs/plans/i18n-plan.md §2)

/// Resolves the HA-content language (§2.6: in-app override ->
/// frontend/get_user_data -> get_config -> app chrome language -> "en")
/// and kicks off HAStateLocalizer's fetch for it. Also (re)subscribes to
/// live language-preference pushes so a profile language change in the HA
/// UI is picked up without a reconnect.
- (void)refreshStateLocalizerLanguage {
    NSString *override = [HAStrings overrideLanguageCode];
    if (override.length > 0) {
        [[HAStateLocalizer sharedLocalizer] refreshForLanguage:override connectionManager:self];
        [self subscribeToHAContentLanguageChanges];
        return;
    }

    __weak typeof(self) weakSelf = self;
    [self sendCommand:@{@"type": @"frontend/get_user_data", @"key": @"language"}
           completion:^(id result, NSError *error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        // Dropped mid-request: keep the current language; connecting asks again.
        if (error && !strongSelf.isConnected) return;

        NSString *userDataLanguage = nil;
        if ([result isKindOfClass:[NSDictionary class]]) {
            id value = result[@"value"];
            if ([value isKindOfClass:[NSDictionary class]]) {
                id lang = value[@"language"];
                if ([lang isKindOfClass:[NSString class]]) userDataLanguage = lang;
            }
        }

        if (userDataLanguage.length > 0) {
            NSString *resolved = [HAStateLocalizer resolveLanguageWithOverride:nil
                                                                userDataLanguage:userDataLanguage
                                                                  configLanguage:nil
                                                               appChromeLanguage:[HAStrings activeLanguageCode]];
            [[HAStateLocalizer sharedLocalizer] refreshForLanguage:resolved connectionManager:strongSelf];
            [strongSelf subscribeToHAContentLanguageChanges];
            return;
        }

        // No per-user preference set — fall back to the server default.
        [strongSelf sendCommand:@{@"type": @"get_config"}
                      completion:^(id configResult, NSError *configError) {
            typeof(self) strongSelf2 = weakSelf;
            if (!strongSelf2) return;
            if (configError && !strongSelf2.isConnected) return;

            NSString *configLanguage = nil;
            if ([configResult isKindOfClass:[NSDictionary class]]) {
                id lang = configResult[@"language"];
                if ([lang isKindOfClass:[NSString class]]) configLanguage = lang;
            }

            NSString *resolved = [HAStateLocalizer resolveLanguageWithOverride:nil
                                                                userDataLanguage:nil
                                                                  configLanguage:configLanguage
                                                               appChromeLanguage:[HAStrings activeLanguageCode]];
            [[HAStateLocalizer sharedLocalizer] refreshForLanguage:resolved connectionManager:strongSelf2];
            [strongSelf2 subscribeToHAContentLanguageChanges];
        }];
    }];
}

/// Subscribes to `frontend/subscribe_user_data` (key "language") so a
/// profile-language change made in the HA UI refreshes HAStateLocalizer
/// without requiring a reconnect. The in-app override, if set, always wins.
- (void)subscribeToHAContentLanguageChanges {
    __weak typeof(self) weakSelf = self;
    [self subscribeWithCommand:@{@"type": @"frontend/subscribe_user_data", @"key": @"language"}
                        handler:^(NSDictionary *eventData) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        if ([HAStrings overrideLanguageCode].length > 0) return; // in-app override wins

        NSString *pushedLanguage = nil;
        id value = eventData[@"value"];
        if ([value isKindOfClass:[NSDictionary class]]) {
            id lang = value[@"language"];
            if ([lang isKindOfClass:[NSString class]]) pushedLanguage = lang;
        }
        if (pushedLanguage.length == 0) return;

        NSString *resolved = [HAStateLocalizer resolveLanguageWithOverride:nil
                                                            userDataLanguage:pushedLanguage
                                                              configLanguage:nil
                                                           appChromeLanguage:[HAStrings activeLanguageCode]];
        [[HAStateLocalizer sharedLocalizer] refreshForLanguage:resolved connectionManager:strongSelf];
    }];
}

#pragma mark - Current User

- (void)restoreCurrentUserForServerURL:(NSString *)serverURL {
    NSDictionary *userIds = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kCurrentUserIdsKey];
    self.currentUserId = serverURL ? userIds[serverURL] : nil;
    self.currentUserIsAdmin = NO;
    self.currentUserIsKnown = NO;
}

- (void)fetchCurrentUser {
    self.currentUserIsAdmin = NO;
    self.currentUserIsKnown = NO;
    __weak typeof(self) weakSelf = self;
    [self sendCommand:@{@"type": @"auth/current_user"} completion:^(id result, NSError *error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;

        NSString *userId = [result isKindOfClass:[NSDictionary class]] ? result[@"id"] : nil;
        if ([userId isKindOfClass:[NSString class]]) {
            strongSelf.currentUserId = userId;
            strongSelf.currentUserIsAdmin = [result[@"is_admin"] isEqual:@YES];
            strongSelf.currentUserIsKnown = YES;
            [strongSelf cacheCurrentUserId:userId];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:HAConnectionManagerDidReceiveCurrentUserNotification
                              object:strongSelf];
        } else {
            HALogW(@"conn", @"Current user unavailable: %@", error.localizedDescription);
        }

        // Home Assistant refuses this event to other users and logs an error
        // for each attempt. Without it, cameras still recover on their own
        // state changes after a restart.
        if (strongSelf.currentUserIsAdmin || !strongSelf.currentUserIsKnown) {
            [strongSelf subscribeToHomeAssistantStarted];
        }
    }];
}

- (void)cacheCurrentUserId:(NSString *)userId {
    NSString *serverURL = self.lastConnectedServerURL;
    if (!serverURL) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *userIds = [[defaults dictionaryForKey:kCurrentUserIdsKey] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    if ([userIds[serverURL] isEqual:userId]) return;
    userIds[serverURL] = userId;
    [defaults setObject:userIds forKey:kCurrentUserIdsKey];
}

/// homeassistant_started fires after all integrations are loaded, signalling
/// that camera entities are ready.
- (void)subscribeToHomeAssistantStarted {
    __weak typeof(self) weakSelf = self;
    [self subscribeToEventType:@"homeassistant_started" handler:^(NSDictionary *eventData) {
        HALogI(@"conn", @"Home Assistant started — all integrations loaded");
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAConnectionManagerHADidStartNotification
                          object:weakSelf];
    }];
}

#pragma mark - HAWebSocketClientDelegate

- (void)webSocketClientDidConnect:(HAWebSocketClient *)client {
    HALogI(@"conn", @"WebSocket connected, awaiting auth...");
}

- (void)webSocketClientDidAuthenticate:(HAWebSocketClient *)client {
    HALogI(@"conn", @"WebSocket authenticated");

    self.connected = YES;
    self.reconnectAttempt = 0;
    [self cancelReconnect]; // a successful connect means any pending backoff timer is now stale

    // Subscribe to state changes
    [client subscribeToStateChanges];

    // Subscribe to dashboard config changes (for auto-reload)
    [client subscribeToLovelaceUpdates];

    [self fetchCurrentUser];

    // Fetch available dashboards list
    [self fetchDashboardList];

    // Fetch Lovelace dashboard config for selected dashboard
    NSString *selectedDashboard = [[HAAuthManager sharedManager] selectedDashboardPath];
    [self fetchLovelaceConfig:selectedDashboard];

    // Fetch full state via REST to populate entity store
    [self fetchAllStates];

    // Fetch registries for area-based grouping
    self.registriesLoaded = NO;
    self.areasLoaded = NO;
    self.entitiesRegistryLoaded = NO;
    self.devicesLoaded = NO;
    self.floorsLoaded = NO;
    self.areaRegistryMessageId = [self.wsClient fetchAreaRegistry];
    self.entityRegistryMessageId = [self.wsClient fetchEntityRegistry];
    self.deviceRegistryMessageId = [self.wsClient fetchDeviceRegistry];

    // Fetch floor registry (optional — older HA versions may not support it)
    self.floorRegistryMessageId = [self.wsClient sendCommand:@{@"type": @"config/floor_registry/list"}];

    // Resolve the HA-content language and (re)fetch its entity-state
    // translations (docs/plans/i18n-plan.md §2.7). Independent of the
    // registry fetches above — a failure here only means states render
    // without HA-sourced translations, never a connect failure.
    [self refreshStateLocalizerLanguage];

    [self.delegate connectionManagerDidConnect:self];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerDidConnectNotification
                      object:self];
}

- (void)webSocketClient:(HAWebSocketClient *)client didReceiveMessage:(NSDictionary *)message {
    NSString *type = message[@"type"];

    // Handle result messages (responses to commands we sent)
    if ([type isEqualToString:@"result"]) {
        NSInteger msgId = [message[@"id"] integerValue];
        BOOL success = [message[@"success"] boolValue];

        // Check for pending completion handlers first
        void (^completion)(id, NSError *) = self.pendingCompletions[@(msgId)];
        if (completion) {
            [self.pendingCompletions removeObjectForKey:@(msgId)];
            if (success) {
                completion(message[@"result"], nil);
            } else {
                NSDictionary *errDict = message[@"error"];
                NSString *errMsg = [errDict isKindOfClass:[NSDictionary class]] ? errDict[@"message"] : @"Unknown error";
                NSError *err = [NSError errorWithDomain:@"HAConnectionManager" code:-2
                    userInfo:@{NSLocalizedDescriptionKey: errMsg ?: @"Unknown error"}];
                completion(nil, err);
            }
            return;
        }

        if (msgId == self.dashboardListMessageId && success) {
            // get_panels returns a dictionary of panels keyed by name
            NSDictionary *result = message[@"result"];
            if ([result isKindOfClass:[NSDictionary class]]) {
                NSMutableArray *dashboards = [NSMutableArray array];
                for (NSString *key in result) {
                    NSDictionary *panel = result[key];
                    if (![panel isKindOfClass:[NSDictionary class]]) continue;
                    NSString *component = panel[@"component_name"];
                    if (![component isEqualToString:@"lovelace"]) continue;

                    id rawTitle = panel[@"title"];
                    NSString *title = ([rawTitle isKindOfClass:[NSString class]] && [rawTitle length] > 0) ? rawTitle : key;
                    id rawUrlPath = panel[@"url_path"];
                    NSString *urlPath = ([rawUrlPath isKindOfClass:[NSString class]] && [rawUrlPath length] > 0) ? rawUrlPath : key;
                    [dashboards addObject:@{@"title": title, @"url_path": urlPath}];
                }
                // Sort by title for consistent ordering
                [dashboards sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    return [a[@"title"] caseInsensitiveCompare:b[@"title"]];
                }];
                self.availableDashboards = [dashboards copy];

                if ([self.delegate respondsToSelector:@selector(connectionManager:didReceiveDashboardList:)]) {
                    [self.delegate connectionManager:self didReceiveDashboardList:self.availableDashboards];
                }
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:HAConnectionManagerDidReceiveDashboardListNotification
                                  object:self
                                userInfo:@{@"dashboards": self.availableDashboards}];
            }
            self.dashboardListMessageId = 0;
        } else if (msgId == self.dashboardListMessageId && !success) {
            HALogE(@"conn", @"Dashboard list fetch failed: %@", message[@"error"]);
            self.dashboardListMessageId = 0;
        } else if (msgId == self.lovelaceMessageId && success) {
            NSDictionary *result = message[@"result"];
            if ([result isKindOfClass:[NSDictionary class]]) {
                // Log dashboard JSON structure summary
                NSArray *views = result[@"views"];
                NSUInteger viewCount = [views isKindOfClass:[NSArray class]] ? views.count : 0;
                NSUInteger totalCards = 0;
                for (NSDictionary *v in views) {
                    if (![v isKindOfClass:[NSDictionary class]]) continue;
                    NSArray *cards = v[@"cards"];
                    if ([cards isKindOfClass:[NSArray class]]) totalCards += cards.count;
                    NSArray *sections = v[@"sections"];
                    if ([sections isKindOfClass:[NSArray class]]) {
                        for (NSDictionary *s in sections) {
                            if (![s isKindOfClass:[NSDictionary class]]) continue;
                            NSArray *sc = s[@"cards"];
                            if ([sc isKindOfClass:[NSArray class]]) totalCards += sc.count;
                        }
                    }
                }
                BOOL hasStrategy = [result[@"strategy"] isKindOfClass:[NSDictionary class]];
                HALogI(@"conn", @"Lovelace config received: %lu views, %lu cards, strategy=%@",
                       (unsigned long)viewCount, (unsigned long)totalCards,
                       hasStrategy ? result[@"strategy"][@"type"] : @"none");

                // At DEBUG level, log the full pretty-printed JSON
                if ([HALog minLevel] <= HALogLevelDebug) {
                    NSData *prettyData = [NSJSONSerialization dataWithJSONObject:result
                                                                        options:NSJSONWritingPrettyPrinted
                                                                          error:nil];
                    if (prettyData) {
                        NSString *prettyJSON = [[NSString alloc] initWithData:prettyData encoding:NSUTF8StringEncoding];
                        HALogD(@"conn", @"Lovelace config JSON (%lu bytes):\n%@",
                               (unsigned long)prettyData.length, prettyJSON);
                    }
                }

                // Cache the raw Lovelace config to disk using the path we
                // requested, not the currently-selected path (which may have
                // changed if the user switched dashboards while the request
                // was in flight).
                NSString *dashPath = self.lovelaceRequestedPath;
                [[HADashboardConfigCache sharedCache] cacheConfig:result forDashboard:dashPath];

                // If the user switched to a different dashboard while this
                // response was in flight, discard it — the new dashboard's
                // fetch will deliver the correct config.
                NSString *currentPath = [[HAAuthManager sharedManager] selectedDashboardPath];
                BOOL pathsMatch = (dashPath == currentPath) || [dashPath isEqualToString:currentPath];
                if (!pathsMatch) {
                    HALogI(@"conn", @"Discarding stale Lovelace response for '%@' (now viewing '%@')",
                           dashPath ?: @"(default)", currentPath ?: @"(default)");
                    self.lovelaceMessageId = 0;
                    return;
                }

                // Check if this is a strategy-based dashboard
                NSDictionary *strategy = result[@"strategy"];
                if ([strategy isKindOfClass:[NSDictionary class]]) {
                    NSString *strategyType = strategy[@"type"];
                    HALogI(@"conn", @"Strategy dashboard detected: %@", strategyType);

                    // Store strategy config for re-resolution after states/registries load
                    self.pendingStrategyConfig = strategy;

                    NSDictionary *currentEntities = [self allEntities];
                    if (currentEntities.count == 0) {
                        // Entities not loaded yet — defer resolution until didReceiveAllStates
                        HALogD(@"conn", @"Deferring strategy resolution (0 entities loaded)");
                        self.lovelaceMessageId = 0;
                        return;
                    }

                    HALovelaceDashboard *resolved =
                        [HAStrategyResolver resolveDashboardWithStrategy:strategy
                                                               entities:currentEntities
                                                              areaNames:self.areaNames ?: @{}
                                                          entityAreaMap:self.entityAreaMap ?: @{}
                                                         deviceAreaMap:self.deviceAreaMap ?: @{}
                                                                 floors:self.floors
                                                         entityRegistry:self.entityRegistryEntries];
                    if (resolved) {
                        self.lovelaceDashboard = resolved;
                    } else {
                        HALogW(@"conn", @"Unknown strategy '%@', falling back to parser", strategyType);
                        self.lovelaceDashboard = [HALovelaceParser parseDashboardFromDictionary:result];
                    }
                } else {
                    self.lovelaceDashboard = [HALovelaceParser parseDashboardFromDictionary:result];
                }

                if ([self.delegate respondsToSelector:@selector(connectionManager:didReceiveLovelaceDashboard:)]) {
                    [self.delegate connectionManager:self didReceiveLovelaceDashboard:self.lovelaceDashboard];
                }
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:HAConnectionManagerDidReceiveLovelaceNotification
                                  object:self
                                userInfo:@{@"dashboard": self.lovelaceDashboard}];
            }
            self.lovelaceMessageId = 0;
        } else if (msgId == self.lovelaceMessageId && !success) {
            NSDictionary *error = message[@"error"];
            NSString *errorCode = [error isKindOfClass:[NSDictionary class]] ? error[@"code"] : nil;
            HALogE(@"conn", @"Lovelace config fetch failed: %@", error);
            self.lovelaceMessageId = 0;

            if ([errorCode isEqualToString:@"config_not_found"]) {
                // Server uses the auto-generated default overview (no custom Lovelace config).
                // Treat this as an implicit "original-states" strategy dashboard.
                HALogI(@"conn", @"No Lovelace config — using original-states strategy");
                NSDictionary *implicitStrategy = @{@"type": @"original-states"};
                self.pendingStrategyConfig = implicitStrategy;

                NSDictionary *currentEntities = [self allEntities];
                if (currentEntities.count == 0) {
                    HALogD(@"conn", @"Deferring strategy resolution (0 entities loaded)");
                    return;
                }

                HALovelaceDashboard *resolved =
                    [HAStrategyResolver resolveDashboardWithStrategy:implicitStrategy
                                                           entities:currentEntities
                                                          areaNames:self.areaNames ?: @{}
                                                      entityAreaMap:self.entityAreaMap ?: @{}
                                                     deviceAreaMap:self.deviceAreaMap ?: @{}
                                                             floors:self.floors
                                                     entityRegistry:self.entityRegistryEntries];
                if (resolved) {
                    self.lovelaceDashboard = resolved;
                    if ([self.delegate respondsToSelector:@selector(connectionManager:didReceiveLovelaceDashboard:)]) {
                        [self.delegate connectionManager:self didReceiveLovelaceDashboard:self.lovelaceDashboard];
                    }
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:HAConnectionManagerDidReceiveLovelaceNotification
                                      object:self
                                    userInfo:@{@"dashboard": self.lovelaceDashboard}];
                } else {
                    // Strategy resolver couldn't produce a dashboard yet — will retry after states/registries
                    HALogD(@"conn", @"Strategy resolution deferred until registries load");
                }
            } else {
                if ([self.delegate respondsToSelector:@selector(connectionManagerDidFailToLoadLovelaceDashboard:)]) {
                    [self.delegate connectionManagerDidFailToLoadLovelaceDashboard:self];
                }
            }
        } else if (msgId == self.areaRegistryMessageId) {
            self.areaRegistryMessageId = 0;
            if (success) {
                [self processAreaRegistry:message[@"result"]];
            }
            self.areasLoaded = YES;
            [self checkRegistriesComplete];
        } else if (msgId == self.deviceRegistryMessageId) {
            self.deviceRegistryMessageId = 0;
            if (success) {
                [self processDeviceRegistry:message[@"result"]];
            }
            self.devicesLoaded = YES;
            [self checkRegistriesComplete];
        } else if (msgId == self.entityRegistryMessageId) {
            self.entityRegistryMessageId = 0;
            if (success) {
                [self processEntityRegistry:message[@"result"]];
            }
            self.entitiesRegistryLoaded = YES;
            [self checkRegistriesComplete];
        } else if (msgId == self.floorRegistryMessageId) {
            self.floorRegistryMessageId = 0;
            if (success) {
                self.rawFloorRegistry = message[@"result"];
            } else {
                HALogW(@"conn", @"Floor registry fetch failed (may not be supported): %@", message[@"error"]);
            }
            self.floorsLoaded = YES;
            [self checkRegistriesComplete];
        }
        return;
    }

    if ([type isEqualToString:@"event"]) {
        NSDictionary *event = message[@"event"];
        NSString *eventType = event[@"event_type"];

        // Dispatch to registered event handlers by subscription ID
        NSInteger subId = [message[@"id"] integerValue];
        void (^handler)(NSDictionary *) = self.eventHandlers[@(subId)];
        if (handler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                // Arbitrary subscriptions receive the raw event object. A
                // mobile-app push payload has its own `data` member; unwrapping
                // it here would discard message and hass_confirm_id. Typed
                // subscribe_events callers unwrap their event data explicitly.
                handler(event);
            });
        }

        if ([eventType isEqualToString:@"state_changed"]) {
            NSDictionary *eventData = event[@"data"];
            NSDictionary *newState = eventData[@"new_state"];
            if (!newState || ![newState isKindOfClass:[NSDictionary class]]) return;

            NSString *entityId = newState[@"entity_id"];
            if (!entityId) return;

            HAEntity *entity;
            @synchronized(self.entityStore) {
                entity = self.entityStore[entityId];
                if (entity) {
                    [entity updateWithDictionary:newState];
                } else {
                    entity = [[HAEntity alloc] initWithDictionary:newState];
                    self.entityStore[entityId] = entity;
                }
            }

            // Notify entity state cache (debounced disk write)
            [[HAEntityStateCache sharedCache] entitiesDidUpdate:[self allEntities]];

            [self.delegate connectionManager:self didUpdateEntity:entity];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:HAConnectionManagerEntityDidUpdateNotification
                              object:self
                            userInfo:@{@"entity": entity}];
        } else if ([eventType isEqualToString:@"lovelace_updated"]) {
            if (![[HAAuthManager sharedManager] autoReloadDashboard]) return;

            NSDictionary *eventData = event[@"data"];
            NSString *updatedUrlPath = nil;
            id urlPathValue = eventData[@"url_path"];
            if ([urlPathValue isKindOfClass:[NSString class]]) {
                updatedUrlPath = urlPathValue;
            }

            NSString *selectedDashboard = [[HAAuthManager sharedManager] selectedDashboardPath];
            BOOL viewingDefault = (selectedDashboard == nil || selectedDashboard.length == 0);
            BOOL updatedIsDefault = (updatedUrlPath == nil);
            BOOL matchesSelected = (updatedUrlPath != nil && [updatedUrlPath isEqualToString:selectedDashboard]);

            if (matchesSelected || (viewingDefault && updatedIsDefault)) {
                HALogI(@"conn", @"Lovelace config updated for active dashboard, re-fetching");
                [self fetchLovelaceConfig:selectedDashboard];
            }
        }
    }
}

- (void)webSocketClient:(HAWebSocketClient *)client didDisconnectWithError:(NSError *)error {
    HALogW(@"conn", @"WebSocket disconnected: %@", error);

    self.connected = NO;
    // A late report from a client that was already replaced must not drop the
    // new client's requests.
    if (client == self.wsClient) [self dropRequestsAndSubscriptions];

    [self.delegate connectionManager:self didDisconnectWithError:error];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:HAConnectionManagerDidDisconnectNotification
                      object:self
                    userInfo:error ? @{@"error": error} : nil];

    [self scheduleReconnect];
}

@end
