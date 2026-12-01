import XCTest
@testable import Bonk

/// Regression: Quake reset to enabled on every launch.
///
/// `QuakeConfiguration.load()` existed and `save()` wrote `quake_enabled`, but
/// `load()` was never called and the controller always started from a default
/// `enabled == true`. Also, absent keys used `bool(forKey:)`/`double(forKey:)`,
/// which read back as false/0 and would turn Quake off (and collapse ratios) on
/// a first launch.
@MainActor
final class QuakeConfigurationPersistenceTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "test.quake.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testNothingSavedKeepsDefaults() {
        let config = QuakeConfiguration.load(defaults: defaults)
        XCTAssertTrue(config.enabled, "a first launch must keep Quake enabled")
        XCTAssertEqual(config.heightRatio, 0.5)
        XCTAssertEqual(config.widthRatio, 1.0)
        XCTAssertTrue(config.autoHideOnFocusLoss)
    }

    func testSavedDisabledSurvivesReload() {
        var config = QuakeConfiguration()
        config.enabled = false
        config.save(defaults: defaults)

        let reloaded = QuakeConfiguration.load(defaults: defaults)
        XCTAssertFalse(reloaded.enabled, "turning Quake off must persist across launches")
    }

    func testExplicitZeroIsNotMistakenForUnset() {
        var config = QuakeConfiguration()
        config.heightRatio = 0
        config.widthRatio = 0
        config.autoHideOnFocusLoss = false
        config.enabled = false
        config.save(defaults: defaults)

        let reloaded = QuakeConfiguration.load(defaults: defaults)
        XCTAssertEqual(reloaded.heightRatio, 0, "an explicit 0 must not fall back to 0.5")
        XCTAssertEqual(reloaded.widthRatio, 0, "an explicit 0 must not fall back to 1.0")
        XCTAssertFalse(reloaded.autoHideOnFocusLoss, "an explicit false must not fall back to true")
        XCTAssertFalse(reloaded.enabled)
    }

    func testControllerStartsFromPersistedDisabledState() {
        var config = QuakeConfiguration()
        config.enabled = false
        config.save(defaults: defaults)

        let controller = QuakeController(configuration: QuakeConfiguration.load(defaults: defaults))
        XCTAssertFalse(controller.configuration.enabled, "the controller must not reset enabled to true")
    }
}
