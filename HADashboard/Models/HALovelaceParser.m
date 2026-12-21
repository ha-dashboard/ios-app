#import "HALovelaceParser.h"
#import "HAStrings.h"
#import "HADashboardConfig.h"
#import "HASafeDict.h"
#import "HAEntityNameResolver.h"
#import "HALog.h"
#import "HAAction.h"

NSString *const HAShowUnsupportedCardsDefaultsKey = @"HAShowUnsupportedCardsEnabled";
NSString *const HAShowUnsupportedCardsDidChangeNotification = @"HAShowUnsupportedCardsDidChangeNotification";
NSString *const HAUnsupportedCardType = @"__unsupported__";
NSString *const HAUnsupportedCardTypeKey = @"unsupportedCardType";
NSString *const HAHeadingBadgesKey = @"headingBadges";
NSString *const HAHeadingTapActionKey = @"headingTapAction";

#pragma mark - Sections grid helpers

/// Card-grid columns per view column in a sections-view section
/// (hui-grid-section --base-column-count): a section with column_span N has a
/// 12 × N column grid. HA spans a card over min(columns, grid width), so
/// anything wider — e.g. "columns: 33" — fills the section.
static const NSInteger kHASectionGridColumns = 12;

/// HA's legacy layout_options used a 4-column section grid; migrateLayoutToGridOptions
/// multiplies its column values by GRID_COLUMN_MULTIPLIER (3).
static const NSInteger kHALayoutOptionsColumnMultiplier = 3;

/// A grid_options number (NSNumber, or a numeric string from a hand-edited
/// config); 0 for "full", "auto" and anything malformed.
static NSInteger HAGridIntegerValue(id value) {
    if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) {
        return [value integerValue];
    }
    return 0;
}

/// HA conditionalClamp(): clamp only against the bounds that are defined.
static NSInteger HAGridConditionalClamp(NSInteger value, id min, id max) {
    if ([min isKindOfClass:[NSNumber class]]) value = MAX(value, [min integerValue]);
    if ([max isKindOfClass:[NSNumber class]]) value = MIN(value, [max integerValue]);
    return value;
}

/// HA computeCardFeatureRows(): features below the card, two per row when the
/// first one sits inline.
static NSInteger HACardFeatureRows(NSUInteger featureCount, NSString *position) {
    if (![position isEqualToString:@"inline"]) return (NSInteger)featureCount;
    NSInteger below = featureCount > 0 ? (NSInteger)featureCount - 1 : 0;
    NSInteger columns = MAX(MIN(below, 2), 1);
    return (below + columns - 1) / columns;
}

#pragma mark - HALovelaceView

@implementation HALovelaceView

// Mirrors hui-root's tab filter: subviews and `visible: false` are hidden, and
// a list hides the view from every user it does not name.
- (BOOL)isListedForUserId:(NSString *)userId {
    if (self.isSubview) return NO;
    if ([self.visible isKindOfClass:[NSNumber class]]) return [self.visible boolValue];
    if ([self.visible isKindOfClass:[NSArray class]] && userId.length > 0) {
        for (id entry in (NSArray *)self.visible) {
            if ([entry isKindOfClass:[NSDictionary class]] && [entry[@"user"] isEqual:userId]) return YES;
        }
        return NO;
    }
    return YES;
}

@end


#pragma mark - HALovelaceDashboard

@implementation HALovelaceDashboard

- (instancetype)initWithDictionary:(NSDictionary *)dict {
    self = [super init];
    if (self) {
        _title = HASafeDictString(dict, @"title", @"Home");

        NSArray *viewDicts = HASafeDictArrayOrNil(dict, @"views");
        if (viewDicts) {
            NSMutableArray *views = [NSMutableArray arrayWithCapacity:viewDicts.count];
            for (NSDictionary *vd in viewDicts) {
                if (![vd isKindOfClass:[NSDictionary class]]) continue;
                HALovelaceView *view = [[HALovelaceView alloc] init];
                view.title = HASafeDictString(vd, @"title", [NSString stringWithFormat:HALocalizedString(@"format.lovelace.view_fallback_name", @"Fallback Lovelace view name when the dashboard config does not name a view. %1$lu is the 1-based view number."), (unsigned long)(views.count + 1)]);
                view.path  = vd[@"path"];
                view.icon  = vd[@"icon"];
                view.subview = HASafeDictBool(vd, @"subview", NO);
                view.visible = vd[@"visible"];
                // Collect cards from both "cards" (classic) and "sections" (HA 2024+)
                NSMutableArray *allCards = [NSMutableArray array];
                NSArray *directCards = HASafeDictArrayOrNil(vd, @"cards");
                if (directCards) {
                    [allCards addObjectsFromArray:directCards];
                }
                NSArray *sections = HASafeDictArrayOrNil(vd, @"sections");
                if (sections) {
                    NSMutableArray *parsedSections = [NSMutableArray arrayWithCapacity:sections.count];
                    for (NSDictionary *section in sections) {
                        if (![section isKindOfClass:[NSDictionary class]]) continue;
                        NSString *sectionTitle = HASafeDictStringOrNil(section, @"title");
                        NSArray *sectionCards = HASafeDictArrayOrNil(section, @"cards") ?: @[];
                        [allCards addObjectsFromArray:sectionCards];

                        NSString *sectionIcon = HASafeDictStringOrNil(section, @"icon");
                        // HA DEFAULT_SECTION_COLUMN_SPAN is 1
                        NSInteger columnSpan = MAX(1, HASafeDictInteger(section, @"column_span", 1));
                        [parsedSections addObject:@{
                            @"title": sectionTitle ?: @"",
                            @"icon": sectionIcon ?: @"",
                            @"cards": sectionCards,
                            @"column_span": @(columnSpan)
                        }];
                    }
                    view.rawSections = [parsedSections copy];
                }
                view.rawCards = [allCards copy];
                // View-level badges (shown above the cards/sections in HA)
                NSArray *rawBadges = HASafeDictArrayOrNil(vd, @"badges");
                if (rawBadges.count > 0) {
                    NSArray *badges = [HALovelaceParser normalizedViewBadgeConfigs:rawBadges];
                    if (badges.count > 0) view.rawBadges = badges;
                }
                // Parse max_columns from HA view config (sections layout column cap)
                NSNumber *maxColsNum = HASafeDictNumberOrNil(vd, @"max_columns");
                if (maxColsNum) {
                    view.maxColumns = [maxColsNum integerValue];
                }
                // Determine view type: explicit "type" field, or inferred from content
                NSString *explicitType = HASafeDictStringOrNil(vd, @"type");
                if ([explicitType isEqualToString:@"panel"]) {
                    view.viewType = @"panel";
                } else if ([explicitType isEqualToString:@"sidebar"]) {
                    view.viewType = @"sidebar";
                } else if (view.rawSections.count > 0) {
                    view.viewType = @"sections";
                } else {
                    view.viewType = @"masonry";
                }
                [views addObject:view];
            }
            _views = [views copy];
        } else {
            _views = @[];
        }
    }
    return self;
}

- (NSIndexSet *)listedViewIndexesForUserId:(NSString *)userId {
    return [self.views indexesOfObjectsPassingTest:^BOOL(HALovelaceView *view, NSUInteger idx, BOOL *stop) {
        return [view isListedForUserId:userId];
    }] ?: [NSIndexSet indexSet];
}

- (NSUInteger)listedViewIndexFromIndex:(NSUInteger)index forward:(BOOL)forward userId:(NSString *)userId {
    NSIndexSet *listed = [self listedViewIndexesForUserId:userId];
    return forward ? [listed indexGreaterThanIndex:index] : [listed indexLessThanIndex:index];
}

- (HALovelaceView *)viewAtIndex:(NSUInteger)index {
    if (index >= self.views.count) return nil;
    return self.views[index];
}

@end


#pragma mark - HALovelaceParser

@implementation HALovelaceParser

// Dedup set of unsupported card "type" strings already logged this dashboard
// load. Reset at the top of +parseDashboardFromDictionary: (one full HA
// Lovelace config fetch/restore = one "dashboard load"), so each distinct
// unsupported type is logged exactly once per load regardless of how many
// views/cards reference it, instead of spamming the log on every rebuild.
static NSMutableSet<NSString *> *_HAUnsupportedCardLoggedTypes = nil;

+ (void)_resetUnsupportedCardLogForNewDashboardLoad {
    @synchronized ([HALovelaceParser class]) {
        _HAUnsupportedCardLoggedTypes = [NSMutableSet set];
    }
}

+ (BOOL)_logUnsupportedCardTypeOnce:(NSString *)cardType {
    @synchronized ([HALovelaceParser class]) {
        if (!_HAUnsupportedCardLoggedTypes) {
            _HAUnsupportedCardLoggedTypes = [NSMutableSet set];
        }
        if ([_HAUnsupportedCardLoggedTypes containsObject:cardType]) return NO;
        [_HAUnsupportedCardLoggedTypes addObject:cardType];
        return YES;
    }
}

+ (BOOL)showUnsupportedCardsEnabled {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:HAShowUnsupportedCardsDefaultsKey] == nil) {
        return YES; // default ON — never configured by the user
    }
    return [defaults boolForKey:HAShowUnsupportedCardsDefaultsKey];
}

+ (HALovelaceDashboard *)parseDashboardFromDictionary:(NSDictionary *)dict {
    [self _resetUnsupportedCardLogForNewDashboardLoad];
    if (!dict || ![dict isKindOfClass:[NSDictionary class]]) return nil;
    return [[HALovelaceDashboard alloc] initWithDictionary:dict];
}

+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view columns:(NSInteger)columns {
    return [self dashboardConfigFromView:view columns:columns
                           entityAreaMap:@{} areaNames:@{}
                         entityDeviceMap:@{} deviceNames:@{}];
}

+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view
                                       columns:(NSInteger)columns
                                 entityAreaMap:(NSDictionary<NSString *, NSString *> *)entityAreaMap
                                     areaNames:(NSDictionary<NSString *, NSString *> *)areaNames
                               entityDeviceMap:(NSDictionary<NSString *, NSString *> *)entityDeviceMap
                                   deviceNames:(NSDictionary<NSString *, NSString *> *)deviceNames {
    return [self dashboardConfigFromView:view columns:columns
                           entityAreaMap:entityAreaMap areaNames:areaNames
                         entityDeviceMap:entityDeviceMap deviceNames:deviceNames
                      floorNamesByAreaId:@{}];
}

+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view
                                       columns:(NSInteger)columns
                                 entityAreaMap:(NSDictionary<NSString *, NSString *> *)entityAreaMap
                                     areaNames:(NSDictionary<NSString *, NSString *> *)areaNames
                               entityDeviceMap:(NSDictionary<NSString *, NSString *> *)entityDeviceMap
                                   deviceNames:(NSDictionary<NSString *, NSString *> *)deviceNames
                            floorNamesByAreaId:(NSDictionary<NSString *, NSString *> *)floorNamesByAreaId {
    return [self dashboardConfigFromView:view columns:columns
                           entityAreaMap:entityAreaMap areaNames:areaNames
                         entityDeviceMap:entityDeviceMap deviceNames:deviceNames
                      floorNamesByAreaId:floorNamesByAreaId
                     entityRegistryNames:@{}];
}

+ (HADashboardConfig *)dashboardConfigFromView:(HALovelaceView *)view
                                       columns:(NSInteger)columns
                                 entityAreaMap:(NSDictionary<NSString *, NSString *> *)entityAreaMap
                                     areaNames:(NSDictionary<NSString *, NSString *> *)areaNames
                               entityDeviceMap:(NSDictionary<NSString *, NSString *> *)entityDeviceMap
                                   deviceNames:(NSDictionary<NSString *, NSString *> *)deviceNames
                            floorNamesByAreaId:(NSDictionary<NSString *, NSString *> *)floorNamesByAreaId
                           entityRegistryNames:(NSDictionary<NSString *, NSString *> *)entityRegistryNames {
    if (!view) return nil;

    HAEntityNameRegistryContext *nameContext =
        [HAEntityNameRegistryContext contextWithEntityAreaMap:entityAreaMap
                                                      areaNames:areaNames
                                                entityDeviceMap:entityDeviceMap
                                                    deviceNames:deviceNames
                                             floorNamesByAreaId:floorNamesByAreaId
                                            entityRegistryNames:entityRegistryNames];

    HADashboardConfig *config = [[HADashboardConfig alloc] init];
    config.title   = view.title;
    config.columns = columns > 0 ? columns : 3;

    NSMutableArray<HADashboardConfigSection *> *sections = [NSMutableArray array];
    NSMutableArray<HADashboardConfigItem *> *allItems = [NSMutableArray array];

    NSString *viewPathForLog = view.path.length > 0 ? view.path : (view.title.length > 0 ? view.title : @"view");

    if (view.rawSections.count > 0) {
        // HA 2024+ sections view: each HA section becomes ONE config section (= one column)
        // All cards within an HA section become items within that single config section
        for (NSUInteger sectionIdx = 0; sectionIdx < view.rawSections.count; sectionIdx++) {
            NSDictionary *rawSection = view.rawSections[sectionIdx];
            NSString *haSectionTitle = rawSection[@"title"];
            if (haSectionTitle.length == 0) haSectionTitle = nil;
            // Icon from section-level config (HA 2024.12+)
            NSString *haSectionIcon = HASafeDictStringOrNil(rawSection, @"icon");
            if (haSectionIcon.length == 0) haSectionIcon = nil; // stored as @"" when absent
            NSArray *sectionCards = rawSection[@"cards"];

            // A heading card that opens the section supplies the section
            // header (title/icon fallback). Every other heading card is
            // rendered in place as a full-width standalone heading item, so
            // the cards after it start on a new row beneath it — HA lays a
            // section's cards out in order on its grid and a heading card
            // spans the full width ("columns": "full"). Previously every
            // heading was consumed here: the first became the title and any
            // later heading was dropped, leaving its neighbours packed side by
            // side (GitHub #23).
            NSUInteger titleHeadingIdx = NSNotFound;
            for (NSUInteger i = 0; i < sectionCards.count; i++) {
                NSDictionary *card = sectionCards[i];
                if (![card isKindOfClass:[NSDictionary class]]) continue;
                if ([HASafeDictStringOrNil(card, @"type") isEqualToString:@"heading"]) {
                    titleHeadingIdx = i;
                    if (!haSectionTitle && [card[@"heading"] isKindOfClass:[NSString class]]) {
                        haSectionTitle = card[@"heading"];
                    }
                    if (!haSectionIcon && [card[@"icon"] isKindOfClass:[NSString class]]) {
                        haSectionIcon = card[@"icon"];
                    }
                }
                break; // only the first card can be the section header
            }

            // The section's own card grid is 12 × column_span columns wide
            // (hui-grid-section --grid-column-count); HA never spans a section
            // over more view columns than max_columns allows.
            NSInteger viewMaxColumns = (view.maxColumns > 0) ? view.maxColumns : 4; // HA DEFAULT_MAX_COLUMNS
            NSInteger sectionColumnSpan = MIN(MAX(1, HASafeDictInteger(rawSection, @"column_span", 1)), viewMaxColumns);
            NSInteger sectionGridColumns = kHASectionGridColumns * sectionColumnSpan;

            // Collect all items from all cards in this HA section into a single config section
            NSMutableArray<HADashboardConfigSection *> *cardSections = [NSMutableArray array];
            NSMutableArray<HADashboardConfigItem *> *cardItems = [NSMutableArray array];
            for (NSUInteger cardIdx = 0; cardIdx < sectionCards.count; cardIdx++) {
                NSDictionary *card = sectionCards[cardIdx];
                if (![card isKindOfClass:[NSDictionary class]]) continue;
                if ([HASafeDictStringOrNil(card, @"type") isEqualToString:@"heading"]) {
                    if (cardIdx != titleHeadingIdx) {
                        NSInteger startSectionCount = cardSections.count;
                        NSInteger startItemCount = cardItems.count;
                        [self _appendStandaloneHeadingForCard:card
                                                 columnSpan:sectionGridColumns
                                                   sections:cardSections
                                                   allItems:cardItems];
                        [self _applyVisibilityOfCard:card
                                          toSections:cardSections
                                    fromSectionIndex:startSectionCount
                                            allItems:cardItems
                                       fromItemIndex:startItemCount];
                    }
                    continue;
                }

                // Sections view: a non-zero sectionGridColumns marks the card as sitting on a
                // section's 12 × column_span grid (12 columns per view column, like ours,
                // so no scaling), which turns on HA's per-card grid sizing.
                NSString *cardPath = [NSString stringWithFormat:@"%@/section[%lu]/card[%lu]",
                                       viewPathForLog, (unsigned long)sectionIdx, (unsigned long)cardIdx];
                [self processCard:card
                     sectionTitle:nil
                      sectionIcon:nil
                          columns:config.columns
                      gridColumns:0
                   sectionGridColumns:sectionGridColumns
                         sections:cardSections
                         allItems:cardItems
                      nameContext:nameContext
                         cardPath:cardPath];
            }

            // Merge all card-level sections into one column section
            HADashboardConfigSection *columnSection = [[HADashboardConfigSection alloc] init];
            columnSection.title = haSectionTitle;
            columnSection.icon = haSectionIcon;
            columnSection.columnSpan = sectionColumnSpan;
            if (titleHeadingIdx != NSNotFound) {
                // The opening heading's badges and tap_action ride on the section header
                NSDictionary *extras = [self _headingExtrasForCard:sectionCards[titleHeadingIdx]];
                if (extras.count > 0) columnSection.customProperties = extras;
            }

            // Collect all items from sub-sections, preserving entities card structure
            NSMutableArray<HADashboardConfigItem *> *mergedItems = [NSMutableArray array];
            NSMutableArray<NSString *> *mergedEntityIds = [NSMutableArray array];
            for (HADashboardConfigSection *cs in cardSections) {
                // For composite cards (entities, badges, mini-graph), create a single item referencing the sub-section
                // Check the section cardType OR the first item's cardType for composite routing
                NSString *effectiveCardType = cs.cardType;
                if (cs.items.count > 0) {
                    NSString *firstItemType = cs.items.firstObject.cardType;
                    if ([firstItemType isEqualToString:@"entities"] || [firstItemType isEqualToString:@"badges"] || [firstItemType isEqualToString:@"graph"]) {
                        effectiveCardType = firstItemType;
                    }
                }
                BOOL isCompositeCard = ([effectiveCardType isEqualToString:@"entities"] ||
                                        [effectiveCardType containsString:@"badge"] ||
                                        [effectiveCardType isEqualToString:@"graph"]) && cs.entityIds.count > 0;
                if (isCompositeCard) {
                    HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
                    item.entityId = cs.entityIds.firstObject;
                    // Clear composite card title if it duplicates the section header
                    if (haSectionTitle.length > 0 && [cs.title isEqualToString:haSectionTitle]) {
                        cs.title = nil;
                    }
                    item.displayName = cs.title;
                    item.cardType = (cs.items.count > 0) ? cs.items.firstObject.cardType : @"entities";
                    // Inherit columnSpan from the original card item
                    item.columnSpan = (cs.items.count > 0) ? cs.items.firstObject.columnSpan : 12;
                    item.rowSpan = 1;
                    item.entitiesSection = cs;
                    if (cs.items.count > 0) {
                        item.visibilityConditions = cs.items.firstObject.visibilityConditions;
                    }
                    // For composite cards inside grids with headings, set headingIcon
                    // so the cell renders the heading ABOVE the card (not as internal title).
                    // Graph cards render their title internally (name label), so skip
                    // the headingIcon mechanism — clearing cs.title would lose the name.
                    BOOL isGraphCard = [item.cardType isEqualToString:@"graph"];
                    if (!isGraphCard && cs.icon.length > 0 && item.displayName.length > 0) {
                        item.customProperties = @{@"headingIcon": cs.icon};
                        // Clear the section title so it doesn't also show inside the card
                        cs.title = nil;
                    }
                    [mergedItems addObject:item];
                    [mergedEntityIds addObjectsFromArray:cs.entityIds];
                } else {
                    [mergedItems addObjectsFromArray:cs.items];
                    [mergedEntityIds addObjectsFromArray:cs.entityIds];
                }
            }

            // Dedup: strip inline heading from items whose heading text matches the section header
            // (prevents "House Climate" appearing as both section header AND inline heading)
            if (haSectionTitle.length > 0) {
                for (HADashboardConfigItem *item in mergedItems) {
                    // A standalone heading item is a heading in its own right, never an inline duplicate
                    if ([item.cardType isEqualToString:@"heading"]) continue;
                    if (item.displayName.length > 0 && [item.displayName isEqualToString:haSectionTitle]) {
                        if (item.customProperties[@"headingIcon"]) {
                            NSMutableDictionary *props = [item.customProperties mutableCopy];
                            [props removeObjectForKey:@"headingIcon"];
                            item.customProperties = [props copy];
                        }
                        item.displayName = nil;
                    }
                }
            }

            columnSection.items = [mergedItems copy];
            columnSection.entityIds = [mergedEntityIds copy];

            if (mergedItems.count > 0) {
                [sections addObject:columnSection];
                [allItems addObjectsFromArray:mergedItems];
            }
        }
    } else {
        // Classic view: one section per card
        for (NSUInteger cardIdx = 0; cardIdx < view.rawCards.count; cardIdx++) {
            NSDictionary *card = view.rawCards[cardIdx];
            if (![card isKindOfClass:[NSDictionary class]]) continue;
            NSString *cardType = HASafeDictStringOrNil(card, @"type");
            if ([cardType isEqualToString:@"heading"]) continue;

            NSString *cardTitle = HASafeDictStringOrNil(card, @"title");
            if (!cardTitle) cardTitle = HASafeDictStringOrNil(card, @"heading");

            NSString *cardPath = [NSString stringWithFormat:@"%@/card[%lu]", viewPathForLog, (unsigned long)cardIdx];
            [self processCard:card
                 sectionTitle:cardTitle
                  sectionIcon:card[@"icon"]
                      columns:config.columns
                  gridColumns:0
               sectionGridColumns:0
                     sections:sections
                     allItems:allItems
                  nameContext:nameContext
                     cardPath:cardPath];
        }
    }

    config.sections = [sections copy];
    config.items = [allItems copy];

    // HA's panel view renders a single card and no badges; every other view
    // type shows the view's badges in a centred row above its content.
    if (view.rawBadges.count > 0 && ![view.viewType isEqualToString:@"panel"]) {
        config.viewBadges = [self _viewBadgeSectionForBadges:view.rawBadges nameContext:nameContext];
    }

    return config;
}

#pragma mark - View badges

+ (NSArray<NSDictionary *> *)normalizedViewBadgeConfigs:(NSArray *)rawBadges {
    if (![rawBadges isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray arrayWithCapacity:rawBadges.count];
    for (id raw in rawBadges) {
        NSMutableDictionary *cfg = nil;
        if ([raw isKindOfClass:[NSString class]]) {
            // Legacy form: a bare entity id (HA ensureBadgeConfig: show_name true)
            cfg = [@{@"type": @"entity", @"entity": raw, @"show_name": @YES} mutableCopy];
        } else if ([raw isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = raw;
            NSString *type = HASafeDictStringOrNil(dict, @"type");
            if (type.length == 0 || [type isEqualToString:@"entity"]) {
                cfg = [dict mutableCopy];
                cfg[@"type"] = @"entity";
                // Migrate the deprecated display_type (hui-entity-badge migrateLegacyEntityBadgeConfig)
                NSString *displayType = HASafeDictStringOrNil(dict, @"display_type");
                if (displayType) {
                    if (!cfg[@"show_name"] && [displayType isEqualToString:@"complete"]) cfg[@"show_name"] = @YES;
                    if (!cfg[@"show_state"] && [displayType isEqualToString:@"minimal"]) cfg[@"show_state"] = @NO;
                    [cfg removeObjectForKey:@"display_type"];
                }
            } else if ([type isEqualToString:@"state-label"]) {
                // hui-state-label-badge maps to an entity badge with only these keys
                cfg = [NSMutableDictionary dictionary];
                cfg[@"type"] = @"entity";
                if (dict[@"entity"]) cfg[@"entity"] = dict[@"entity"];
                if (dict[@"color"]) cfg[@"color"] = dict[@"color"];
                cfg[@"show_name"] = [dict[@"show_name"] isKindOfClass:[NSNumber class]] ? dict[@"show_name"] : @YES;
                if (dict[@"visibility"]) cfg[@"visibility"] = dict[@"visibility"];
            } else {
                if ([self _logUnsupportedCardTypeOnce:[@"badge:" stringByAppendingString:type]]) {
                    HALogW(@"parser", @"Unsupported view badge type \"%@\" — skipped", type);
                }
                continue;
            }
        }
        NSString *entityId = HASafeDictStringOrNil(cfg, @"entity");
        if (entityId.length == 0) continue;
        // HA entity badge defaults (hui-entity-badge DEFAULT_CONFIG)
        for (NSString *key in @[@"show_name", @"show_state", @"show_icon"]) {
            if (![cfg[key] isKindOfClass:[NSNumber class]]) {
                cfg[key] = [key isEqualToString:@"show_name"] ? @NO : @YES;
            }
        }
        [result addObject:[cfg copy]];
    }
    return [result copy];
}

+ (HADashboardConfigSection *)_viewBadgeSectionForBadges:(NSArray<NSDictionary *> *)badges
                                             nameContext:(HAEntityNameRegistryContext *)nameContext {
    NSMutableArray<NSString *> *entityIds = [NSMutableArray arrayWithCapacity:badges.count];
    NSMutableDictionary<NSString *, NSString *> *nameOverrides = [NSMutableDictionary dictionary];
    for (NSDictionary *badge in badges) {
        NSString *entityId = badge[@"entity"];
        [entityIds addObject:entityId];
        NSString *name = [HAEntityNameResolver resolveNameValue:badge[@"name"]
                                                    forEntityId:entityId
                                                        context:nameContext];
        if (name.length > 0) nameOverrides[entityId] = name;
    }
    HADashboardConfigSection *section = [[HADashboardConfigSection alloc] init];
    section.cardType = @"badges";
    section.entityIds = [entityIds copy];
    if (nameOverrides.count > 0) section.nameOverrides = [nameOverrides copy];
    section.customProperties = @{@"badgeConfigs": badges, @"viewBadges": @YES};
    return section;
}

#pragma mark - Heading badges

+ (NSArray<NSDictionary *> *)normalizedHeadingBadgeConfigs:(NSDictionary *)headingCard {
    if (![headingCard isKindOfClass:[NSDictionary class]]) return @[];
    // migrateHeadingCardConfig: legacy "entities" are appended to "badges"
    NSMutableArray *rawBadges = [NSMutableArray array];
    for (NSString *key in @[@"badges", @"entities"]) {
        NSArray *list = headingCard[key];
        if ([list isKindOfClass:[NSArray class]]) [rawBadges addObjectsFromArray:list];
    }
    NSMutableArray<NSDictionary *> *result = [NSMutableArray arrayWithCapacity:rawBadges.count];
    for (id raw in rawBadges) {
        NSMutableDictionary *cfg = nil;
        if ([raw isKindOfClass:[NSString class]]) {
            cfg = [@{@"type": @"entity", @"entity": raw} mutableCopy];
        } else if ([raw isKindOfClass:[NSDictionary class]]) {
            NSString *type = HASafeDictStringOrNil(raw, @"type");
            if (type.length > 0 && ![type isEqualToString:@"entity"]) {
                // "button" heading badges and custom types are not rendered
                if ([self _logUnsupportedCardTypeOnce:[@"heading-badge:" stringByAppendingString:type]]) {
                    HALogW(@"parser", @"Unsupported heading badge type \"%@\" — skipped", type);
                }
                continue;
            }
            cfg = [raw mutableCopy];
            cfg[@"type"] = @"entity";
        } else {
            continue;
        }
        if (HASafeDictStringOrNil(cfg, @"entity").length == 0) continue;
        // hui-entity-heading-badge DEFAULT_CONFIG + DEFAULT_ACTIONS
        for (NSString *key in @[@"show_state", @"show_icon"]) {
            if (![cfg[key] isKindOfClass:[NSNumber class]]) cfg[key] = @YES;
        }
        for (NSString *key in @[@"tap_action", @"hold_action", @"double_tap_action"]) {
            if (![cfg[key] isKindOfClass:[NSDictionary class]]) cfg[key] = @{@"action": @"none"};
        }
        [result addObject:[cfg copy]];
    }
    return [result copy];
}

/// The heading card's badges (HAHeadingBadgesKey) and actionable tap_action
/// (HAHeadingTapActionKey; hui-heading-card defaults it to "none"), or an
/// empty dictionary.
+ (NSDictionary *)_headingExtrasForCard:(NSDictionary *)card {
    NSMutableDictionary *extras = [NSMutableDictionary dictionary];
    NSArray *badges = [self normalizedHeadingBadgeConfigs:card];
    if (badges.count > 0) extras[HAHeadingBadgesKey] = badges;
    NSDictionary *tap = card[@"tap_action"];
    if ([tap isKindOfClass:[NSDictionary class]] && [HAAction configHasAction:tap]) {
        extras[HAHeadingTapActionKey] = tap;
    }
    return [extras copy];
}

#pragma mark - Standalone headings

/// Emit a heading card as a full-width standalone heading item (rendered by
/// HAHeadingCell), in its own heading-typed config section. Used for every
/// heading card in a sections-view section except the one that opens it (that
/// one becomes the section header). Never used for headings nested in grid
/// cards — those keep the embedded headingIcon mechanism (see CLAUDE.md).
+ (void)_appendStandaloneHeadingForCard:(NSDictionary *)card
                             columnSpan:(NSInteger)columnSpan
                               sections:(NSMutableArray<HADashboardConfigSection *> *)sections
                               allItems:(NSMutableArray<HADashboardConfigItem *> *)allItems {
    NSString *heading = HASafeDictStringOrNil(card, @"heading");
    NSString *icon = HASafeDictStringOrNil(card, @"icon");
    NSDictionary *extras = [self _headingExtrasForCard:card];
    if (heading.length == 0 && icon.length == 0 && !extras[HAHeadingBadgesKey]) return;

    HADashboardConfigItem *headingItem = [[HADashboardConfigItem alloc] init];
    headingItem.cardType = @"heading";
    // hui-heading-card getGridOptions(): columns "full" — the whole section grid
    headingItem.columnSpan = MAX(columnSpan, kHASectionGridColumns);
    headingItem.rowSpan = 1;
    headingItem.displayName = heading;
    NSMutableDictionary *props = [NSMutableDictionary dictionaryWithDictionary:extras];
    if (icon.length > 0) props[@"icon"] = icon;
    NSString *style = HASafeDictStringOrNil(card, @"heading_style");
    if ([style isEqualToString:@"subtitle"]) props[@"heading_style"] = style;
    if (props.count > 0) headingItem.customProperties = [props copy];

    HADashboardConfigSection *headingSection = [[HADashboardConfigSection alloc] init];
    headingSection.cardType = @"heading";
    headingSection.items = @[headingItem];
    [sections addObject:headingSection];
    [allItems addObject:headingItem];
}

+ (BOOL)_markdownContentContainsTemplate:(NSString *)content {
    return [content rangeOfString:@"{{"].location != NSNotFound ||
           [content rangeOfString:@"{%"].location != NSNotFound;
}

+ (NSArray<NSString *> *)_templateDependenciesInMarkdown:(NSString *)content {
    // Extract the common entity-reference forms so state changes only refresh
    // templates that can depend on the changed entity. Server-side rendering
    // remains authoritative for arbitrary Jinja expressions.
    NSRegularExpression *expression = [NSRegularExpression
        regularExpressionWithPattern:@"(?:state_attr|states|is_state)\\s*\\(\\s*['\\\"]([^'\\\"]+)"
                              options:0
                                error:NULL];
    NSArray<NSTextCheckingResult *> *matches = [expression matchesInString:content
                                                                     options:0
                                                                       range:NSMakeRange(0, content.length)];
    NSMutableOrderedSet<NSString *> *dependencies = [NSMutableOrderedSet orderedSet];
    for (NSTextCheckingResult *match in matches) {
        if (match.numberOfRanges < 2) continue;
        NSString *entityId = [content substringWithRange:[match rangeAtIndex:1]];
        if (entityId.length > 0) [dependencies addObject:entityId];
    }
    return dependencies.array;
}

/// Process a single Lovelace card into a config section with items.
/// @param gridColumns If > 0, overrides the item's columnSpan (from a parent grid card's grid_options)
/// @param sectionGridColumns Columns of the HA section grid the card sits on (12 × the
///        section's column_span). > 0 marks a sections view, whose cards get HA's grid
///        sizing and may span up to this many columns ("full"); pass 0 for non-sections views.
+ (void)processCard:(NSDictionary *)card
       sectionTitle:(NSString *)sectionTitle
        sectionIcon:(NSString *)sectionIcon
            columns:(NSInteger)maxColumns
        gridColumns:(NSInteger)gridColumns
     sectionGridColumns:(NSInteger)sectionGridColumns
           sections:(NSMutableArray<HADashboardConfigSection *> *)sections
           allItems:(NSMutableArray<HADashboardConfigItem *> *)allItems
        nameContext:(HAEntityNameRegistryContext *)nameContext
           cardPath:(NSString *)cardPath {

    NSInteger startSectionCount = sections.count;
    NSInteger startItemCount = allItems.count;

    [self _processCard:card
          sectionTitle:sectionTitle
           sectionIcon:sectionIcon
               columns:maxColumns
           gridColumns:gridColumns
        sectionGridColumns:sectionGridColumns
              sections:sections
              allItems:allItems
           nameContext:nameContext
              cardPath:cardPath];

    [self _applyVisibilityOfCard:card
                      toSections:sections
                fromSectionIndex:startSectionCount
                        allItems:allItems
                   fromItemIndex:startItemCount];
}

/// Attach a card's "visibility" (or a conditional card's "conditions") to
/// every item the card produced: the items added to `allItems` / `sections`
/// at or after the given start indices.
+ (void)_applyVisibilityOfCard:(NSDictionary *)card
                    toSections:(NSMutableArray<HADashboardConfigSection *> *)sections
              fromSectionIndex:(NSInteger)startSectionCount
                      allItems:(NSMutableArray<HADashboardConfigItem *> *)allItems
                 fromItemIndex:(NSInteger)startItemCount {
    NSArray *visibility = card[@"visibility"];
    if ([HASafeDictStringOrNil(card, @"type") isEqualToString:@"conditional"] && !visibility) {
        visibility = card[@"conditions"];
    }

    if ([visibility isKindOfClass:[NSArray class]] && visibility.count > 0) {
        // A card's items normally live in BOTH `allItems` (the flat list) and
        // `sections[i].items` (the same object references, not copies) — a
        // composite card's section can also hold items that never reach
        // `allItems` directly. Walk both, but apply `visibility` to each
        // distinct item exactly once (identity-based dedup via NSMutableSet,
        // which is correct here since HADashboardConfigItem doesn't override
        // isEqual:/hash — it falls back to pointer identity). Applying twice
        // per item here was the root cause of a conditional card's
        // conditions getting doubled.
        NSMutableSet<HADashboardConfigItem *> *touched = [NSMutableSet set];
        void (^applyOnce)(HADashboardConfigItem *) = ^(HADashboardConfigItem *item) {
            if (!item || [touched containsObject:item]) return;
            [touched addObject:item];
            if (item.visibilityConditions) {
                item.visibilityConditions = [item.visibilityConditions arrayByAddingObjectsFromArray:visibility];
            } else {
                item.visibilityConditions = visibility;
            }
        };
        for (NSInteger i = startItemCount; i < allItems.count; i++) {
            applyOnce(allItems[i]);
        }
        for (NSInteger i = startSectionCount; i < sections.count; i++) {
            for (HADashboardConfigItem *item in sections[i].items) {
                applyOnce(item);
            }
        }
    }
}

+ (void)_processCard:(NSDictionary *)card
        sectionTitle:(NSString *)sectionTitle
         sectionIcon:(NSString *)sectionIcon
             columns:(NSInteger)maxColumns
         gridColumns:(NSInteger)gridColumns
      sectionGridColumns:(NSInteger)sectionGridColumns
            sections:(NSMutableArray<HADashboardConfigSection *> *)sections
            allItems:(NSMutableArray<HADashboardConfigItem *> *)allItems
         nameContext:(HAEntityNameRegistryContext *)nameContext
            cardPath:(NSString *)cardPath {

    // card[@"type"] can be anything in a malformed/hand-edited config (a
    // number, an array, missing entirely); coerce non-strings to nil so
    // every isEqualToString: check below is safe (messaging nil is a no-op
    // that returns NO) instead of crashing with "unrecognized selector".
    NSString *cardType = HASafeDictStringOrNil(card, @"type");

    // Heading cards have no entity — skip them here. They are handled by the
    // grid unwrapping logic below which merges heading info into the first
    // content card. Headings cannot be standalone items because they break
    // sub-grid packing (e.g., thermostat(9) + vacuum(3) need to be on the
    // same row, which requires their headings to be merged into the same items).
    if ([cardType isEqualToString:@"heading"]) return;

    // Markdown card: no entity, just content text
    if ([cardType isEqualToString:@"markdown"]) {
        HADashboardConfigSection *section = [[HADashboardConfigSection alloc] init];
        section.cardType = @"markdown";
        HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
        item.cardType = @"markdown";
        // Markdown is prose content, not a compact entity tile. Give it the
        // full grid width so text can wrap normally instead of being clipped
        // into a one-column sliver.
        item.columnSpan = 12;
        item.rowSpan = 1;
        NSMutableDictionary *props = [NSMutableDictionary dictionary];
        if ([card[@"content"] isKindOfClass:[NSString class]]) {
            NSString *content = card[@"content"];
            props[@"markdown_content"] = content;
            if ([self _markdownContentContainsTemplate:content]) {
                props[@"markdown_template"] = content;
                props[@"markdown_template_dependencies"] = [self _templateDependenciesInMarkdown:content];
            }
        }
        if ([card[@"title"] isKindOfClass:[NSString class]]) props[@"markdown_title"] = card[@"title"];
        if ([card[@"text_only"] isKindOfClass:[NSNumber class]]) props[@"text_only"] = card[@"text_only"];
        if (props.count > 0) item.customProperties = [props copy];
        section.items = @[item];
        [sections addObject:section];
        [allItems addObject:item];
        return;
    }

    // Conditional cards: unwrap the inner card. The inner card is shown only
    // when all conditions are met (checked at display time).
    //
    // This branch does NOT attach `conditions` itself — that would duplicate
    // the generic "visibility" handling that `processCard:` (the public
    // wrapper that invoked this method) already applies to every item/section
    // added between its startItemCount/startSectionCount and the current
    // count, once it returns from here. (`processCard:` reads card[@"visibility"],
    // or card[@"conditions"] when card[@"type"] is "conditional" — the exact
    // card this branch is handling.) Applying them here too previously
    // doubled every conditional card's conditions array. Letting the wrapper
    // be the sole applier also makes nesting compose correctly: an inner
    // conditional's own wrapper call attaches its conditions first, then this
    // card's wrapper call appends its own on top — each condition set once,
    // ANDed together — and a conditional wrapping a stack/grid still reaches
    // every child, since they're all accumulated into the same `allItems`
    // array before the wrapper runs its pass.
    if ([cardType isEqualToString:@"conditional"]) {
        NSDictionary *innerCard = card[@"card"];
        if ([innerCard isKindOfClass:[NSDictionary class]]) {
            // Process the inner card recursively
            NSMutableArray<HADashboardConfigSection *> *innerSections = [NSMutableArray array];
            NSMutableArray<HADashboardConfigItem *> *innerItems = [NSMutableArray array];
            [self processCard:innerCard
                 sectionTitle:sectionTitle
                  sectionIcon:sectionIcon
                      columns:maxColumns
                  gridColumns:gridColumns
               sectionGridColumns:sectionGridColumns
                     sections:innerSections
                     allItems:innerItems
                  nameContext:nameContext
                     cardPath:[cardPath stringByAppendingString:@"/conditional"]];
            [sections addObjectsFromArray:innerSections];
            [allItems addObjectsFromArray:innerItems];
        }
        return;
    }

    // Grid cards often wrap [heading, content] pairs — extract heading as title
    // and recursively process the content sub-cards.
    // The grid card's own grid_options.columns determines the sub-grid span of its children.
    if ([cardType isEqualToString:@"grid"] ||
        [cardType isEqualToString:@"horizontal-stack"] ||
        [cardType isEqualToString:@"vertical-stack"]) {
        NSArray *subCards = card[@"cards"];
        if ([subCards isKindOfClass:[NSArray class]] && subCards.count > 0) {
            // Read this grid card's column configuration to determine child spans.
            // "columns" on the grid card = number of columns in the grid layout.
            // Each child gets 12/columns sub-grid span (out of 12-column grid).
            NSInteger parentGridCols = gridColumns; // inherit from above if set
            // The container's own width on the section grid: HA's default 12
            // (stacks and grid cards have no getGridOptions()), or the whole
            // section grid (12 × column_span) for "columns: full".
            id containerColsValue = [self configGridOptionsForCard:card][@"columns"];
            BOOL containerFull = sectionGridColumns > 0 && gridColumns <= 0 &&
                                 [containerColsValue isKindOfClass:[NSString class]] &&
                                 [[containerColsValue lowercaseString] isEqualToString:@"full"];
            NSInteger containerWidth = containerFull ? sectionGridColumns : kHASectionGridColumns;
            NSInteger gridCardColumns = [card[@"columns"] integerValue];
            if (gridCardColumns > 1) {
                parentGridCols = MAX(1, containerWidth / gridCardColumns); // e.g. columns:2 → each child gets 6
            } else if (containerFull) {
                parentGridCols = sectionGridColumns; // a full-width stack's children fill the section
            }
            // An explicit numeric width (grid_options, or legacy layout_options
            // ×3). HA spans it over min(columns, section grid), so an
            // oversized value such as 33 fills the section.
            NSInteger containerCols = HAGridIntegerValue(containerColsValue);
            NSInteger sectionGridLimit = sectionGridColumns > 0 ? sectionGridColumns : kHASectionGridColumns;
            if (containerCols > 0) parentGridCols = MIN(containerCols, sectionGridLimit);

            // Check if first sub-card is a heading
            NSDictionary *first = subCards.firstObject;
            NSString *gridTitle = sectionTitle;
            NSString *gridIcon = sectionIcon;
            NSUInteger startIdx = 0;
            if ([first isKindOfClass:[NSDictionary class]] &&
                [HASafeDictStringOrNil(first, @"type") isEqualToString:@"heading"]) {
                if (!gridTitle && [first[@"heading"] isKindOfClass:[NSString class]]) {
                    gridTitle = first[@"heading"];
                }
                if (!gridIcon && [first[@"icon"] isKindOfClass:[NSString class]]) {
                    gridIcon = first[@"icon"];
                }
                startIdx = 1;
            }

            // Determine if THIS grid has an explicit narrow column spec
            // (grid_options.columns like 9 or 3). If so, merge the heading into
            // the first content item to preserve sub-grid packing
            // (thermostat(9)+vacuum(3) side-by-side). If the grid has no explicit
            // column spec (like Printy), emit the heading as a standalone full-width
            // item — it won't conflict with packing.
            BOOL gridHasExplicitCols = containerCols > 0;
            // Also treat inherited gridColumns from parent as explicit
            if (gridColumns > 0) gridHasExplicitCols = YES;

            // Also emit heading as standalone when the first content card is a
            // horizontal-stack — merging the heading into one h-stack child creates
            // height mismatches (one child gets heading extra height, the other doesn't).
            BOOL firstContentIsHStack = NO;
            if (startIdx < subCards.count) {
                NSDictionary *firstContent = subCards[startIdx];
                if ([firstContent isKindOfClass:[NSDictionary class]] &&
                    [HASafeDictStringOrNil(firstContent, @"type") isEqualToString:@"horizontal-stack"]) {
                    firstContentIsHStack = YES;
                }
            }
            BOOL emitHeadingAsItem = (gridTitle && startIdx > 0 &&
                                      (!gridHasExplicitCols || firstContentIsHStack));
            if (emitHeadingAsItem) {
                HADashboardConfigItem *headingItem = [[HADashboardConfigItem alloc] init];
                headingItem.cardType = @"heading";
                headingItem.columnSpan = 12;
                headingItem.rowSpan = 1;
                headingItem.displayName = gridTitle;
                NSMutableDictionary *headingProps = [NSMutableDictionary dictionaryWithDictionary:[self _headingExtrasForCard:first]];
                if (gridIcon) headingProps[@"icon"] = gridIcon;
                if (headingProps.count > 0) headingItem.customProperties = [headingProps copy];
                HADashboardConfigSection *headingSection = [[HADashboardConfigSection alloc] init];
                headingSection.cardType = @"heading";
                headingSection.items = @[headingItem];
                [sections addObject:headingSection];
                [allItems addObject:headingItem];
                // Clear heading so content items don't also get it
                gridTitle = nil;
                gridIcon = nil;
            }

            // For horizontal-stack, always auto-distribute children equally across
            // 12 sub-grid columns. This overrides any inherited gridColumns from a
            // parent grid card — the parent's column config determines the h-stack's
            // OWN width, not how its children are distributed internally.
            BOOL isHorizontalStack = [cardType isEqualToString:@"horizontal-stack"];
            if (isHorizontalStack) {
                // Count content cards (skip headings) to compute per-child span
                NSUInteger contentCount = 0;
                for (NSUInteger i = startIdx; i < subCards.count; i++) {
                    NSDictionary *sc = subCards[i];
                    if (![sc isKindOfClass:[NSDictionary class]]) continue;
                    if ([HASafeDictStringOrNil(sc, @"type") isEqualToString:@"heading"]) continue;
                    contentCount++;
                }
                if (contentCount > 1) {
                    parentGridCols = MAX(1, containerWidth / (NSInteger)contentCount);
                }
            }

            // Track item count before recursion so we can flag new items from stacks
            NSUInteger itemCountBefore = allItems.count;

            // Badges of a heading that stays embedded above the first content
            // card (headingIcon mechanism) ride on that card's item.
            NSArray *embeddedHeadingBadges = (startIdx > 0 && !emitHeadingAsItem && gridTitle)
                ? [self _headingExtrasForCard:first][HAHeadingBadgesKey] : nil;

            for (NSUInteger i = startIdx; i < subCards.count; i++) {
                NSDictionary *subCard = subCards[i];
                if (![subCard isKindOfClass:[NSDictionary class]]) continue;
                if ([HASafeDictStringOrNil(subCard, @"type") isEqualToString:@"heading"]) continue;

                NSUInteger itemCountBeforeCard = allItems.count;
                [self processCard:subCard
                     sectionTitle:emitHeadingAsItem ? nil : gridTitle
                      sectionIcon:emitHeadingAsItem ? nil : gridIcon
                          columns:maxColumns
                      gridColumns:parentGridCols
                   sectionGridColumns:sectionGridColumns
                         sections:sections
                         allItems:allItems
                      nameContext:nameContext
                         cardPath:[NSString stringWithFormat:@"%@/%@[%lu]", cardPath, cardType, (unsigned long)i]];
                if (embeddedHeadingBadges) {
                    for (NSUInteger idx = itemCountBeforeCard; idx < allItems.count; idx++) {
                        HADashboardConfigItem *headed = allItems[idx];
                        if (!headed.customProperties[@"headingIcon"]) continue;
                        NSMutableDictionary *props = [headed.customProperties mutableCopy];
                        props[HAHeadingBadgesKey] = embeddedHeadingBadges;
                        headed.customProperties = [props copy];
                        break;
                    }
                    embeddedHeadingBadges = nil;
                }
                // Only first sub-card gets the heading title
                gridTitle = nil;
                gridIcon = nil;
            }

            // Mark button/tile cards inside horizontal-stack as compact (pill-shaped)
            if (isHorizontalStack) {
                for (NSUInteger idx = itemCountBefore; idx < allItems.count; idx++) {
                    HADashboardConfigItem *stackItem = allItems[idx];
                    if ([stackItem.cardType isEqualToString:@"button"] ||
                        [stackItem.cardType isEqualToString:@"tile"]) {
                        NSMutableDictionary *props = [NSMutableDictionary dictionaryWithDictionary:stackItem.customProperties ?: @{}];
                        props[@"compact"] = @YES;
                        stackItem.customProperties = [props copy];
                    }
                }
            }
            return;
        }
    }

    // The grid heading (if any) before the card's own title is folded in below —
    // the clock card renders its own title inside the card, not as a heading.
    NSString *headingTitle = sectionTitle;

    // Use card title if no section title provided
    if (!sectionTitle) {
        sectionTitle = HASafeDictStringOrNil(card, @"title");
        if (!sectionTitle) sectionTitle = HASafeDictStringOrNil(card, @"heading");
    }

    // Column span and row span from grid_options (or legacy layout_options,
    // migrated to HA's 12-column grid). HA's sections grid is 12 columns per
    // section, the same as our sub-grid, so the values need no scaling.
    NSInteger cardColumnSpan = gridColumns; // from parent grid card, or 0
    NSInteger cardRowSpan = 0; // 0 = auto (use per-card-type height)
    {
        NSDictionary *configGridOptions = [self configGridOptionsForCard:card];
        if (cardColumnSpan <= 0) {
            id colsValue = configGridOptions[@"columns"];
            if ([colsValue isKindOfClass:[NSString class]] &&
                [[colsValue lowercaseString] isEqualToString:@"full"]) {
                // The whole section grid (12 × column_span in sections views)
                cardColumnSpan = sectionGridColumns > 0 ? sectionGridColumns : kHASectionGridColumns;
            } else {
                NSInteger cols = HAGridIntegerValue(colsValue);
                if (cols > 0) cardColumnSpan = cols;
            }
        }
        // rows: number = explicit row units, "auto" or missing = auto height
        NSInteger rows = HAGridIntegerValue(configGridOptions[@"rows"]);
        if (rows > 0) cardRowSpan = rows;
    }
    // Default column span. Sections views use the card type's own HA default
    // (getGridOptions() columns: e.g. tile/sensor/entity 6, an icon-only button
    // 3, map "full"); cards HA gives no default span 12 — one view column's
    // width, so half of a column_span 2 section. Cards inside grid cards
    // already have gridColumns set by the parent and don't reach this.
    if (cardColumnSpan <= 0 && sectionGridColumns > 0) {
        id haColumns = [self haGridOptionsForCard:card][@"columns"];
        if ([haColumns isKindOfClass:[NSString class]]) {
            cardColumnSpan = sectionGridColumns; // "full"
        } else {
            NSInteger cols = HAGridIntegerValue(haColumns);
            cardColumnSpan = cols > 0 ? cols : kHASectionGridColumns;
        }
    }
    // Masonry views: tile/button/sensor half width, everything else full.
    if (cardColumnSpan <= 0) {
        if ([cardType isEqualToString:@"tile"] ||
            [cardType isEqualToString:@"button"] ||
            [cardType isEqualToString:@"sensor"]) {
            cardColumnSpan = 6;
        } else {
            cardColumnSpan = 12;
        }
    }

    // Sections views: HA widens or narrows every card placed directly on a
    // section grid to its card type's min/max size (computeCardGridSize), so
    // e.g. a tile with "columns: 4" renders at 6 (GitHub #25). Children of a
    // grid/stack card are sized by their parent there, not by their own
    // grid_options, and masonry views ignore grid_options altogether.
    if (sectionGridColumns > 0 && gridColumns <= 0) {
        [self _clampSectionGridSizeForCard:card
                               gridColumns:sectionGridColumns
                                columnSpan:&cardColumnSpan
                                   rowSpan:&cardRowSpan];
    }

    // HA built-in clock card: entity-less, rendered natively by HAClockCardCell.
    // Exact match — "custom:clock-weather-card" is routed by containsString:
    // "clock-weather" elsewhere and must never land here.
    if ([cardType isEqualToString:@"clock"]) {
        [self _addClockCard:card
               headingTitle:headingTitle
                sectionIcon:sectionIcon
                 columnSpan:cardColumnSpan
                    rowSpan:cardRowSpan
             sectionGridColumns:sectionGridColumns
                   sections:sections
                   allItems:allItems];
        return;
    }

    // HA button card without an entity (GitHub #26): a plain action button
    // (icon/name + tap_action), rendered by HATileEntityCell with a nil entity.
    if ([cardType isEqualToString:@"button"] && HASafeDictStringOrNil(card, @"entity").length == 0) {
        [self _addEntitylessButtonCard:card
                          headingTitle:headingTitle
                           sectionIcon:sectionIcon
                            columnSpan:cardColumnSpan
                               rowSpan:cardRowSpan
                              sections:sections
                              allItems:allItems];
        return;
    }

    // Parse view_layout.position for sidebar view support
    NSString *viewLayoutPosition = nil;
    NSDictionary *viewLayout = card[@"view_layout"];
    if ([viewLayout isKindOfClass:[NSDictionary class]]) {
        if ([viewLayout[@"position"] isKindOfClass:[NSString class]]) {
            viewLayoutPosition = viewLayout[@"position"];
        }
    }

    // Extract entities from this card
    NSArray<NSDictionary *> *extracted = [self extractEntitiesFromCard:card];
    if (extracted.count == 0) {
        [self _handleUnsupportedCard:card
                                 path:cardPath
                         sectionTitle:sectionTitle
                          sectionIcon:sectionIcon
                           columnSpan:cardColumnSpan
                              rowSpan:cardRowSpan
                             sections:sections
                             allItems:allItems];
        return;
    }

    // A custom:* card type this parser doesn't natively understand, but which
    // produced entities anyway (an "entity"/"entities" key) — e.g. a
    // mushroom-entity-card or any bubble-card type. It renders generically
    // below instead of vanishing (GitHub #19), but should be visibly marked
    // as a fallback so it isn't mistaken for a fully-supported card. Stamped
    // on the generated item(s) only when "Show Unsupported Cards" is on, same
    // gating as the placeholder path above, so the two always agree and both
    // rebuild live via HAShowUnsupportedCardsDidChangeNotification.
    NSString *fallbackCardType = nil;
    if ([cardType hasPrefix:@"custom:"] && ![self isNativelySupportedCustomCardType:cardType]) {
        if ([self _logUnsupportedCardTypeOnce:cardType]) {
            HALogW(@"parser", @"Unsupported custom card type \"%@\" at %@ — rendering generically with fallback badge", cardType, cardPath ?: @"?");
        }
        if ([self showUnsupportedCardsEnabled]) {
            fallbackCardType = cardType;
        }
    }

    // Collect all entity IDs and name overrides for this card
    NSMutableArray<NSString *> *entityIds = [NSMutableArray arrayWithCapacity:extracted.count];
    NSMutableDictionary<NSString *, NSString *> *nameOverrides = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in extracted) {
        NSString *eid = entry[@"entity_id"];
        if (eid) {
            [entityIds addObject:eid];
            // Row-level name: plain string, or an entity-name-config object/array
            // (e.g. {"type": "area"} or [{"type": "area"}, {"type": "entity"}]) —
            // resolved via the shared registry-aware resolver. Unresolved/unknown
            // configs degrade to nil, leaving the entity's own name as the fallback.
            NSString *resolvedName = [HAEntityNameResolver resolveNameValue:entry[@"name"]
                                                                   forEntityId:eid
                                                                       context:nameContext];
            if (resolvedName.length > 0) {
                nameOverrides[eid] = resolvedName;
            }
        }
    }

    HADashboardConfigSection *section = [[HADashboardConfigSection alloc] init];
    section.title    = sectionTitle;
    section.cardType = cardType;
    section.icon     = sectionIcon ?: card[@"icon"];
    section.entityIds = [entityIds copy];
    if (nameOverrides.count > 0) section.nameOverrides = [nameOverrides copy];
    // Store view_layout.position for sidebar view card routing
    if (viewLayoutPosition.length > 0) {
        NSMutableDictionary *props = section.customProperties
            ? [section.customProperties mutableCopy]
            : [NSMutableDictionary dictionary];
        props[@"viewLayoutPosition"] = viewLayoutPosition;
        section.customProperties = [props copy];
    }

    // Composite cards: emit ONE item representing the whole card with all entity IDs
    // - "entities": standard entities card
    // - "custom:badge-card": compact badge row
    // - "custom:mini-graph-card": graph card with optional secondary entity values
    BOOL isComposite = [cardType isEqualToString:@"entities"] || [cardType isEqualToString:@"entity-filter"];
    NSString *compositeType = @"entities";
    if ([cardType isEqualToString:@"entity-filter"]) {
        // Entity-filter card: store state_filter conditions for runtime filtering
        NSMutableDictionary *filterProps = section.customProperties
            ? [section.customProperties mutableCopy]
            : [NSMutableDictionary dictionary];
        NSArray *stateFilter = card[@"state_filter"];
        if ([stateFilter isKindOfClass:[NSArray class]]) {
            filterProps[@"state_filter"] = stateFilter;
        }
        NSDictionary *cardConfig = card[@"card"];
        if ([cardConfig isKindOfClass:[NSDictionary class]]) {
            if ([cardConfig[@"type"] isKindOfClass:[NSString class]]) {
                filterProps[@"inner_card_type"] = cardConfig[@"type"];
            }
        }
        section.customProperties = [filterProps copy];
    } else if ([cardType containsString:@"badge"]) {
        isComposite = YES;
        compositeType = @"badges";
    } else if ([cardType isEqualToString:@"glance"]) {
        isComposite = YES;
        compositeType = @"glance";
        // Store per-entity configs (name, icon, show_state, tap_action, etc.)
        NSArray *rawEntities = card[@"entities"];
        if ([rawEntities isKindOfClass:[NSArray class]]) {
            NSMutableArray *entityConfigs = [NSMutableArray arrayWithCapacity:rawEntities.count];
            for (id entry in rawEntities) {
                if ([entry isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *dict = (NSDictionary *)entry;
                    // Resolve "name" (plain string or entity-name-config object/array)
                    // so the glance cell receives a plain string, same as every
                    // other card type. Unresolved configs drop the key entirely
                    // so the cell falls back to the entity's own name.
                    NSString *cfgName = [HAEntityNameResolver resolveNameValue:dict[@"name"]
                                                                      forEntityId:dict[@"entity"]
                                                                          context:nameContext];
                    if (cfgName.length > 0) {
                        NSMutableDictionary *resolved = [dict mutableCopy];
                        resolved[@"name"] = cfgName;
                        [entityConfigs addObject:[resolved copy]];
                    } else if (dict[@"name"]) {
                        NSMutableDictionary *resolved = [dict mutableCopy];
                        [resolved removeObjectForKey:@"name"];
                        [entityConfigs addObject:[resolved copy]];
                    } else {
                        [entityConfigs addObject:entry];
                    }
                } else if ([entry isKindOfClass:[NSString class]]) {
                    [entityConfigs addObject:@{@"entity": entry}];
                }
            }
            NSMutableDictionary *props = section.customProperties
                ? [section.customProperties mutableCopy]
                : [NSMutableDictionary dictionary];
            props[@"entityConfigs"] = [entityConfigs copy];
            section.customProperties = [props copy];
        }
    } else if ([cardType containsString:@"mini-graph"]) {
        // Render as a single composite graph card with all entities
        isComposite = YES;
        compositeType = @"graph";
        if (!section.title && [card[@"name"] isKindOfClass:[NSString class]]) {
            section.title = card[@"name"];
        }
        // Pass mini-graph-card config to section customProperties for rendering
        NSMutableDictionary *graphProps = [NSMutableDictionary dictionary];
        if ([card[@"show"] isKindOfClass:[NSDictionary class]]) {
            graphProps[@"show"] = card[@"show"];
        }
        if ([card[@"color_thresholds"] isKindOfClass:[NSArray class]]) {
            graphProps[@"color_thresholds"] = card[@"color_thresholds"];
        }
        if ([card[@"icon"] isKindOfClass:[NSString class]]) {
            graphProps[@"graphIcon"] = card[@"icon"];
        }
        if ([card[@"line_width"] isKindOfClass:[NSNumber class]]) {
            graphProps[@"line_width"] = card[@"line_width"];
        }
        if ([card[@"lower_bound"] isKindOfClass:[NSNumber class]]) {
            graphProps[@"lower_bound"] = card[@"lower_bound"];
        }
        // Store per-entity display flags (show_state, show_graph, name, color)
        NSArray *rawEntities = card[@"entities"];
        if ([rawEntities isKindOfClass:[NSArray class]]) {
            NSMutableArray *entityConfigs = [NSMutableArray arrayWithCapacity:rawEntities.count];
            for (id entry in rawEntities) {
                if ([entry isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *cfg = [NSMutableDictionary dictionary];
                    NSDictionary *dict = (NSDictionary *)entry;
                    if (dict[@"entity"]) cfg[@"entity"] = dict[@"entity"];
                    if (dict[@"show_state"]) cfg[@"show_state"] = dict[@"show_state"];
                    if (dict[@"show_graph"]) cfg[@"show_graph"] = dict[@"show_graph"];
                    // Per-entity name: plain string or entity-name-config object/array,
                    // resolved via the shared registry-aware resolver.
                    NSString *cfgName = [HAEntityNameResolver resolveNameValue:dict[@"name"]
                                                                      forEntityId:dict[@"entity"]
                                                                          context:nameContext];
                    if (cfgName.length > 0) cfg[@"name"] = cfgName;
                    if (dict[@"color"]) cfg[@"color"] = dict[@"color"];
                    [entityConfigs addObject:[cfg copy]];
                } else if ([entry isKindOfClass:[NSString class]]) {
                    [entityConfigs addObject:@{@"entity": entry}];
                }
            }
            graphProps[@"entityConfigs"] = [entityConfigs copy];
        }
        if (graphProps.count > 0) {
            section.customProperties = [graphProps copy];
        }
    } else if ([cardType isEqualToString:@"history-graph"] ||
               [cardType isEqualToString:@"statistics-graph"]) {
        // HA built-in history-graph / statistics-graph: multi-entity graph
        isComposite = YES;
        compositeType = @"graph";
        // history-graph uses "title" (already captured in sectionTitle/section.title)
        NSMutableDictionary *graphProps = [NSMutableDictionary dictionary];
        // hours_to_show determines the time window (default 24)
        NSNumber *hours = card[@"hours_to_show"];
        if ([hours isKindOfClass:[NSNumber class]]) {
            graphProps[@"hours_to_show"] = hours;
        }
        // Store per-entity name overrides
        NSArray *rawEntities = card[@"entities"];
        if ([rawEntities isKindOfClass:[NSArray class]]) {
            NSMutableArray *entityConfigs = [NSMutableArray arrayWithCapacity:rawEntities.count];
            for (id entry in rawEntities) {
                if ([entry isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *cfg = [NSMutableDictionary dictionary];
                    NSDictionary *dict = (NSDictionary *)entry;
                    if (dict[@"entity"]) cfg[@"entity"] = dict[@"entity"];
                    NSString *cfgName = [HAEntityNameResolver resolveNameValue:dict[@"name"]
                                                                      forEntityId:dict[@"entity"]
                                                                          context:nameContext];
                    if (cfgName.length > 0) cfg[@"name"] = cfgName;
                    [entityConfigs addObject:[cfg copy]];
                } else if ([entry isKindOfClass:[NSString class]]) {
                    [entityConfigs addObject:@{@"entity": entry}];
                }
            }
            graphProps[@"entityConfigs"] = [entityConfigs copy];
        }
        if (graphProps.count > 0) {
            section.customProperties = [graphProps copy];
        }
    } else if ([cardType containsString:@"mushroom-chips"]) {
        // Render chips as a compact badge row (no name labels, smaller sizing)
        isComposite = YES;
        compositeType = @"badges";
        section.customProperties = @{@"chipStyle": @YES};
    } else if ([cardType isEqualToString:@"area"]) {
        // Area card: composite card showing area summary with toggles
        isComposite = YES;
        compositeType = @"area";
        NSMutableDictionary *areaProps = [NSMutableDictionary dictionary];
        if ([card[@"area"] isKindOfClass:[NSString class]]) areaProps[@"area_id"] = card[@"area"];
        if ([card[@"image"] isKindOfClass:[NSString class]]) areaProps[@"image"] = card[@"image"];
        if ([card[@"camera_image"] isKindOfClass:[NSString class]]) areaProps[@"camera_image"] = card[@"camera_image"];
        if ([card[@"display_type"] isKindOfClass:[NSString class]]) areaProps[@"display_type"] = card[@"display_type"];
        if (!section.title && areaProps[@"area_id"]) {
            section.title = [[areaProps[@"area_id"] stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString];
        }
        if (areaProps.count > 0) section.customProperties = [areaProps copy];
    } else if ([cardType isEqualToString:@"picture-glance"]) {
        // Picture-glance card: image background with entity state overlays
        isComposite = YES;
        compositeType = @"picture-glance";
        NSMutableDictionary *pgProps = [NSMutableDictionary dictionary];
        if ([card[@"image"] isKindOfClass:[NSString class]]) pgProps[@"image"] = card[@"image"];
        if ([card[@"camera_image"] isKindOfClass:[NSString class]]) pgProps[@"camera_image"] = card[@"camera_image"];
        if ([card[@"camera_view"] isKindOfClass:[NSString class]]) pgProps[@"camera_view"] = card[@"camera_view"];
        if ([card[@"state_image"] isKindOfClass:[NSDictionary class]]) pgProps[@"state_image"] = card[@"state_image"];
        if ([card[@"title"] isKindOfClass:[NSString class]]) section.title = card[@"title"];
        if (pgProps.count > 0) section.customProperties = [pgProps copy];
    } else if ([cardType isEqualToString:@"map"]) {
        // Map card: shows entity locations
        isComposite = YES;
        compositeType = @"map";
        NSMutableDictionary *mapProps = [NSMutableDictionary dictionary];
        if ([card[@"default_zoom"] isKindOfClass:[NSNumber class]]) mapProps[@"default_zoom"] = card[@"default_zoom"];
        if ([card[@"dark_mode"] isKindOfClass:[NSNumber class]]) mapProps[@"dark_mode"] = card[@"dark_mode"];
        if ([card[@"aspect_ratio"] isKindOfClass:[NSString class]]) mapProps[@"aspect_ratio"] = card[@"aspect_ratio"];
        if ([card[@"title"] isKindOfClass:[NSString class]]) section.title = card[@"title"];
        if (mapProps.count > 0) section.customProperties = [mapProps copy];
    }

    // Entities card: parse per-entity action configs, special rows, show_header_toggle, scene chips
    if ([cardType isEqualToString:@"entities"]) {
        // Store raw entities array for special row type rendering (divider, section, weblink)
        NSArray *rawEntities = card[@"entities"];
        if ([rawEntities isKindOfClass:[NSArray class]]) {
            // Collect ordered row list with type info for the cell to render
            NSMutableArray *orderedRows = [NSMutableArray arrayWithCapacity:rawEntities.count];
            for (id entry in rawEntities) {
                if ([entry isKindOfClass:[NSString class]]) {
                    [orderedRows addObject:@{@"entity": entry}];
                } else if ([entry isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *dict = (NSDictionary *)entry;
                    NSString *rowType = HASafeDictStringOrNil(dict, @"type");
                    if ([rowType isEqualToString:@"divider"]) {
                        [orderedRows addObject:@{@"row_type": @"divider"}];
                    } else if ([rowType isEqualToString:@"section"]) {
                        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithObject:@"section" forKey:@"row_type"];
                        if (dict[@"label"]) row[@"label"] = dict[@"label"];
                        [orderedRows addObject:[row copy]];
                    } else if ([rowType isEqualToString:@"weblink"]) {
                        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithObject:@"weblink" forKey:@"row_type"];
                        if (dict[@"name"]) row[@"name"] = dict[@"name"];
                        if (dict[@"url"]) row[@"url"] = dict[@"url"];
                        if (dict[@"icon"]) row[@"icon"] = dict[@"icon"];
                        [orderedRows addObject:[row copy]];
                    } else if ([rowType isEqualToString:@"button"] || [rowType isEqualToString:@"call-service"]) {
                        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithObject:@"button" forKey:@"row_type"];
                        if (dict[@"name"]) row[@"name"] = dict[@"name"];
                        if (dict[@"icon"]) row[@"icon"] = dict[@"icon"];
                        if (dict[@"action_name"]) row[@"action_name"] = dict[@"action_name"];
                        if (dict[@"service"]) row[@"service"] = dict[@"service"];
                        if ([dict[@"service_data"] isKindOfClass:[NSDictionary class]]) row[@"service_data"] = dict[@"service_data"];
                        [orderedRows addObject:[row copy]];
                    } else if ([rowType isEqualToString:@"buttons"]) {
                        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithObject:@"buttons" forKey:@"row_type"];
                        if ([dict[@"entities"] isKindOfClass:[NSArray class]]) row[@"entities"] = dict[@"entities"];
                        [orderedRows addObject:[row copy]];
                    } else if ([rowType isEqualToString:@"conditional"]) {
                        NSMutableDictionary *row = [NSMutableDictionary dictionaryWithObject:@"conditional" forKey:@"row_type"];
                        if ([dict[@"conditions"] isKindOfClass:[NSArray class]]) row[@"conditions"] = dict[@"conditions"];
                        if ([dict[@"row"] isKindOfClass:[NSDictionary class]]) row[@"row"] = dict[@"row"];
                        [orderedRows addObject:[row copy]];
                    } else if (dict[@"entity"]) {
                        [orderedRows addObject:@{@"entity": dict[@"entity"]}];
                    }
                }
            }
            // Only store if there are special rows (otherwise standard entityIds order is fine)
            BOOL hasSpecialRows = NO;
            for (NSDictionary *row in orderedRows) {
                if (row[@"row_type"]) { hasSpecialRows = YES; break; }
            }
            if (hasSpecialRows) {
                NSMutableDictionary *earlyProps = section.customProperties
                    ? [section.customProperties mutableCopy]
                    : [NSMutableDictionary dictionary];
                earlyProps[@"orderedRows"] = [orderedRows copy];
                section.customProperties = [earlyProps copy];
            }
        }
        if ([rawEntities isKindOfClass:[NSArray class]]) {
            NSMutableDictionary *entityRowConfigs = [NSMutableDictionary dictionary];
            for (id entry in rawEntities) {
                if (![entry isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *dict = (NSDictionary *)entry;
                NSString *eid = dict[@"entity"];
                if (!eid) continue;
                NSMutableDictionary *rowCfg = [NSMutableDictionary dictionary];
                // Action configs
                for (NSString *key in @[@"tap_action", @"hold_action", @"double_tap_action"]) {
                    if ([dict[key] isKindOfClass:[NSDictionary class]]) {
                        rowCfg[key] = dict[key];
                    }
                }
                // Display configs
                if ([dict[@"secondary_info"] isKindOfClass:[NSString class]]) {
                    rowCfg[@"secondary_info"] = dict[@"secondary_info"];
                }
                if ([dict[@"format"] isKindOfClass:[NSString class]]) {
                    rowCfg[@"format"] = dict[@"format"];
                }
                if ([dict[@"attribute"] isKindOfClass:[NSString class]]) {
                    rowCfg[@"attribute"] = dict[@"attribute"];
                }
                if ([dict[@"state_color"] isKindOfClass:[NSNumber class]]) {
                    rowCfg[@"state_color"] = dict[@"state_color"];
                }
                if (rowCfg.count > 0) {
                    entityRowConfigs[eid] = [rowCfg copy];
                }
            }
            if (entityRowConfigs.count > 0) {
                NSMutableDictionary *props = section.customProperties
                    ? [section.customProperties mutableCopy]
                    : [NSMutableDictionary dictionary];
                props[@"entityRowConfigs"] = [entityRowConfigs copy];
                section.customProperties = [props copy];
            }
        }
        NSMutableDictionary *props = section.customProperties
            ? [section.customProperties mutableCopy]
            : [NSMutableDictionary dictionary];
        BOOL changed = NO;

        id toggle = card[@"show_header_toggle"];
        if ([toggle isKindOfClass:[NSNumber class]]) {
            props[@"showHeaderToggle"] = toggle;
            changed = YES;
        }

        id stateColor = card[@"state_color"];
        if ([stateColor isKindOfClass:[NSNumber class]]) {
            props[@"state_color"] = stateColor;
            changed = YES;
        }

        // Scene chip metadata (from HAStrategyResolver-generated cards)
        NSArray *sceneIds = card[@"scene_entity_ids"];
        if ([sceneIds isKindOfClass:[NSArray class]] && [(NSArray *)sceneIds count] > 0) {
            props[@"sceneEntityIds"] = sceneIds;
            changed = YES;
        }
        NSDictionary *sceneChipNames = card[@"scene_chip_names"];
        if ([sceneChipNames isKindOfClass:[NSDictionary class]] && [(NSDictionary *)sceneChipNames count] > 0) {
            props[@"sceneChipNames"] = sceneChipNames;
            changed = YES;
        }

        if (changed) section.customProperties = [props copy];
    }

    if (isComposite && entityIds.count > 0) {
        HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
        item.entityId    = entityIds.firstObject;
        item.cardType    = compositeType;
        item.columnSpan  = cardColumnSpan;
        item.rowSpan     = cardRowSpan;
        item.fallbackCardType = fallbackCardType;

        // Glance card: store card-level display settings on the item
        if ([compositeType isEqualToString:@"glance"]) {
            NSMutableDictionary *props = [NSMutableDictionary dictionary];
            if (card[@"title"])       props[@"glance_title"] = card[@"title"];
            if (card[@"columns"])     props[@"columns"]      = card[@"columns"];
            if (card[@"show_name"])   props[@"show_name"]    = card[@"show_name"];
            if (card[@"show_state"])  props[@"show_state"]   = card[@"show_state"];
            if (card[@"show_icon"])   props[@"show_icon"]    = card[@"show_icon"];
            if (card[@"state_color"]) props[@"state_color"]  = card[@"state_color"];
            // Action configs
            for (NSString *actionKey in @[@"tap_action", @"hold_action", @"double_tap_action"]) {
                if ([card[actionKey] isKindOfClass:[NSDictionary class]]) {
                    props[actionKey] = card[actionKey];
                }
            }
            if (props.count > 0) item.customProperties = [props copy];
        }

        section.items = @[item];
        [allItems addObject:item];
    } else {
        // Standard: one item per entity
        NSMutableArray<HADashboardConfigItem *> *sectionItems = [NSMutableArray arrayWithCapacity:extracted.count];
        for (NSUInteger i = 0; i < extracted.count; i++) {
            NSDictionary *entry = extracted[i];
            HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
            item.entityId    = entry[@"entity_id"];
            // Resolve display name. Both the per-entity "name" and the card-level
            // "name" may be a plain string or an entity-name-config object/array
            // (e.g. {"type": "area"} or [{"type": "area"}, {"type": "entity"}]);
            // the shared resolver trims strings and resolves configs via the
            // registry, degrading to nil for unresolved/unknown values so
            // display falls back to the entity's own display name.
            NSString *entryName = [HAEntityNameResolver resolveNameValue:entry[@"name"]
                                                                forEntityId:item.entityId
                                                                    context:nameContext];
            NSString *cardName = [HAEntityNameResolver resolveNameValue:card[@"name"]
                                                               forEntityId:item.entityId
                                                                   context:nameContext];
            // sectionTitle (from grid heading) takes priority for single-entity cards
            if (sectionTitle.length > 0 && extracted.count == 1) {
                item.displayName = sectionTitle;
                // Store heading icon for the cell to render above the card
                NSMutableDictionary *props = [NSMutableDictionary dictionaryWithDictionary:item.customProperties ?: @{}];
                if (sectionIcon) {
                    props[@"headingIcon"] = sectionIcon;
                }
                // Preserve card-level name override when heading claims displayName
                if (entryName.length > 0) {
                    props[@"nameOverride"] = entryName;
                } else if (cardName.length > 0) {
                    props[@"nameOverride"] = cardName;
                }
                if (props.count > 0) item.customProperties = [props copy];
            } else if (entryName.length > 0) {
                item.displayName = entryName;
            } else if (cardName.length > 0) {
                item.displayName = cardName;
            }
            item.cardType = cardType;
            // HA "sensor" card with graph: line → render as graph card
            if ([cardType isEqualToString:@"sensor"] && [card[@"graph"] isKindOfClass:[NSString class]]) {
                item.cardType = @"graph";
            }
            item.columnSpan  = cardColumnSpan;
            item.rowSpan     = cardRowSpan;
            item.fallbackCardType = fallbackCardType;

            // Extract custom properties from the card config (merge with existing, e.g. headingIcon)
            NSMutableDictionary *props = [NSMutableDictionary dictionaryWithDictionary:item.customProperties ?: @{}];
            NSDictionary *dimensions = card[@"dimensions"];
            if ([dimensions isKindOfClass:[NSDictionary class]]) {
                if (dimensions[@"height"]) props[@"height"] = dimensions[@"height"];
                if (dimensions[@"aspect_ratio"]) props[@"aspect_ratio"] = dimensions[@"aspect_ratio"];
            }
            if (card[@"aspect_ratio"]) props[@"aspect_ratio"] = card[@"aspect_ratio"];
            // Button card icon height (e.g. "36px")
            if ([card[@"icon_height"] isKindOfClass:[NSString class]]) {
                props[@"icon_height"] = card[@"icon_height"];
            }
            // Thermostat: show_current_as_primary
            if (card[@"show_current_as_primary"]) props[@"show_current_as_primary"] = card[@"show_current_as_primary"];

            // Card-level icon override (tile, button, and other card types)
            if ([card[@"icon"] isKindOfClass:[NSString class]]) props[@"icon"] = card[@"icon"];
            // Card-level color override
            if ([card[@"color"] isKindOfClass:[NSString class]]) props[@"color"] = card[@"color"];
            // Button/tile card visibility flags — always set if present in card config.
            // JSON false → @NO (a valid NSNumber, not nil).
            for (NSString *visKey in @[@"show_name", @"show_state", @"show_icon", @"hide_state",
                                       @"show_entity_picture", @"vertical"]) {
                id val = card[visKey];
                if (val) props[visKey] = val;
            }
            // Tile card: state_content (string or array of strings)
            id stateContent = card[@"state_content"];
            if (stateContent) props[@"state_content"] = stateContent;
            // Timestamp rendering (HA TimestampRenderingFormat: string or {type, style})
            if (card[@"time_format"]) props[@"time_format"] = card[@"time_format"];
            // HA renders a configured string name verbatim, so a blank one
            // (e.g. name: ' ') hides the name instead of falling back to the
            // friendly name the resolver returns for it (issue #22).
            id rawName = entry[@"name"] ?: card[@"name"];
            if ([rawName isKindOfClass:[NSString class]] &&
                [(NSString *)rawName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length == 0) {
                props[@"name_blank"] = @YES;
            }
            // Tile/entity card: attribute display override
            if ([card[@"attribute"] isKindOfClass:[NSString class]]) props[@"attribute"] = card[@"attribute"];
            // Entity/statistic card: state_color, unit, stat_type
            if ([card[@"state_color"] isKindOfClass:[NSNumber class]]) props[@"state_color"] = card[@"state_color"];
            if ([card[@"unit"] isKindOfClass:[NSString class]]) props[@"unit"] = card[@"unit"];
            if ([card[@"stat_type"] isKindOfClass:[NSString class]]) props[@"stat_type"] = card[@"stat_type"];

            // Clock-weather card: extract sensor overrides and display config
            if ([cardType containsString:@"clock-weather"]) {
                if (card[@"temperature_sensor"]) props[@"temperature_sensor"] = card[@"temperature_sensor"];
                if (card[@"humidity_sensor"])    props[@"humidity_sensor"]    = card[@"humidity_sensor"];
                if (card[@"forecast_rows"])      props[@"forecast_rows"]      = card[@"forecast_rows"];
                if (card[@"time_format"])        props[@"time_format"]        = card[@"time_format"];
                if (card[@"date_pattern"])       props[@"date_pattern"]       = card[@"date_pattern"];
                if (card[@"locale"])             props[@"locale"]             = card[@"locale"];
            }

            // Weather-forecast card: show_current/show_forecast toggle which
            // sections the cell renders (both default true in HA); forecast_type/
            // forecast_slots/secondary_info_attribute/round_temperature are
            // forwarded to the weather cell and its forecast fetch. Stored
            // whenever present (including explicit false) so the cell can tell
            // "unset" (default true) apart from "explicitly false".
            if ([cardType isEqualToString:@"weather-forecast"]) {
                if (card[@"show_current"] != nil) props[@"show_current"] = card[@"show_current"];
                if (card[@"show_forecast"] != nil) props[@"show_forecast"] = card[@"show_forecast"];
                if ([card[@"forecast_type"] isKindOfClass:[NSString class]]) props[@"forecast_type"] = card[@"forecast_type"];
                if ([card[@"forecast_slots"] isKindOfClass:[NSNumber class]]) props[@"forecast_slots"] = card[@"forecast_slots"];
                if ([card[@"secondary_info_attribute"] isKindOfClass:[NSString class]]) props[@"secondary_info_attribute"] = card[@"secondary_info_attribute"];
                if ([card[@"round_temperature"] isKindOfClass:[NSNumber class]]) props[@"round_temperature"] = card[@"round_temperature"];
            }

            // Calendar card: extract initial_view configuration
            if ([cardType isEqualToString:@"calendar"]) {
                if ([card[@"initial_view"] isKindOfClass:[NSString class]]) {
                    props[@"initial_view"] = card[@"initial_view"];
                }
            }

            // Camera overlay elements: extract entity IDs and tap actions from "elements" array
            // Used by custom:advanced-camera-card and similar camera card types
            if ([cardType hasPrefix:@"custom:"] && [cardType containsString:@"camera"]) {
                NSArray *elements = card[@"elements"];
                if ([elements isKindOfClass:[NSArray class]] && elements.count > 0) {
                    NSMutableArray *overlayElements = [NSMutableArray arrayWithCapacity:elements.count];
                    for (NSDictionary *elem in elements) {
                        if (![elem isKindOfClass:[NSDictionary class]]) continue;
                        NSMutableDictionary *overlayEntry = [NSMutableDictionary dictionary];
                        // Entity (optional — some elements are icon-only with call-service)
                        NSString *elemEntity = elem[@"entity"];
                        if ([elemEntity isKindOfClass:[NSString class]] && elemEntity.length > 0) {
                            overlayEntry[@"entity_id"] = elemEntity;
                        }
                        // Icon override from card config (takes precedence over entity icon)
                        NSString *elemIcon = elem[@"icon"];
                        if ([elemIcon isKindOfClass:[NSString class]] && elemIcon.length > 0) {
                            overlayEntry[@"icon"] = elemIcon;
                        }
                        // Tap action
                        NSDictionary *tapAction = elem[@"tap_action"];
                        if ([tapAction isKindOfClass:[NSDictionary class]]) {
                            NSString *action = tapAction[@"action"];
                            if ([action isKindOfClass:[NSString class]] && action.length > 0) {
                                overlayEntry[@"tap_action"] = action;
                            }
                            // Preserve full tap action for call-service
                            overlayEntry[@"tap_action_config"] = tapAction;
                        }
                        // Include element if it has entity OR icon (don't skip icon-only elements)
                        if (overlayEntry[@"entity_id"] || overlayEntry[@"icon"]) {
                            [overlayElements addObject:[overlayEntry copy]];
                        }
                    }
                    if (overlayElements.count > 0) {
                        props[@"overlayElements"] = [overlayElements copy];
                    }
                }
            }

            // Vacuum card: extract configured commands and layout
            if ([cardType containsString:@"vacuum"]) {
                NSArray *commands = card[@"commands"];
                if ([commands isKindOfClass:[NSArray class]] && commands.count > 0) {
                    props[@"commands"] = commands;
                }
                if (card[@"icon_animation"]) props[@"icon_animation"] = card[@"icon_animation"];
                if (card[@"layout"]) props[@"layout"] = card[@"layout"];
            }

            // Gauge card: extract min, max, unit, severity, needle
            if ([cardType isEqualToString:@"gauge"]) {
                if ([card[@"min"] isKindOfClass:[NSNumber class]]) props[@"gauge_min"] = card[@"min"];
                if ([card[@"max"] isKindOfClass:[NSNumber class]]) props[@"gauge_max"] = card[@"max"];
                if ([card[@"unit"] isKindOfClass:[NSString class]]) props[@"unit"] = card[@"unit"];
                if ([card[@"needle"] isKindOfClass:[NSNumber class]]) props[@"needle"] = card[@"needle"];
                // Severity: HA supports both array format [{from,to,color},...] and
                // dictionary format {green: 0, yellow: 35, red: 85} where keys are
                // colors and values are the starting threshold for that color.
                id severity = card[@"severity"];
                if ([severity isKindOfClass:[NSArray class]] && [(NSArray *)severity count] > 0) {
                    props[@"severity"] = severity;
                } else if ([severity isKindOfClass:[NSDictionary class]] && [(NSDictionary *)severity count] > 0) {
                    // Convert dict format to sorted array format: [{from, to, color}, ...]
                    NSDictionary *severityDict = (NSDictionary *)severity;
                    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:severityDict.count];
                    for (NSString *color in severityDict) {
                        double threshold = [severityDict[color] doubleValue];
                        [entries addObject:@{@"color": color, @"threshold": @(threshold)}];
                    }
                    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                        return [a[@"threshold"] compare:b[@"threshold"]];
                    }];
                    // Build from/to ranges
                    double gaugeMax = [card[@"max"] isKindOfClass:[NSNumber class]] ? [card[@"max"] doubleValue] : 100.0;
                    NSMutableArray *ranges = [NSMutableArray arrayWithCapacity:entries.count];
                    for (NSUInteger i = 0; i < entries.count; i++) {
                        double from = [entries[i][@"threshold"] doubleValue];
                        double to = (i + 1 < entries.count) ? [entries[i + 1][@"threshold"] doubleValue] : gaugeMax;
                        [ranges addObject:@{@"from": @(from), @"to": @(to), @"color": entries[i][@"color"]}];
                    }
                    props[@"severity"] = ranges;
                }
                // Segments: newer HA gauge format [{from,to,color,label},...] — stored as severity
                NSArray *segments = card[@"segments"];
                if ([segments isKindOfClass:[NSArray class]] && segments.count > 0 && !props[@"severity"]) {
                    props[@"severity"] = segments; // same format, compatible with severity rendering
                }
            }

            // Tile card features (brightness slider, cover buttons, etc.)
            NSArray *features = card[@"features"];
            if ([features isKindOfClass:[NSArray class]] && features.count > 0) {
                props[@"features"] = features;
            }
            NSString *featuresPosition = card[@"features_position"];
            if ([featuresPosition isKindOfClass:[NSString class]]) {
                props[@"features_position"] = featuresPosition;
            }

            // Tap/hold/double-tap action configs (all card types)
            for (NSString *actionKey in @[@"tap_action", @"hold_action", @"double_tap_action",
                                          @"icon_tap_action", @"icon_hold_action", @"icon_double_tap_action"]) {
                NSDictionary *actionDict = card[actionKey];
                if ([actionDict isKindOfClass:[NSDictionary class]]) {
                    props[actionKey] = actionDict;
                }
            }

            if (props.count > 0) item.customProperties = [props copy];

            [sectionItems addObject:item];
        }
        section.items = [sectionItems copy];
        [allItems addObjectsFromArray:sectionItems];
    }

    [sections addObject:section];
}

#pragma mark - Sections Grid Sizing

+ (NSDictionary<NSString *, id> *)haGridOptionsForCard:(NSDictionary *)card {
    if (![card isKindOfClass:[NSDictionary class]]) return @{};
    NSString *type = HASafeDictStringOrNil(card, @"type");
    if (type.length == 0) return @{};

    // Each entry ports that card's getGridOptions() from home-assistant/frontend
    // src/panels/lovelace/cards/hui-<type>-card.ts. Cards HA gives no
    // getGridOptions() (gauge, glance, light, media-control, markdown, picture*,
    // alarm-panel, plant-status, todo-list, stacks, grid, conditional, …) have
    // no minimum or maximum size and fall through to the empty dictionary.
    BOOL vertical = HASafeDictBool(card, @"vertical", NO);
    NSUInteger featureCount = HASafeDictArrayOrNil(card, @"features").count;
    NSString *featurePosition = vertical ? @"bottom" : (HASafeDictStringOrNil(card, @"features_position") ?: @"bottom");
    BOOL inlineFeatures = featureCount > 0 && [featurePosition isEqualToString:@"inline"];

    if ([type isEqualToString:@"tile"]) {
        NSInteger minColumns = inlineFeatures ? 12 : 6;
        NSInteger rows = 1 + (featureCount > 0 ? HACardFeatureRows(featureCount, featurePosition) : 0);
        if (vertical) {
            rows++;
            minColumns = 3;
        }
        return @{@"columns": @6, @"rows": @(rows), @"min_columns": @(minColumns), @"min_rows": @(rows)};
    }
    if ([type isEqualToString:@"area"]) {
        NSInteger columns = inlineFeatures ? 12 : 6;
        NSInteger minColumns = columns;
        NSInteger rows = 1 + (featureCount > 0 ? HACardFeatureRows(featureCount, featurePosition) : 0);
        if (vertical) {
            rows++;
            minColumns = 3;
        }
        if (![HASafeDictStringOrNil(card, @"display_type") isEqualToString:@"compact"]) {
            rows += inlineFeatures ? 3 : 2;
        }
        return @{@"columns": @(columns), @"rows": @(rows), @"min_columns": @(minColumns), @"min_rows": @(rows)};
    }
    if ([type isEqualToString:@"button"]) {
        // hui-button-card setConfig defaults show_icon and show_name to true.
        BOOL showIcon = HASafeDictBool(card, @"show_icon", YES);
        BOOL showName = HASafeDictBool(card, @"show_name", YES);
        BOOL showState = HASafeDictBool(card, @"show_state", NO);
        if (showIcon && (showName || showState)) {
            return @{@"columns": @6, @"rows": @2, @"min_columns": @2, @"min_rows": @2};
        }
        return @{@"columns": @3, @"rows": @1, @"min_columns": @2, @"min_rows": @1};
    }
    if ([type isEqualToString:@"entity"] || [type isEqualToString:@"sensor"] ||
        [type isEqualToString:@"statistic"]) {
        return @{@"columns": @6, @"rows": @2, @"min_columns": @6, @"min_rows": @2};
    }
    if ([type isEqualToString:@"entities"]) {
        return @{@"columns": @12, @"rows": @"auto", @"min_columns": @3};
    }
    if ([type isEqualToString:@"thermostat"] || [type isEqualToString:@"humidifier"]) {
        NSInteger featureHeight = (NSInteger)ceil(featureCount * 2.0 / 3.0);
        return @{@"columns": @12, @"rows": @(5 + featureHeight), @"min_columns": @6, @"min_rows": @(2 + featureHeight)};
    }
    if ([type isEqualToString:@"weather-forecast"]) {
        BOOL showCurrent = HASafeDictBool(card, @"show_current", YES);
        BOOL showForecast = HASafeDictBool(card, @"show_forecast", YES);
        NSInteger rows = 1, minRows = 1;
        if (showCurrent) { rows++; minRows++; }
        if (showForecast) {
            rows++; minRows++;
            if ([HASafeDictStringOrNil(card, @"forecast_type") isEqualToString:@"daily"]) rows++;
        }
        return @{@"columns": @12, @"rows": @(rows),
                 @"min_columns": @(showCurrent && showForecast ? 5 : 4), @"min_rows": @(minRows)};
    }
    if ([type isEqualToString:@"clock"]) {
        BOOL hasTitle = HASafeDictStringOrNil(card, @"title").length > 0;
        NSString *size = HASafeDictStringOrNil(card, @"clock_size");
        if ([HASafeDictStringOrNil(card, @"clock_style") isEqualToString:@"analog"]) {
            if ([size isEqualToString:@"medium"]) {
                return @{@"columns": @6, @"rows": @3, @"min_columns": @5, @"min_rows": @(hasTitle ? 4 : 3)};
            }
            if ([size isEqualToString:@"large"]) {
                return @{@"columns": @6, @"rows": @4, @"min_columns": @6, @"min_rows": @(hasTitle ? 5 : 4)};
            }
            return @{@"columns": @6, @"rows": @2, @"min_columns": @2, @"min_rows": @(hasTitle ? 3 : 2)};
        }
        if ([size isEqualToString:@"medium"]) {
            return @{@"columns": @6, @"rows": @2, @"min_columns": @4, @"min_rows": @(hasTitle ? 2 : 1), @"max_rows": @4};
        }
        if ([size isEqualToString:@"large"]) {
            return @{@"columns": @6, @"rows": @2, @"min_columns": @6, @"min_rows": @2, @"max_rows": @4};
        }
        return @{@"columns": @6, @"rows": @1, @"min_columns": @3, @"min_rows": @1, @"max_rows": @4};
    }
    if ([type isEqualToString:@"heading"]) {
        return @{@"columns": @"full", @"rows": @"auto", @"min_columns": @3};
    }
    if ([type isEqualToString:@"calendar"]) {
        return @{@"columns": @12, @"rows": @6, @"min_columns": @4, @"min_rows": @4};
    }
    if ([type isEqualToString:@"logbook"]) {
        BOOL hasTitle = HASafeDictStringOrNil(card, @"title").length > 0;
        return @{@"columns": @12, @"rows": @6, @"min_columns": @6, @"min_rows": @(hasTitle ? 4 : 3)};
    }
    if ([type isEqualToString:@"history-graph"]) {
        return @{@"columns": @12, @"min_columns": @6, @"min_rows": @2};
    }
    if ([type isEqualToString:@"statistics-graph"]) {
        return @{@"columns": @12, @"min_columns": @6, @"min_rows": @3};
    }
    if ([type isEqualToString:@"map"]) {
        return @{@"columns": @"full", @"rows": @4, @"min_columns": @6, @"min_rows": @2};
    }
    return @{};
}

+ (NSDictionary<NSString *, id> *)configGridOptionsForCard:(NSDictionary *)card {
    if (![card isKindOfClass:[NSDictionary class]]) return @{};
    NSDictionary *gridOptions = HASafeDictDictOrNil(card, @"grid_options");
    if (gridOptions) return gridOptions;
    NSDictionary *layoutOptions = HASafeDictDictOrNil(card, @"layout_options");
    if (!layoutOptions) return @{};

    NSMutableDictionary *migrated = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSString *> *columnKeys = @{@"grid_columns": @"columns",
                                                         @"grid_min_columns": @"min_columns",
                                                         @"grid_max_columns": @"max_columns"};
    for (NSString *legacyKey in columnKeys) {
        id value = layoutOptions[legacyKey];
        if ([value isKindOfClass:[NSNumber class]]) {
            migrated[columnKeys[legacyKey]] = @([value integerValue] * kHALayoutOptionsColumnMultiplier);
        } else if (value && value != [NSNull null]) {
            migrated[columnKeys[legacyKey]] = value; // strings ("full") pass through unscaled
        }
    }
    NSDictionary<NSString *, NSString *> *rowKeys = @{@"grid_rows": @"rows",
                                                      @"grid_min_rows": @"min_rows",
                                                      @"grid_max_rows": @"max_rows"};
    for (NSString *legacyKey in rowKeys) {
        id value = layoutOptions[legacyKey];
        if (value && value != [NSNull null]) migrated[rowKeys[legacyKey]] = value;
    }
    return [migrated copy];
}

/// hui-card getGridOptions(): the card element's options overlaid with the
/// card config's own (grid_options or migrated layout_options).
+ (NSDictionary<NSString *, id> *)_mergedGridOptionsForCard:(NSDictionary *)card {
    NSMutableDictionary *merged = [[self haGridOptionsForCard:card] mutableCopy];
    [merged addEntriesFromDictionary:[self configGridOptionsForCard:card]];
    return merged;
}

/// HA computeCardGridSize() for a card placed directly on a sections-view
/// section grid of `gridColumns` columns (12 × column_span): numeric columns
/// clamp to [min_columns, max_columns] and then to the section grid; explicit
/// rows clamp to [min_rows, max_rows]. "full" columns and auto rows (0) are
/// left alone.
+ (void)_clampSectionGridSizeForCard:(NSDictionary *)card
                         gridColumns:(NSInteger)gridColumns
                          columnSpan:(NSInteger *)columnSpan
                             rowSpan:(NSInteger *)rowSpan {
    NSDictionary *merged = [self _mergedGridOptionsForCard:card];
    id configuredColumns = [self configGridOptionsForCard:card][@"columns"];
    BOOL fullWidth = [configuredColumns isKindOfClass:[NSString class]] &&
                     [[configuredColumns lowercaseString] isEqualToString:@"full"];
    if (!fullWidth && *columnSpan > 0) {
        *columnSpan = HAGridConditionalClamp(*columnSpan, merged[@"min_columns"], merged[@"max_columns"]);
    }
    *columnSpan = MAX(1, MIN(*columnSpan, MAX(gridColumns, kHASectionGridColumns)));
    if (*rowSpan > 0) {
        *rowSpan = MAX(1, HAGridConditionalClamp(*rowSpan, merged[@"min_rows"], merged[@"max_rows"]));
    }
}

#pragma mark - Clock Card

/// Copies the built-in `clock` card's config onto a single entity-less item
/// for HAClockCardCell, and applies hui-clock-card's getGridOptions() sizing
/// in sections views.
+ (void)_addClockCard:(NSDictionary *)card
         headingTitle:(NSString *)headingTitle
          sectionIcon:(NSString *)sectionIcon
           columnSpan:(NSInteger)columnSpan
              rowSpan:(NSInteger)rowSpan
       sectionGridColumns:(NSInteger)sectionGridColumns
             sections:(NSMutableArray<HADashboardConfigSection *> *)sections
             allItems:(NSMutableArray<HADashboardConfigItem *> *)allItems {
    NSMutableDictionary *props = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"clock_style", @"clock_size", @"seconds_motion", @"time_zone", @"ticks", @"face_style"]) {
        if ([card[key] isKindOfClass:[NSString class]]) props[key] = card[key];
    }
    for (NSString *key in @[@"show_seconds", @"no_background", @"border"]) {
        if ([card[key] isKindOfClass:[NSNumber class]]) props[key] = card[key];
    }
    // TimeFormat is "language" | "system" | "12" | "24"; YAML may hand us 12/24 as numbers.
    if ([card[@"time_format"] isKindOfClass:[NSString class]] || [card[@"time_format"] isKindOfClass:[NSNumber class]]) {
        props[@"time_format"] = card[@"time_format"];
    }
    if ([card[@"date_format"] isKindOfClass:[NSArray class]]) props[@"date_format"] = card[@"date_format"];
    NSString *title = HASafeDictStringOrNil(card, @"title");
    if (title) props[@"clock_title"] = title;

    // A grid heading (not the clock's own title) uses the embedded headingIcon
    // mechanism, exactly like the other card types.
    BOOL isGridHeading = headingTitle.length > 0 && ![headingTitle isEqualToString:title];
    HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
    item.cardType = @"clock";
    if (isGridHeading && sectionIcon.length > 0) {
        item.displayName = headingTitle;
        props[@"headingIcon"] = sectionIcon;
    }

    item.columnSpan = columnSpan > 0 ? columnSpan : 12;
    item.rowSpan = rowSpan;
    if (sectionGridColumns > 0) {
        // The clock has no intrinsic height: in sections views it takes
        // hui-clock-card getGridOptions() rows when none are configured, and
        // always clamps them to [min_rows, max_rows] — also inside a grid
        // card. Columns were already clamped by the shared sections sizing.
        // Classic (masonry) views size the clock to its content.
        NSDictionary *gridOptions = [self _mergedGridOptionsForCard:card];
        NSInteger rows = rowSpan > 0 ? rowSpan : HAGridIntegerValue(gridOptions[@"rows"]);
        if (rows > 0) {
            item.rowSpan = MAX(1, HAGridConditionalClamp(rows, gridOptions[@"min_rows"], gridOptions[@"max_rows"]));
        }
    }
    item.customProperties = [props copy];

    HADashboardConfigSection *section = [[HADashboardConfigSection alloc] init];
    section.title = isGridHeading ? headingTitle : nil;
    section.cardType = @"clock";
    section.icon = sectionIcon;
    section.entityIds = @[];
    section.items = @[item];
    [sections addObject:section];
    [allItems addObject:item];
}

#pragma mark - Entity-less Button Card

/// hui-button-card with no `entity`: copies its display and action config onto
/// a single entity-less item (cardType "button"). Without an entity HA shows
/// only a plain string `name` (a name-config object resolves against an empty
/// state object to nothing), the configured icon (none → no icon) and never a
/// state. Sizing was already resolved by the shared grid_options path, which
/// includes hui-button-card's getGridOptions() in sections views.
+ (void)_addEntitylessButtonCard:(NSDictionary *)card
                    headingTitle:(NSString *)headingTitle
                     sectionIcon:(NSString *)sectionIcon
                      columnSpan:(NSInteger)columnSpan
                         rowSpan:(NSInteger)rowSpan
                        sections:(NSMutableArray<HADashboardConfigSection *> *)sections
                        allItems:(NSMutableArray<HADashboardConfigItem *> *)allItems {
    NSMutableDictionary *props = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"icon", @"color", @"icon_height"]) {
        if ([card[key] isKindOfClass:[NSString class]]) props[key] = card[key];
    }
    for (NSString *key in @[@"show_name", @"show_icon", @"show_state"]) {
        if ([card[key] isKindOfClass:[NSNumber class]]) props[key] = card[key];
    }
    for (NSString *key in @[@"tap_action", @"hold_action", @"double_tap_action"]) {
        if ([card[key] isKindOfClass:[NSDictionary class]]) props[key] = card[key];
    }

    NSString *name = [card[@"name"] isKindOfClass:[NSString class]] ? card[@"name"] : nil;
    NSString *trimmedName = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // HA renders a configured string name verbatim, so a blank one hides it.
    if (name && trimmedName.length == 0) props[@"name_blank"] = @YES;

    HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
    item.cardType = @"button";
    // A grid heading uses the embedded headingIcon mechanism, exactly like the
    // entity cards: displayName carries the heading, the card name rides along.
    BOOL isGridHeading = headingTitle.length > 0;
    if (isGridHeading && sectionIcon.length > 0) {
        item.displayName = headingTitle;
        props[@"headingIcon"] = sectionIcon;
        if (trimmedName.length > 0) props[@"nameOverride"] = trimmedName;
    } else if (trimmedName.length > 0) {
        item.displayName = trimmedName;
    }
    item.columnSpan = columnSpan > 0 ? columnSpan : 12;
    item.rowSpan = rowSpan;
    item.customProperties = [props copy];

    HADashboardConfigSection *section = [[HADashboardConfigSection alloc] init];
    section.title = isGridHeading ? headingTitle : nil;
    section.cardType = @"button";
    section.icon = sectionIcon;
    section.entityIds = @[];
    section.items = @[item];
    [sections addObject:section];
    [allItems addObject:item];
}

#pragma mark - Unsupported Card Placeholder

/// HA built-in card types that are legitimately entity-less by design (a static
/// image, a webpage embed, HA-managed list cards with their own internal
/// state). Reaching the drop point with zero entities for one of these is
/// normal configuration, not an unsupported card — stay silent exactly like
/// before this feature existed. (Entity-less button cards never get here:
/// they render as their own item, see _addEntitylessButtonCard:.)
+ (NSSet<NSString *> *)_entityOptionalCardTypes {
    static NSSet<NSString *> *types = nil;
    if (!types) {
        types = [NSSet setWithArray:@[@"picture", @"iframe",
                                       @"shopping-list", @"todo-list"]];
    }
    return types;
}

+ (BOOL)isNativelySupportedCustomCardType:(NSString *)cardType {
    if (![cardType isKindOfClass:[NSString class]] || ![cardType hasPrefix:@"custom:"]) return NO;
    // Mirrors the containsString:/isEqualToString: checks used throughout this
    // file to route specific custom:* card types to dedicated rendering —
    // keep this list in sync whenever one of those checks changes.
    if ([cardType containsString:@"camera"]) return YES;             // custom:advanced-camera-card, etc.
    if ([cardType containsString:@"mini-graph"]) return YES;         // custom:mini-graph-card
    if ([cardType containsString:@"badge"]) return YES;              // custom:badge-card
    if ([cardType isEqualToString:@"custom:mushroom-chips-card"]) return YES;
    if ([cardType containsString:@"clock-weather"]) return YES;      // custom:clock-weather-card
    return NO;
}

/// A grid/stack container with no (or no usable) child cards is an empty
/// layout wrapper, not an unsupported card type — nothing was dropped, there
/// was simply nothing there. Don't placeholder it.
+ (BOOL)_isEmptyContainerCard:(NSDictionary *)card type:(NSString *)cardType {
    if (![cardType isEqualToString:@"grid"] &&
        ![cardType isEqualToString:@"horizontal-stack"] &&
        ![cardType isEqualToString:@"vertical-stack"]) {
        return NO;
    }
    NSArray *subCards = card[@"cards"];
    return ![subCards isKindOfClass:[NSArray class]] || subCards.count == 0;
}

/// Called when a card's "type" produced zero usable entities and would
/// otherwise vanish silently (unknown type, unmapped custom:* card, or a
/// partially-supported custom card built entirely of sub-items this parser
/// doesn't read, e.g. a mushroom-chips card made only of template/action
/// chips). Logs the type once per dashboard load and, when the "Show
/// Unsupported Cards" toggle is enabled, emits a placeholder item so the
/// layout keeps its slot instead of silently shrinking.
+ (void)_handleUnsupportedCard:(NSDictionary *)card
                           path:(NSString *)cardPath
                   sectionTitle:(NSString *)sectionTitle
                    sectionIcon:(NSString *)sectionIcon
                     columnSpan:(NSInteger)columnSpan
                        rowSpan:(NSInteger)rowSpan
                       sections:(NSMutableArray<HADashboardConfigSection *> *)sections
                       allItems:(NSMutableArray<HADashboardConfigItem *> *)allItems {
    NSString *cardType = [card[@"type"] isKindOfClass:[NSString class]] ? card[@"type"] : @"(missing type)";

    // Known, intentionally entity-less built-in cards: not unsupported.
    if ([[self _entityOptionalCardTypes] containsObject:cardType]) return;
    // Empty grid/stack container: nothing was actually dropped.
    if ([self _isEmptyContainerCard:card type:cardType]) return;

    if ([self _logUnsupportedCardTypeOnce:cardType]) {
        HALogW(@"parser", @"Unsupported card type \"%@\" at %@ — entities card dropped it; showing placeholder if enabled", cardType, cardPath ?: @"?");
    }

    if (![self showUnsupportedCardsEnabled]) return; // today's silent-skip behaviour

    HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
    item.cardType = HAUnsupportedCardType;
    item.columnSpan = columnSpan > 0 ? columnSpan : 12;
    item.rowSpan = rowSpan;
    item.displayName = sectionTitle;

    NSMutableDictionary *props = [NSMutableDictionary dictionary];
    props[HAUnsupportedCardTypeKey] = cardType;
    props[@"unsupportedCardPath"] = cardPath ?: @"";
    // Support the heading-icon mechanism (CLAUDE.md): when this placeholder is
    // the first content card inside a grid-with-heading, sectionTitle/sectionIcon
    // carry the heading text/icon exactly like any other card type does.
    if (sectionTitle.length > 0 && sectionIcon.length > 0) {
        props[@"headingIcon"] = sectionIcon;
    }
    item.customProperties = [props copy];

    HADashboardConfigSection *section = [[HADashboardConfigSection alloc] init];
    section.title = sectionTitle;
    section.cardType = HAUnsupportedCardType;
    section.icon = sectionIcon;
    section.entityIds = @[];
    section.items = @[item];

    [sections addObject:section];
    [allItems addObject:item];
}

+ (NSArray<NSDictionary *> *)extractEntitiesFromCard:(NSDictionary *)card {
    if (!card || ![card isKindOfClass:[NSDictionary class]]) return @[];

    NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
    NSString *type = HASafeDictStringOrNil(card, @"type");

    // Recursive: horizontal-stack, vertical-stack, grid
    if ([type isEqualToString:@"horizontal-stack"] ||
        [type isEqualToString:@"vertical-stack"] ||
        [type isEqualToString:@"grid"]) {
        NSArray *subCards = card[@"cards"];
        if ([subCards isKindOfClass:[NSArray class]]) {
            for (NSDictionary *subCard in subCards) {
                [results addObjectsFromArray:[self extractEntitiesFromCard:subCard]];
            }
        }
        return results;
    }

    // Conditional card
    if ([type isEqualToString:@"conditional"]) {
        NSDictionary *innerCard = card[@"card"];
        if ([innerCard isKindOfClass:[NSDictionary class]]) {
            [results addObjectsFromArray:[self extractEntitiesFromCard:innerCard]];
        }
        return results;
    }

    // Cards with an "entities" array: entities, glance
    NSArray *entities = card[@"entities"];
    if ([entities isKindOfClass:[NSArray class]]) {
        for (id entry in entities) {
            if ([entry isKindOfClass:[NSDictionary class]] &&
                [HASafeDictStringOrNil(entry, @"type") isEqualToString:@"conditional"]) {
                NSDictionary *row = entry[@"row"];
                if ([row isKindOfClass:[NSDictionary class]]) {
                    [results addObjectsFromArray:[self extractEntitiesFromCard:row]];
                }
                continue;
            }
            NSDictionary *parsed = [self parseEntityEntry:entry];
            if (parsed) [results addObject:parsed];
        }
    }

    // Cards with a single "entity" field: light, thermostat, button, sensor,
    // weather-forecast, media-control, entity, gauge, humidifier, etc.
    NSString *entity = card[@"entity"];
    if ([entity isKindOfClass:[NSString class]] && entity.length > 0) {
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"entity_id"] = entity;
        if (card[@"name"]) entry[@"name"] = card[@"name"]; // string or name-config object/array; resolved downstream
        [results addObject:entry];
    }

    // Custom camera cards: extract camera_entity from cameras array
    if ([type hasPrefix:@"custom:"] && [type containsString:@"camera"]) {
        NSArray *cameras = card[@"cameras"];
        if ([cameras isKindOfClass:[NSArray class]]) {
            for (NSDictionary *cam in cameras) {
                if (![cam isKindOfClass:[NSDictionary class]]) continue;
                NSString *camEntity = cam[@"camera_entity"];
                if ([camEntity isKindOfClass:[NSString class]] && camEntity.length > 0) {
                    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
                    entry[@"entity_id"] = camEntity;
                    if (card[@"name"]) entry[@"name"] = card[@"name"]; // string or name-config object/array; resolved downstream
                    [results addObject:entry];
                }
            }
        }
    }

    // Mushroom chips card: extract entities from chips array
    if ([type isEqualToString:@"custom:mushroom-chips-card"]) {
        NSArray *chips = card[@"chips"];
        if ([chips isKindOfClass:[NSArray class]]) {
            for (NSDictionary *chip in chips) {
                if (![chip isKindOfClass:[NSDictionary class]]) continue;
                NSString *chipEntity = chip[@"entity"];
                if ([chipEntity isKindOfClass:[NSString class]] && chipEntity.length > 0) {
                    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
                    entry[@"entity_id"] = chipEntity;
                    if (chip[@"name"]) entry[@"name"] = chip[@"name"]; // string or name-config object/array; resolved downstream
                    [results addObject:entry];
                }
            }
        }
    }

    // Custom mini-graph, mushroom, and other cards with entities array already handled above.
    // Ensure the card-level "name" is applied to the first extracted entity when present
    // (string or name-config object/array; resolved downstream).
    if (results.count > 0 && card[@"name"]) {
        NSMutableDictionary *first = [results.firstObject mutableCopy];
        if (!first[@"name"]) {
            first[@"name"] = card[@"name"];
            results[0] = first;
        }
    }

    // Picture-elements card: extract entities from elements
    if ([type isEqualToString:@"picture-elements"]) {
        NSArray *elements = card[@"elements"];
        if ([elements isKindOfClass:[NSArray class]]) {
            for (NSDictionary *element in elements) {
                if (![element isKindOfClass:[NSDictionary class]]) continue;
                NSString *elemEntity = element[@"entity"];
                if ([elemEntity isKindOfClass:[NSString class]] && elemEntity.length > 0) {
                    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
                    entry[@"entity_id"] = elemEntity;
                    [results addObject:entry];
                }
            }
        }
    }

    return results;
}

#pragma mark - Helpers

/// Parse an entity entry which can be a plain string or a dictionary
+ (NSDictionary *)parseEntityEntry:(id)entry {
    if ([entry isKindOfClass:[NSString class]]) {
        // Plain entity ID string
        NSString *entityId = (NSString *)entry;
        if (entityId.length == 0) return nil;

        // Skip section headers (type: section, type: divider)
        if ([entityId hasPrefix:@"type:"]) return nil;

        return @{@"entity_id": entityId};
    }

    if ([entry isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)entry;

        // Skip non-entity entries like section headers, dividers, buttons, weblinks
        NSString *type = HASafeDictStringOrNil(dict, @"type");
        if (type && ([type isEqualToString:@"section"] ||
                     [type isEqualToString:@"divider"] ||
                     [type isEqualToString:@"weblink"] ||
                     [type isEqualToString:@"call-service"] ||
                     [type isEqualToString:@"cast"])) {
            return nil;
        }

        NSString *entityId = dict[@"entity"];
        if (![entityId isKindOfClass:[NSString class]] || entityId.length == 0) return nil;

        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        result[@"entity_id"] = entityId;
        if (dict[@"name"]) result[@"name"] = dict[@"name"];
        return result;
    }

    return nil;
}

@end
