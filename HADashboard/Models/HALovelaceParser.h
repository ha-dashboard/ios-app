#import <Foundation/Foundation.h>

@class HADashboardConfig;

/// NSUserDefaults key for the Settings → Display "Show Unsupported Cards" toggle.
/// The key being absent (never touched by the user) is treated as YES — see
/// +[HALovelaceParser showUnsupportedCardsEnabled].
extern NSString *const HAShowUnsupportedCardsDefaultsKey;

/// Posted whenever the "Show Unsupported Cards" setting changes, so a visible
/// dashboard can rebuild immediately (new/removed placeholder items) without
/// requiring a relaunch. `object` is nil; no userInfo.
extern NSString *const HAShowUnsupportedCardsDidChangeNotification;

/// Sentinel Lovelace card "type" stamped on synthesized placeholder items for an
/// unsupported/unrecognized card, so HAEntityCellFactory can route them to
/// HAUnsupportedCardCell. Never appears in a real Lovelace config.
extern NSString *const HAUnsupportedCardType;

/// customProperties key on an unsupported-card placeholder item: the original,
/// unmodified Lovelace "type" string (e.g. "custom:bubble-card").
extern NSString *const HAUnsupportedCardTypeKey;

/// Represents a single Lovelace view (tab) in a HA dashboard
@interface HALovelaceView : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *icon;
@property (nonatomic, strong) NSArray<NSDictionary *> *rawCards;
/// HA 2024+ sections: array of @{@"title": NSString, @"icon": NSString, @"cards": NSArray, @"column_span": NSNumber (>= 1)}
/// nil for classic (non-sections) views.
@property (nonatomic, strong) NSArray<NSDictionary *> *rawSections;
/// Maximum columns for sections layout (from HA view config "max_columns"). 0 = use default (4).
@property (nonatomic, assign) NSInteger maxColumns;
/// View layout type: "masonry" (default classic), "panel", "sidebar", or "sections".
@property (nonatomic, copy) NSString *viewType;
/// View-level badges (the view config's "badges" array), normalized by
/// +[HALovelaceParser normalizedViewBadgeConfigs:]. nil when the view has none.
@property (nonatomic, copy) NSArray<NSDictionary *> *rawBadges;
/// HA "subview": reached by navigation only, never listed as a tab.
@property (nonatomic, assign, getter=isSubview) BOOL subview;
/// The view config's "visible" option: an NSNumber, an array of
/// @{@"user": id} dictionaries, or nil. Like HA, it only decides whether the
/// view is listed as a tab; the view can still be opened by navigation.
@property (nonatomic, strong) id visible;

/// Whether HA would list this view as a tab for the user. A nil userId means
/// the user is not known yet, in which case a per-user list does not hide it.
- (BOOL)isListedForUserId:(NSString *)userId;
@end


/// Parsed result of a full Lovelace dashboard configuration
@interface HALovelaceDashboard : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSArray<HALovelaceView *> *views;

- (instancetype)initWithDictionary:(NSDictionary *)dict;

/// Get a view by index
- (HALovelaceView *)viewAtIndex:(NSUInteger)index;

/// Indexes into `views` of the views listed as tabs for the user.
- (NSIndexSet *)listedViewIndexesForUserId:(NSString *)userId;

/// The listed view after (forward) or before `index`, or NSNotFound at either
/// end. `index` itself does not have to be listed, e.g. on a subview.
- (NSUInteger)listedViewIndexFromIndex:(NSUInteger)index forward:(BOOL)forward userId:(NSString *)userId;
@end


/// Parses Lovelace config JSON into our native HADashboardConfig format
@interface HALovelaceParser : NSObject

/// Parse the full Lovelace config response from HA WebSocket API
+ (HALovelaceDashboard *)parseDashboardFromDictionary:(NSDictionary *)dict;

/// Convert a single Lovelace view into our native HADashboardConfig
/// @param view The Lovelace view to convert
/// @param columns Number of grid columns
+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view columns:(NSInteger)columns;

/// Convert a single Lovelace view with registry data for resolving dynamic card names
/// (e.g. tile cards with "name": {"type": "area"} or "name": {"type": "device"}).
/// Pass empty dicts when registry data is unavailable.
/// Equivalent to calling the floor-aware variant below with an empty floorNamesByAreaId.
+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view
                                       columns:(NSInteger)columns
                                 entityAreaMap:(NSDictionary<NSString *, NSString *> *)entityAreaMap
                                     areaNames:(NSDictionary<NSString *, NSString *> *)areaNames
                               entityDeviceMap:(NSDictionary<NSString *, NSString *> *)entityDeviceMap
                                   deviceNames:(NSDictionary<NSString *, NSString *> *)deviceNames;

/// Convert a single Lovelace view with full registry data for resolving dynamic
/// card/row names: tile cards, entities-card rows, and any other path that reads
/// a "name" expressed as {"type": "area"|"device"|"floor"|"text"} or an array of
/// such items (see HAEntityNameResolver). Pass empty dicts when registry data is
/// unavailable. Equivalent to calling the entity-registry-aware variant below
/// with an empty entityRegistryNames.
+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view
                                       columns:(NSInteger)columns
                                 entityAreaMap:(NSDictionary<NSString *, NSString *> *)entityAreaMap
                                     areaNames:(NSDictionary<NSString *, NSString *> *)areaNames
                               entityDeviceMap:(NSDictionary<NSString *, NSString *> *)entityDeviceMap
                                   deviceNames:(NSDictionary<NSString *, NSString *> *)deviceNames
                            floorNamesByAreaId:(NSDictionary<NSString *, NSString *> *)floorNamesByAreaId;

/// Convert a single Lovelace view with the full registry data
/// HAEntityNameResolver can use, including entityRegistryNames (entity_id ->
/// the entity's own registry name, before device-prefix stripping) — needed
/// to resolve an explicit {"type": "entity"} item inside a multi-item name
/// array, e.g. "name": [{"type": "area"}, {"type": "entity"}]. Pass empty
/// dicts when registry data is unavailable.
+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view
                                       columns:(NSInteger)columns
                                 entityAreaMap:(NSDictionary<NSString *, NSString *> *)entityAreaMap
                                     areaNames:(NSDictionary<NSString *, NSString *> *)areaNames
                               entityDeviceMap:(NSDictionary<NSString *, NSString *> *)entityDeviceMap
                                   deviceNames:(NSDictionary<NSString *, NSString *> *)deviceNames
                            floorNamesByAreaId:(NSDictionary<NSString *, NSString *> *)floorNamesByAreaId
                           entityRegistryNames:(NSDictionary<NSString *, NSString *> *)entityRegistryNames;

/// Normalize a Lovelace view's "badges" array the way HA's ensureBadgeConfig()
/// and the entity/state-label badge classes do, returning only badges this app
/// renders (entity badges), each a dictionary with "type" = "entity", a
/// non-empty "entity", and explicit show_name/show_state/show_icon NSNumbers:
/// - a plain entity-id string becomes an entity badge with show_name YES;
/// - a dictionary without "type" becomes an entity badge (show_name default NO);
/// - "state-label" keeps only entity/color/show_name (default YES)/visibility;
/// - "entity" applies HA's defaults and migrates the deprecated display_type.
/// Unknown types (custom:*, entity-filter, shortcut, energy totals) and
/// malformed entries are skipped.
+ (NSArray<NSDictionary *> *)normalizedViewBadgeConfigs:(NSArray *)rawBadges;

/// Normalize a heading card's badges the way hui-heading-card and
/// hui-entity-heading-badge do: the legacy "entities" list is appended to
/// "badges" (migrateHeadingCardConfig); entries without a type, or of type
/// "entity", become entity badges with explicit show_state/show_icon
/// NSNumbers (default YES) and tap_action/hold_action/double_tap_action
/// defaulting to {"action": "none"}; a plain entity-id string is accepted as
/// an entity badge. Button badges, other types and entries without an entity
/// are skipped. Returns an empty array when the card has none.
+ (NSArray<NSDictionary *> *)normalizedHeadingBadgeConfigs:(NSDictionary *)headingCard;

/// Keys the parser stores a heading card's extras under, on the heading's
/// item customProperties (standalone heading items and grid items carrying an
/// embedded headingIcon heading) or on its section's customProperties (the
/// heading that becomes a sections-view section header):
/// HAHeadingBadgesKey → normalized badge configs (non-empty array);
/// HAHeadingTapActionKey → the heading's own tap_action, when actionable.
extern NSString *const HAHeadingBadgesKey;
extern NSString *const HAHeadingTapActionKey;

/// The grid options HA's own card element reports for this card config in a
/// sections view (its getGridOptions()), with keys "columns", "rows",
/// "min_columns", "max_columns", "min_rows" and "max_rows" (NSNumber, or the
/// strings "full" / "auto" for columns / rows). Only keys HA defines are
/// present; an empty dictionary means HA's card has no getGridOptions() and
/// therefore no minimum or maximum size (e.g. markdown, gauge, glance, stacks).
+ (NSDictionary<NSString *, id> *)haGridOptionsForCard:(NSDictionary *)card;

/// A card's own sizing config the way HA's hui-card getConfigGridOptions()
/// reads it: "grid_options" when present, otherwise the legacy
/// "layout_options" migrated to grid options (grid_columns, grid_min_columns
/// and grid_max_columns ×3 from HA's former 4-column grid; rows unchanged).
/// Empty when the card has neither.
+ (NSDictionary<NSString *, id> *)configGridOptionsForCard:(NSDictionary *)card;

/// Extract all entity IDs from a Lovelace card dictionary (recursively handles stacks)
+ (NSArray<NSDictionary *> *)extractEntitiesFromCard:(NSDictionary *)card;

/// Whether unsupported/unrecognized cards should produce a visible placeholder
/// item (YES, default) or be skipped silently like before this feature existed
/// (NO). Backed by HAShowUnsupportedCardsDefaultsKey; defaults to YES when the
/// user has never changed the Settings → Display toggle.
+ (BOOL)showUnsupportedCardsEnabled;

/// Whether `cardType` (a raw Lovelace "type" string, e.g. "custom:mini-graph-card")
/// is a `custom:*` card this parser natively understands or partially maps —
/// camera cards, mini-graph, badge/mushroom-chips, clock-weather, etc. Returns
/// NO for every other `custom:*` type, including one with an "entity"/"entities"
/// key that falls through to generic entity rendering (e.g. mushroom-entity-card,
/// any bubble-card type) — those get the fallback-card-type badge.
/// Returns NO for a non-"custom:" type (built-in HA cards are never "unsupported").
+ (BOOL)isNativelySupportedCustomCardType:(NSString *)cardType;

@end
