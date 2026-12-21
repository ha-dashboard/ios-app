#import <Foundation/Foundation.h>

extern NSString *const HAAuthManagerDidUpdateNotification;

typedef NS_ENUM(NSInteger, HAAuthMode) {
    HAAuthModeToken = 0,   // Long-lived access token
    HAAuthModeOAuth = 1    // Username/password login (OAuth flow)
};

@interface HAAuthManager : NSObject

+ (instancetype)sharedManager;

@property (nonatomic, copy, readonly) NSString *serverURL;
@property (nonatomic, copy, readonly) NSString *accessToken;
@property (nonatomic, readonly, getter=isConfigured) BOOL configured;

@property (nonatomic, assign, readonly) HAAuthMode authMode;
@property (nonatomic, copy, readonly) NSString *refreshToken;
@property (nonatomic, copy, readonly) NSDate *tokenExpiresAt;

/// Non-secret generation that changes whenever the configured server/account
/// credentials are replaced or cleared. Access-token refreshes keep it stable.
@property (nonatomic, readonly) NSUInteger authenticationRevision;

/// Selected dashboard URL path (nil = default dashboard)
@property (nonatomic, copy, readonly) NSString *selectedDashboardPath;

/// Kiosk mode: hides nav bar, disables screen sleep
@property (nonatomic, readonly, getter=isKioskMode) BOOL kioskMode;

/// Wake on touch after idle: dims screen after proximityWakeDimDelay seconds of
/// inactivity, wakes on touch.
/// Only active when kiosk mode is also enabled.
@property (nonatomic, readonly) BOOL proximityWakeEnabled;

/// Seconds of inactivity before Wake on Touch dims the screen (default: 60).
@property (nonatomic, readonly) NSTimeInterval proximityWakeDimDelay;

/// Screen brightness while dimmed, 0.0–1.0 (default: 0). 0 also covers the
/// dashboard in black; higher levels keep it readable.
@property (nonatomic, readonly) double proximityWakeDimLevel;

/// Demo mode: uses bundled demo data instead of connecting to a real server
@property (nonatomic, readonly, getter=isDemoMode) BOOL demoMode;

/// Auto-reload dashboard when its Lovelace config changes on the server (default: YES)
@property (nonatomic, readonly) BOOL autoReloadDashboard;

/// Swipe left or right on the dashboard to change view (default: YES)
@property (nonatomic, readonly) BOOL swipeBetweenViews;

/// Camera streams are muted by default in grid and fullscreen (default: YES)
@property (nonatomic, readonly) BOOL cameraGlobalMute;

/// Save long-lived access token (existing flow)
- (void)saveServerURL:(NSString *)url token:(NSString *)token;

/// Save OAuth credentials from login flow
- (void)saveOAuthCredentials:(NSString *)serverURL
                 accessToken:(NSString *)accessToken
                refreshToken:(NSString *)refreshToken
                   expiresIn:(NSTimeInterval)expiresIn;

/// Update just the access token after a refresh
- (void)updateAccessToken:(NSString *)accessToken expiresIn:(NSTimeInterval)expiresIn;

/// YES if access token expires within 5 minutes
- (BOOL)needsTokenRefresh;

/// Refresh the access token using the stored refresh token.
/// Only works in HAAuthModeOAuth. Calls completion on main queue.
- (void)refreshAccessTokenWithCompletion:(void (^)(BOOL success, NSError *error))completion;

/// Handle an authentication failure by attempting a token refresh if in OAuth mode.
/// On success, returns the new access token. On failure (or non-OAuth mode), returns an error.
/// Callers should update their local token copy and retry their operation on success.
- (void)handleAuthFailureWithCompletion:(void (^)(NSString *newToken, NSError *error))completion;

- (void)saveSelectedDashboardPath:(NSString *)urlPath;

/// Persists the last-selected Lovelace view for a given dashboard, so each
/// dashboard remembers its own view across app restarts/reboots.
///
/// `dashboardPath` is the dashboard's url_path (nil for the default
/// dashboard). `viewInfo` should be @{@"path": viewPath} when the view has
/// a stable path, or @{@"index": @(index)} as a fallback when it doesn't.
/// Pass nil for `viewInfo` to clear the stored selection for that dashboard.
- (void)saveLastSelectedView:(NSDictionary<NSString *, id> *)viewInfo forDashboardPath:(NSString *)dashboardPath;

/// Returns the last-saved view info for a given dashboard path (see
/// -saveLastSelectedView:forDashboardPath:), or nil if nothing is stored.
- (NSDictionary<NSString *, id> *)lastSelectedViewForDashboardPath:(NSString *)dashboardPath;

/// Home Assistant user ID of the signed-in account, kept so per-user views are
/// right from a cached launch. nil until the server has reported it.
@property (nonatomic, readonly) NSString *currentUserId;
- (void)saveCurrentUserId:(NSString *)userId;

- (void)setKioskMode:(BOOL)enabled;
- (void)setProximityWakeEnabled:(BOOL)enabled;
/// These two are read when the screen next dims, so unlike the toggles they do
/// not post HAAuthManagerDidUpdateNotification.
- (void)setProximityWakeDimDelay:(NSTimeInterval)delay;
- (void)setProximityWakeDimLevel:(double)level;
- (void)setDemoMode:(BOOL)enabled;
- (void)setAutoReloadDashboard:(BOOL)enabled;
- (void)setSwipeBetweenViews:(BOOL)enabled;
- (void)setCameraGlobalMute:(BOOL)muted;
- (void)clearCredentials;

/// Returns full base URL for REST API, e.g. http://192.168.1.100:8123/api
- (NSURL *)restBaseURL;

/// Returns WebSocket URL, e.g. ws://192.168.1.100:8123/api/websocket
- (NSURL *)webSocketURL;

/// Strips trailing slashes from a URL string.
+ (NSString *)normalizedURL:(NSString *)url;

@end
