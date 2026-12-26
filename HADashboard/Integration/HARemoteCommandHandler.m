#import "HARemoteCommandHandler.h"
#import <UIKit/UIKit.h>
#import "HAConnectionManager.h"
#import "HADeviceRegistration.h"
#import "HAAuthManager.h"
#import "HAProximityWakeController.h"
#import "HANotificationPresenter.h"
#import "HATheme.h"
#import "HALog.h"

/// We reuse the existing navigate notification for view switching.
extern NSString *const HAActionNavigateNotification;

NSString *const HARemoteCommandNotification = @"HARemoteCommandNotification";
NSString *const HARemoteCommandReloadNotification = @"HARemoteCommandReloadNotification";

/// Home Assistant refuses the push channel until it has loaded mobile_app, which
/// is after it accepts connections. Retry after 5, 10, 20, 40, then every 60 s.
static const NSTimeInterval kFirstRetryDelay = 5.0;
static const NSTimeInterval kMaxRetryDelay = 60.0;
static const NSUInteger kMaxRetries = 12;

@interface HARemoteCommandHandler ()
@property (nonatomic, assign) NSInteger subscriptionId;
@property (nonatomic, strong) NSTimer *retryTimer;
@property (nonatomic, assign) NSUInteger retryCount;
@property (nonatomic, assign) CGFloat savedBrightness; // Stored before screen_off for restore
@end

@implementation HARemoteCommandHandler

- (void)dealloc {
    [self stopListening];
}

#pragma mark - Start / Stop

- (void)startListening {
    if (self.subscriptionId > 0) return; // Already listening

    NSString *webhookId = [HADeviceRegistration sharedManager].webhookId;
    if (!webhookId) {
        HALogW(@"cmd", @"Cannot subscribe — no webhook_id (not registered)");
        return;
    }

    // Use the HA mobile_app local push notification channel.
    // This sends notifications as direct WebSocket messages — no APNs required.
    // HA checks for this channel FIRST when notify.mobile_app_<device> is called.
    HAConnectionManager *cm = [HAConnectionManager sharedManager];
    NSDictionary *command = @{
        @"type": @"mobile_app/push_notification_channel",
        @"webhook_id": webhookId,
        @"support_confirm": @YES,
    };
    __weak typeof(self) weakSelf = self;
    __block NSInteger requestedSubscriptionId = 0;
    requestedSubscriptionId = [cm subscribeWithCommand:command
                                               handler:^(NSDictionary *eventData) {
        [weakSelf handleNotificationEvent:eventData];
    } completion:^(BOOL success, NSError *error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (!success) {
            HALogE(@"cmd", @"Home Assistant rejected the local push channel: %@",
                   error.localizedDescription ?: @"Unknown error");
            if (strongSelf.subscriptionId == requestedSubscriptionId) {
                strongSelf.subscriptionId = 0;
                [strongSelf scheduleRetry];
            }
            return;
        }
        strongSelf.retryCount = 0;
        HALogI(@"cmd", @"Push notification channel accepted (id=%ld, webhook credential redacted)",
               (long)requestedSubscriptionId);
    }];
    self.subscriptionId = requestedSubscriptionId;

    if (self.subscriptionId == 0) {
        HALogE(@"cmd", @"Failed to open push channel (not connected)");
    }
}

- (void)scheduleRetry {
    if (self.retryCount >= kMaxRetries) return;
    NSTimeInterval delay = MIN(kFirstRetryDelay * pow(2.0, self.retryCount), kMaxRetryDelay);
    self.retryCount++;
    [self.retryTimer invalidate];
    // The timer must not retain self: dealloc stops listening.
    __weak typeof(self) weakSelf = self;
    dispatch_block_t retry = ^{ [weakSelf startListening]; };
    self.retryTimer = [NSTimer scheduledTimerWithTimeInterval:delay
                                                       target:[NSBlockOperation blockOperationWithBlock:retry]
                                                     selector:@selector(main)
                                                     userInfo:nil
                                                      repeats:NO];
}

- (void)cancelRetry {
    [self.retryTimer invalidate];
    self.retryTimer = nil;
    self.retryCount = 0;
}

- (void)stopListening {
    [self cancelRetry];
    if (self.subscriptionId > 0) {
        [[HAConnectionManager sharedManager] unsubscribeFromEventWithId:self.subscriptionId];
        self.subscriptionId = 0;
    }
}

- (void)forgetSubscription {
    [self cancelRetry];
    self.subscriptionId = 0;
}

#pragma mark - Event Processing

- (void)handleNotificationEvent:(NSDictionary *)eventData {
    // Confirm receipt so HA doesn't tear down the channel or fall back to push.
    [self confirmNotification:eventData];

    // HA notification payloads can contain commands in the "message" field
    // with "command_" prefix (Companion app convention), or in a
    // "homeassistant" dict with a "command" key.
    NSString *message = eventData[@"message"];
    NSDictionary *data = eventData[@"data"];
    if (![data isKindOfClass:[NSDictionary class]]) data = eventData;

    // Check for Companion-style "command_" messages
    if ([message isKindOfClass:[NSString class]] && [message hasPrefix:@"command_"]) {
        [self dispatchCommand:message data:data];
        return;
    }

    // Check for "homeassistant" dict style
    NSDictionary *haDict = eventData[@"homeassistant"];
    if (!haDict) haDict = data[@"homeassistant"];
    if ([haDict isKindOfClass:[NSDictionary class]]) {
        NSString *command = haDict[@"command"];
        if ([command isKindOfClass:[NSString class]]) {
            [self dispatchCommand:command data:haDict];
            return;
        }
    }

    // Check for direct command field (our custom extension)
    NSString *command = data[@"command"];
    if ([command isKindOfClass:[NSString class]]) {
        [self dispatchCommand:command data:data];
        return;
    }

    // Not a command — display as an in-app notification banner
    if ([message isKindOfClass:[NSString class]] && message.length > 0) {
        HALogI(@"cmd", @"Display notification: %@", message);
        [[NSNotificationCenter defaultCenter] postNotificationName:HADisplayNotificationReceivedNotification
                                                            object:self
                                                          userInfo:eventData];
    }
}

- (void)confirmNotification:(NSDictionary *)eventData {
    NSString *confirmId = eventData[@"hass_confirm_id"];
    if (![confirmId isKindOfClass:[NSString class]]) return;

    NSString *webhookId = [HADeviceRegistration sharedManager].webhookId;
    if (!webhookId) return;

    [[HAConnectionManager sharedManager] sendCommand:@{
        @"type": @"mobile_app/push_notification_confirm",
        @"webhook_id": webhookId,
        @"confirm_id": confirmId,
    } completion:nil];
    HALogD(@"cmd", @"Confirmed notification: %@", confirmId);
}

- (void)dispatchCommand:(NSString *)command data:(NSDictionary *)data {
    HALogI(@"cmd", @"Dispatching command: %@", command);

    if ([command isEqualToString:@"command_screen_brightness_level"]) {
        [self handleSetBrightness:data companionStyle:YES];
    } else if ([command isEqualToString:@"set_brightness"]) {
        [self handleSetBrightness:data companionStyle:NO];
    } else if ([command isEqualToString:@"command_screen_on"]) {
        [self handleScreenOn];
    } else if ([command isEqualToString:@"command_screen_off"]) {
        [self handleScreenOff];
    } else if ([command isEqualToString:@"switch_dashboard"]) {
        [self handleSwitchDashboard:data];
    } else if ([command isEqualToString:@"switch_view"] ||
               [command isEqualToString:@"command_navigate"]) {
        [self handleSwitchView:data];
    } else if ([command isEqualToString:@"set_theme"]) {
        [self handleSetTheme:data];
    } else if ([command isEqualToString:@"set_gradient"]) {
        [self handleSetGradient:data];
    } else if ([command isEqualToString:@"set_kiosk_mode"]) {
        [self handleSetKioskMode:data];
    } else if ([command isEqualToString:@"reload"]) {
        [self handleReload];
    } else {
        HALogW(@"cmd", @"Unknown command: %@", command);
    }

    // Post generic notification for extensibility
    [[NSNotificationCenter defaultCenter] postNotificationName:HARemoteCommandNotification
                                                        object:self
                                                      userInfo:@{@"command": command, @"data": data ?: @{}}];
}

#pragma mark - Command Handlers

- (void)handleSetBrightness:(NSDictionary *)data companionStyle:(BOOL)companionStyle {
    // Home Assistant's standard command uses data.command on a 0-255 scale.
    // The app's custom set_brightness route keeps explicit percentage `level`
    // and 0-255 `brightness` variants for existing automations.
    NSNumber *level = companionStyle ? data[@"command"] : data[@"level"];
    BOOL usesByteScale = companionStyle;
    if (!level && !companionStyle) {
        level = data[@"brightness"];
        usesByteScale = level != nil;
    }
    if (![level isKindOfClass:[NSNumber class]]) return;

    CGFloat value = [level floatValue];
    if (usesByteScale) value /= 255.0;
    else if (value > 1.0) value /= 100.0;
    value = fminf(fmaxf(value, 0.0f), 1.0f);

    if ([self usesProximityWake]) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAProximityWakeSetBrightnessNotification
                          object:self
                        userInfo:@{@"brightness": @(value)}];
        HALogI(@"cmd", @"Set wake-on-touch brightness to %.0f%%", value * 100);
        return;
    }

    [UIScreen mainScreen].brightness = value;
    HALogI(@"cmd", @"Set brightness to %.0f%%", value * 100);
}

- (void)handleScreenOn {
    if ([self usesProximityWake]) {
        // This is deliberately the same signal as a physical touch. It lets
        // HAProximityWakeController restore its own saved brightness, remove
        // the black overlay, and restart the full idle interval.
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAWindowUserDidInteractNotification object:self];
        HALogI(@"cmd", @"Wake-on-touch screen on requested");
        return;
    }

    CGFloat restore = self.savedBrightness > 0 ? self.savedBrightness : 0.5;
    [UIScreen mainScreen].brightness = restore;
    HALogI(@"cmd", @"Screen on (brightness %.0f%%)", restore * 100);
}

- (void)handleScreenOff {
    if ([self usesProximityWake]) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:HAProximityWakeSleepNotification object:self];
        HALogI(@"cmd", @"Wake-on-touch screen off requested");
        return;
    }

    CGFloat current = [UIScreen mainScreen].brightness;
    if (current > 0) self.savedBrightness = current;
    [UIScreen mainScreen].brightness = 0.0;
    HALogI(@"cmd", @"Screen off (saved brightness %.0f%%)", self.savedBrightness * 100);
}

- (BOOL)usesProximityWake {
    HAAuthManager *auth = [HAAuthManager sharedManager];
    return auth.isKioskMode && auth.proximityWakeEnabled;
}

- (void)handleSwitchDashboard:(NSDictionary *)data {
    NSString *dashboard = data[@"dashboard"];
    if (![dashboard isKindOfClass:[NSString class]]) return;

    HAAuthManager *auth = [HAAuthManager sharedManager];
    [auth saveSelectedDashboardPath:dashboard];
    [[HAConnectionManager sharedManager] fetchLovelaceConfig:dashboard];
    HALogI(@"cmd", @"Switched to dashboard: %@", dashboard);
}

- (void)handleSwitchView:(NSDictionary *)data {
    NSString *path = data[@"path"];
    if (!path) path = data[@"view"];
    if (!path) {
        NSNumber *index = data[@"index"];
        if ([index isKindOfClass:[NSNumber class]]) {
            path = [index stringValue];
        }
    }
    if (![path isKindOfClass:[NSString class]]) return;

    // Reuse the existing navigate notification — HADashboardViewController already handles it
    [[NSNotificationCenter defaultCenter] postNotificationName:HAActionNavigateNotification
                                                        object:nil
                                                      userInfo:@{@"path": path}];
    HALogI(@"cmd", @"Switch view to: %@", path);
}

- (void)handleSetTheme:(NSDictionary *)data {
    NSString *mode = data[@"mode"];
    if (![mode isKindOfClass:[NSString class]]) return;

    if ([mode caseInsensitiveCompare:@"dark"] == NSOrderedSame) {
        [HATheme setCurrentMode:HAThemeModeDark];
    } else if ([mode caseInsensitiveCompare:@"light"] == NSOrderedSame) {
        [HATheme setCurrentMode:HAThemeModeLight];
    } else {
        [HATheme setCurrentMode:HAThemeModeAuto];
    }
    HALogI(@"cmd", @"Set theme mode: %@", mode);
}

- (void)handleSetGradient:(NSDictionary *)data {
    NSString *preset = data[@"preset"];
    if ([preset isKindOfClass:[NSString class]]) {
        // Map preset name to enum
        NSDictionary *presetMap = @{
            @"purple_dream": @(HAGradientPresetPurpleDream),
            @"ocean_blue":   @(HAGradientPresetOceanBlue),
            @"sunset":       @(HAGradientPresetSunset),
            @"forest":       @(HAGradientPresetForest),
            @"midnight":     @(HAGradientPresetMidnight),
        };
        NSNumber *value = presetMap[[preset lowercaseString]];
        if (value) {
            [HATheme setGradientEnabled:YES];
            [HATheme setGradientPreset:[value integerValue]];
            HALogI(@"cmd", @"Set gradient preset: %@", preset);
            return;
        }
    }

    // Custom hex colors
    NSString *hex1 = data[@"color1"];
    NSString *hex2 = data[@"color2"];
    if ([hex1 isKindOfClass:[NSString class]] && [hex2 isKindOfClass:[NSString class]]) {
        [HATheme setGradientEnabled:YES];
        [HATheme setGradientPreset:HAGradientPresetCustom];
        [HATheme setCustomGradientHex1:hex1 hex2:hex2];
        HALogI(@"cmd", @"Set custom gradient: %@ → %@", hex1, hex2);
        return;
    }

    // Disable gradient
    NSNumber *enabled = data[@"enabled"];
    if ([enabled isKindOfClass:[NSNumber class]] && ![enabled boolValue]) {
        [HATheme setGradientEnabled:NO];
        HALogI(@"cmd", @"Disabled gradient");
    }
}

- (void)handleSetKioskMode:(NSDictionary *)data {
    NSNumber *enabled = data[@"enabled"];
    if (![enabled isKindOfClass:[NSNumber class]]) return;

    [[HAAuthManager sharedManager] setKioskMode:[enabled boolValue]];
    HALogI(@"cmd", @"Kiosk mode: %@", [enabled boolValue] ? @"ON" : @"OFF");
}

- (void)handleReload {
    // Post notification so HADeviceIntegrationManager can coordinate stop→disconnect→reconnect→start
    [[NSNotificationCenter defaultCenter] postNotificationName:HARemoteCommandReloadNotification object:nil];
    HALogI(@"cmd", @"Reload requested");
}

@end
