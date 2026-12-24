#import <XCTest/XCTest.h>
#import "HAWeatherEntityCell.h"
#import "HAClockWeatherCell.h"
#import "HALovelaceParser.h"
#import "HADashboardConfig.h"
#import "HAEntity.h"
#import "HASnapshotTestHelpers.h"

/// Covers GitHub #20: HAWeatherEntityCell honoring show_current /
/// show_forecast (and the height math in +preferredHeightForConfigItem:)
/// without relying on pixel-diff snapshots. Private layout state is read via
/// KVC (-valueForKey:), the same pattern already used by
/// HAClassicLayoutTests/HAControlSnapshotTests in this suite.
@interface HAWeatherEntityCellTests : XCTestCase
@end

@implementation HAWeatherEntityCellTests

#pragma mark - Helpers

- (HADashboardConfigItem *)itemWithCustomProperties:(NSDictionary *)props {
    HADashboardConfigItem *item = [[HADashboardConfigItem alloc] init];
    item.entityId = @"weather.home";
    item.cardType = @"weather-forecast";
    item.columnSpan = 12;
    item.rowSpan = 1;
    item.customProperties = props;
    return item;
}

- (HAWeatherEntityCell *)cellConfiguredWithEntity:(HAEntity *)entity item:(HADashboardConfigItem *)item {
    CGFloat height = [HAWeatherEntityCell preferredHeightForConfigItem:item];
    HAWeatherEntityCell *cell = [[HAWeatherEntityCell alloc] initWithFrame:CGRectMake(0, 0, 320, height)];
    [cell configureWithEntity:entity configItem:item];
    [cell layoutIfNeeded];
    return cell;
}

#pragma mark - preferredHeightForConfigItem: math

- (void)testPreferredHeight_defaults_matchesLegacyPreferredHeight {
    XCTAssertEqualWithAccuracy([HAWeatherEntityCell preferredHeightForConfigItem:nil],
                               [HAWeatherEntityCell preferredHeight], 0.01);
}

- (void)testPreferredHeight_showForecastFalse_isSmallerThanDefault {
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"show_forecast": @NO}];
    CGFloat height = [HAWeatherEntityCell preferredHeightForConfigItem:item];
    XCTAssertLessThan(height, [HAWeatherEntityCell preferredHeight]);
}

- (void)testPreferredHeight_showCurrentFalse_isSmallerThanDefault {
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"show_current": @NO}];
    CGFloat height = [HAWeatherEntityCell preferredHeightForConfigItem:item];
    XCTAssertLessThan(height, [HAWeatherEntityCell preferredHeight]);
}

- (void)testPreferredHeight_bothFalse_fallsBackToCurrentConditionsOnly {
    // HA never renders a fully blank card: show_current: false is overridden
    // when show_forecast is also false (hui-weather-forecast-card.ts's
    // `weather = !forecast || show_current !== false`).
    HADashboardConfigItem *bothFalse = [self itemWithCustomProperties:@{@"show_current": @NO, @"show_forecast": @NO}];
    HADashboardConfigItem *currentOnly = [self itemWithCustomProperties:@{@"show_forecast": @NO}];
    XCTAssertEqualWithAccuracy([HAWeatherEntityCell preferredHeightForConfigItem:bothFalse],
                               [HAWeatherEntityCell preferredHeightForConfigItem:currentOnly], 0.01);
}

- (void)testPreferredHeight_forecastSlots_scalesHeight {
    HADashboardConfigItem *fiveSlots = [self itemWithCustomProperties:@{@"forecast_slots": @5}];
    HADashboardConfigItem *twoSlots = [self itemWithCustomProperties:@{@"forecast_slots": @2}];
    CGFloat fiveHeight = [HAWeatherEntityCell preferredHeightForConfigItem:fiveSlots];
    CGFloat twoHeight = [HAWeatherEntityCell preferredHeightForConfigItem:twoSlots];
    XCTAssertLessThan(twoHeight, fiveHeight);
}

- (void)testPreferredHeight_forecastSlots_isClamped {
    HADashboardConfigItem *huge = [self itemWithCustomProperties:@{@"forecast_slots": @999}];
    HADashboardConfigItem *clampedEquivalent = [self itemWithCustomProperties:@{@"forecast_slots": @10}];
    XCTAssertEqualWithAccuracy([HAWeatherEntityCell preferredHeightForConfigItem:huge],
                               [HAWeatherEntityCell preferredHeightForConfigItem:clampedEquivalent], 0.01);
}

#pragma mark - Section visibility

- (void)testShowForecastFalse_hidesForecastContainerContent {
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny];
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"show_forecast": @NO}];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:item];

    UIView *forecastContainer = [cell valueForKey:@"forecastContainer"];
    XCTAssertEqual(forecastContainer.subviews.count, (NSUInteger)0, @"show_forecast: false must not render forecast rows");

    NSLayoutConstraint *forecastHeightConstraint = [cell valueForKey:@"forecastHeightConstraint"];
    XCTAssertEqualWithAccuracy(forecastHeightConstraint.constant, 0, 0.01);

    UILabel *conditionSymbol = [cell valueForKey:@"conditionSymbol"];
    XCTAssertFalse(conditionSymbol.hidden, @"current conditions must still show when forecast is off");
}

- (void)testShowCurrentFalse_hidesCurrentConditionsWhenForecastShown {
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny];
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"show_current": @NO}];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:item];

    UILabel *conditionSymbol = [cell valueForKey:@"conditionSymbol"];
    UILabel *tempLabel = [cell valueForKey:@"tempLabel"];
    UILabel *detailsLabel = [cell valueForKey:@"detailsLabel"];
    XCTAssertTrue(conditionSymbol.hidden);
    XCTAssertTrue(tempLabel.hidden);
    XCTAssertTrue(detailsLabel.hidden);

    NSNumber *forecastTopWhenCurrentShownActive = [[cell valueForKey:@"forecastTopWhenCurrentShown"] valueForKey:@"active"];
    NSNumber *forecastTopWhenCurrentHiddenActive = [[cell valueForKey:@"forecastTopWhenCurrentHidden"] valueForKey:@"active"];
    XCTAssertFalse(forecastTopWhenCurrentShownActive.boolValue);
    XCTAssertTrue(forecastTopWhenCurrentHiddenActive.boolValue);
}

- (void)testShowCurrentFalse_forecastRowsFitInsidePreferredHeight {
    // GitHub #25 screenshot: a forecast-only card clipped its last row because
    // the rows were anchored below the (hidden) name label, which the height
    // math didn't account for. HA's forecast-only card has no name either.
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny];
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"show_current": @NO, @"forecast_slots": @4}];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:item];

    UILabel *nameLabel = [cell valueForKey:@"nameLabel"];
    XCTAssertTrue(nameLabel.hidden, @"Forecast-only cards have no name, as in HA");

    UIView *forecast = [cell valueForKey:@"forecastContainer"];
    CGRect frame = [forecast convertRect:forecast.bounds toView:cell.contentView];
    XCTAssertEqualWithAccuracy(frame.size.height, 4 * 26.0, 0.5, @"All four forecast rows must get their full height");
    XCTAssertGreaterThanOrEqual(frame.origin.y, 0);
    XCTAssertLessThanOrEqual(CGRectGetMaxY(frame), cell.contentView.bounds.size.height + 0.5,
                             @"The last forecast row must not be clipped");
}

- (void)testShowCurrentFalse_reuseRestoresNameLabel {
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:[self itemWithCustomProperties:@{@"show_current": @NO}]];
    [cell prepareForReuse];
    [cell configureWithEntity:entity configItem:[self itemWithCustomProperties:@{}]];
    XCTAssertFalse(((UILabel *)[cell valueForKey:@"nameLabel"]).hidden);
}

- (void)testShowCurrentFalseAndShowForecastFalse_forcesCurrentConditionsVisible {
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny];
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"show_current": @NO, @"show_forecast": @NO}];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:item];

    UILabel *conditionSymbol = [cell valueForKey:@"conditionSymbol"];
    XCTAssertFalse(conditionSymbol.hidden, @"card must never render fully blank");
}

#pragma mark - round_temperature

- (void)testRoundTemperatureFalse_showsOneDecimalPlace {
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny]; // temperature: -5
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"round_temperature": @NO}];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:item];

    UILabel *tempLabel = [cell valueForKey:@"tempLabel"];
    XCTAssertTrue([tempLabel.text containsString:@"."], @"round_temperature: false should show a decimal, got %@", tempLabel.text);
}

- (void)testRoundTemperatureDefault_showsWholeDegrees {
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny];
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{}];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:item];

    UILabel *tempLabel = [cell valueForKey:@"tempLabel"];
    XCTAssertFalse([tempLabel.text containsString:@"."], @"default should keep the existing whole-degree rendering, got %@", tempLabel.text);
}

#pragma mark - secondary_info_attribute

- (void)testSecondaryInfoAttribute_showsOnlyThatAttribute {
    HAEntity *entity = [HASnapshotTestHelpers weatherSunny]; // has humidity + wind_speed + pressure
    HADashboardConfigItem *item = [self itemWithCustomProperties:@{@"secondary_info_attribute": @"wind_speed"}];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:item];

    UILabel *detailsLabel = [cell valueForKey:@"detailsLabel"];
    XCTAssertTrue([detailsLabel.text containsString:@"Wind"]);
    XCTAssertFalse([detailsLabel.text containsString:@"Humidity"]);
    XCTAssertFalse([detailsLabel.text containsString:@"Pressure"]);
}

#pragma mark - Null forecast values (GitHub #38)

/// The Environment Canada integration sends `"temperature": null` for the
/// first daily entry once only tonight's low remains, and `"condition": null`
/// for an icon code it does not map. JSON null arrives as NSNull.
- (NSArray *)forecastWithNullFirstEntry {
    return @[
        @{@"datetime": @"2026-12-24T23:00:00+00:00", @"temperature": [NSNull null], @"templow": @-7,
          @"condition": [NSNull null], @"precipitation_probability": @30},
        @{@"datetime": @"2026-12-25T11:00:00+00:00", @"temperature": @-2, @"templow": [NSNull null],
          @"condition": @"snowy", @"precipitation_probability": @60},
    ];
}

- (HAEntity *)weatherEntityWithForecast:(NSArray *)forecast {
    return [HASnapshotTestHelpers entityWithId:@"weather.home"
                                         state:@"cloudy"
                                    attributes:@{@"friendly_name": @"Home", @"temperature": @-5,
                                                 @"temperature_unit": @"\u00B0C", @"forecast": forecast}];
}

- (NSArray<NSString *> *)labelTextsIn:(UIView *)container {
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (UIView *view in container.subviews) {
        if ([view isKindOfClass:[UILabel class]]) [texts addObject:((UILabel *)view).text ?: @""];
    }
    return texts;
}

- (void)testForecastWithNullTemperatures_rendersRowsWithoutCrashing {
    HAEntity *entity = [self weatherEntityWithForecast:[self forecastWithNullFirstEntry]];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:[self itemWithCustomProperties:nil]];

    UIView *forecast = [cell valueForKey:@"forecastContainer"];
    NSArray<NSString *> *texts = [self labelTextsIn:forecast];
    XCTAssertEqual(texts.count, 10u, @"Two rows of five labels each");
    // Row layout: day, icon, high, separator, low.
    XCTAssertEqualObjects(texts[2], @"", @"A null high is left blank");
    XCTAssertEqualObjects(texts[4], @"-7\u00B0C");
    XCTAssertEqualObjects(texts[7], @"-2\u00B0C");
    XCTAssertEqualObjects(texts[9], @"", @"A null low is left blank");
}

- (void)testClockWeatherForecastWithNullTemperatures_rendersRowsWithoutCrashing {
    HAEntity *entity = [self weatherEntityWithForecast:[self forecastWithNullFirstEntry]];
    HADashboardConfigItem *item = [self itemWithCustomProperties:nil];
    item.cardType = @"clock-weather";
    HAClockWeatherCell *cell = [[HAClockWeatherCell alloc] initWithFrame:CGRectMake(0, 0, 320, 300)];
    [cell configureWithEntity:entity configItem:item];
    [cell layoutIfNeeded];

    UIView *forecast = [cell valueForKey:@"forecastBarView"];
    NSArray<NSString *> *texts = [self labelTextsIn:forecast];
    XCTAssertEqual(texts.count, 8u, @"Two rows of four labels each");
    // Row layout: day, icon, low, high.
    XCTAssertEqualObjects(texts[2], @"-7\u00B0C");
    XCTAssertEqualObjects(texts[3], @"", @"A null high is left blank");
    XCTAssertEqualObjects(texts[6], @"", @"A null low is left blank");
    XCTAssertEqualObjects(texts[7], @"-2\u00B0C");
}

/// The dashboard from the #38 report, parsed and rendered end to end: one
/// sections view with `cards: []` and a grid holding a heading and a daily
/// weather-forecast card.
- (void)testReportedDashboard_parsesAndRendersWithNullForecastValues {
    NSDictionary *dashDict = @{@"views": @[@{
        @"type": @"sections",
        @"cards": @[],
        @"title": @"Hub",
        @"sections": @[@{
            @"type": @"grid",
            @"cards": @[
                @{@"type": @"heading", @"heading": @"New section"},
                @{@"type": @"weather-forecast", @"entity": @"weather.home", @"forecast_type": @"daily"},
            ],
        }],
    }]};
    HALovelaceDashboard *dashboard = [HALovelaceParser parseDashboardFromDictionary:dashDict];
    XCTAssertEqual([dashboard listedViewIndexesForUserId:nil].count, 1u);
    HADashboardConfig *config = [HALovelaceParser dashboardConfigFromView:dashboard.views.firstObject columns:3];

    HADashboardConfigItem *weatherItem = nil;
    for (HADashboardConfigItem *item in config.items) {
        if ([item.cardType isEqualToString:@"weather-forecast"]) weatherItem = item;
    }
    XCTAssertNotNil(weatherItem);
    XCTAssertEqualObjects(weatherItem.entityId, @"weather.home");
    XCTAssertEqualObjects(weatherItem.customProperties[@"forecast_type"], @"daily");

    HAEntity *entity = [self weatherEntityWithForecast:[self forecastWithNullFirstEntry]];
    HAWeatherEntityCell *cell = [self cellConfiguredWithEntity:entity item:weatherItem];
    UIView *forecast = [cell valueForKey:@"forecastContainer"];
    XCTAssertEqual([self labelTextsIn:forecast].count, 10u);
}

@end
