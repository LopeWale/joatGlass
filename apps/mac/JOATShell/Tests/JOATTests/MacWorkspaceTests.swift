import XCTest
@testable import JOAT

final class MacWorkspaceTests: XCTestCase {
    private func liveStatus() -> EngineStatus {
        var status = EngineStatus()
        status.at = Date().timeIntervalSince1970
        status.stt = "ready"
        status.llm = "ready"
        return status
    }

    func testHealthyServicesCannotHideAnUnlinkedPhone() {
        let state = MacReadiness(status: liveStatus(), engineRunning: true)
        XCTAssertTrue(state.isLive)
        XCTAssertFalse(state.ready)
        XCTAssertEqual(state.title, "Connect your iPhone")
        XCTAssertEqual(state.phoneValue, "Not seen yet")
        XCTAssertFalse(state.detail.contains("Even app"))
    }

    func testLinkedPhoneIsReady() {
        var status = liveStatus()
        status.phone.lastSeen = Date().timeIntervalSince1970 - 30
        let state = MacReadiness(status: status, engineRunning: true)
        XCTAssertTrue(state.ready)
        XCTAssertEqual(state.phoneValue, "Connected")
        XCTAssertEqual(MacReadiness(status: status, engineRunning: false).phoneValue, "Not reporting")

        status.phone.lastSeen -= 600
        let away = MacReadiness(status: status, engineRunning: true)
        XCTAssertFalse(away.ready)
        XCTAssertEqual(away.title, "Your iPhone is away")
        XCTAssertTrue(away.phoneValue.hasPrefix("Last seen"))
    }

    func testPhoneServicesDecodeAndSurviveUnknownValues() throws {
        let data = Data(#"{"phone":{"last_seen":12.5,"messages":"read_only","agents":[{"provider":"claude","state":"signed_out","model":""},{"provider":"codex","state":"new_state"}]}}"#.utf8)
        var status = try JSONDecoder().decode(EngineStatus.self, from: data)
        XCTAssertEqual(status.phone.lastSeen, 12.5)
        status.at = Date().timeIntervalSince1970
        let state = MacReadiness(status: status, engineRunning: true)
        XCTAssertEqual(state.messagesValue, "Read only")
        var silent = status
        silent.phone.messages = "not_responding"
        let waiting = MacReadiness(status: silent, engineRunning: true)
        XCTAssertEqual(waiting.messagesValue, "Not responding")
        XCTAssertFalse(waiting.messagesDetail.contains("allow"))
        XCTAssertEqual(status.phone.agents.map(state.agentValue), ["Signed out", "Checking"])
        XCTAssertEqual(status.phone.agents.map(state.agentHealthy), [false, false])

        let older = try JSONDecoder().decode(EngineStatus.self, from: Data(#"{"at":1}"#.utf8))
        XCTAssertEqual(older.phone.messages, "off")
        XCTAssertTrue(older.phone.agents.isEmpty)
    }

    func testStoppedOrStaleEngineCannotAdvertiseReadiness() {
        var status = liveStatus()
        status.glasses = "connected"
        XCTAssertFalse(MacReadiness(status: status, engineRunning: true).ready,
                       "a plugin connection is not a linked iPhone")
        status.phone.lastSeen = Date().timeIntervalSince1970 - 30
        XCTAssertTrue(MacReadiness(status: status, engineRunning: true).ready)
        XCTAssertFalse(MacReadiness(status: status, engineRunning: false).ready)
        status.at -= 60
        let stale = MacReadiness(status: status, engineRunning: true)
        XCTAssertFalse(stale.ready)
        XCTAssertEqual(stale.value("connected"), "Not reporting")
    }

    func testPreviewCannotStartAppServices() {
        XCTAssertFalse(EngineController.shouldRunAppServices(environment: ["JOAT_SHELL_PREVIEW": "1"]))
        XCTAssertFalse(EngineController.shouldRunAppServices(environment: [:], previewBundle: true))
        XCTAssertTrue(EngineController.shouldRunAppServices(environment: ["JOAT_SHELL_PREVIEW": "0"]))
    }

    @MainActor
    func testNewsFailureRetainsSelectionAndFeedDraft() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A directory where the file should be reliably fails even under an
        // administrator account; no dependence on chmod or live preferences.
        let model = NewsSettingsModel(store: NewsConfigStore(url: directory))
        let previous = model.config
        model.setCategory("science", enabled: true)
        XCTAssertTrue(model.failed)
        XCTAssertEqual(model.config, previous)
        model.newFeedURL = "https://example.com/rss"
        model.addFeed()
        XCTAssertEqual(model.config, previous)
        XCTAssertEqual(model.newFeedURL, "https://example.com/rss")
    }

    @MainActor
    func testNewsSuccessPersistsAndOnlyThenClearsDraft() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NewsConfigStore(url: directory.appendingPathComponent("news.json"))
        let model = NewsSettingsModel(store: store)
        model.newFeedURL = " HTTPS://example.com/rss "
        XCTAssertTrue(model.canAddFeed)
        model.addFeed()
        XCTAssertEqual(model.newFeedURL, "")
        XCTAssertEqual(store.load().customFeeds, ["https://example.com/rss"])
        model.setCategory("science", enabled: true)
        model.setRefresh(60)
        XCTAssertEqual(store.load(), model.config)
        XCTAssertTrue(store.load().categories.contains("science"))
        XCTAssertEqual(store.load().refreshMinutes, 60)
        model.removeFeed("https://example.com/rss")
        XCTAssertTrue(store.load().customFeeds.isEmpty)
    }

    func testHandEditedNewsDuplicatesHaveStableUniqueIdentity() {
        let config = NewsConfig(categories: ["world", "world"], customFeeds: ["https://example.com/rss", " https://example.com/rss "])
        XCTAssertEqual(config.normalized.categories, ["world"])
        XCTAssertEqual(config.normalized.customFeeds, ["https://example.com/rss"])
    }

    @MainActor
    func testNewsRejectsMalformedDuplicateAndCredentialBearingURLs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = NewsSettingsModel(store: NewsConfigStore(url: directory.appendingPathComponent("news.json")))
        for value in ["https://", "file:///etc/hosts", "https://user:password@example.com/feed"] {
            model.newFeedURL = value
            XCTAssertFalse(model.canAddFeed, value)
        }
        model.newFeedURL = "https://example.com/feed"
        model.addFeed()
        model.newFeedURL = "https://example.com/feed"
        XCTAssertFalse(model.canAddFeed)
    }
}
