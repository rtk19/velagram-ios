import XCTest

final class VelagramUITests: XCTestCase {
    @MainActor func testActualDeviceCatchupOpeningAndScrubbing() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VELAGRAM_LIVE_STREAMS"] == "1")
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_REAL_CATCHUP_UI"] = "1"
        app.launch()
        func revealControls() {
            if !app.sliders["player.timeline"].exists || !app.sliders["player.timeline"].isHittable {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
            }
        }
        func seconds() -> Double {
            let value = app.sliders["player.timeline"].value as? String ?? ""
            return value.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
        }
        func assertPlaying(near target: Double? = nil) {
            let opening = app.staticTexts["Opening media…"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: opening)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 35), .completed)
            revealControls()
            let first = seconds()
            if let target { XCTAssertEqual(first, target, accuracy: 30) }
            Thread.sleep(forTimeInterval: 6)
            revealControls()
            XCTAssertGreaterThan(seconds(), first + 2)
            if let target { XCTAssertEqual(seconds(), target + 6, accuracy: 30) }
            XCTAssertFalse(opening.exists)
        }
        XCTAssertTrue(app.buttons["Open real catch-up"].waitForExistence(timeout: 15))
        app.buttons["Open real catch-up"].tap()
        XCTAssertTrue(app.sliders["player.timeline"].waitForExistence(timeout: 15))
        assertPlaying()
        let initial = XCTAttachment(screenshot: app.screenshot()); initial.name = "Real IPTV archive opened with saved resume"; initial.lifetime = .keepAlways; add(initial)
        for fraction: CGFloat in [0.44, 0.2] {
            revealControls()
            let previous = seconds()
            app.sliders["player.timeline"].adjust(toNormalizedSliderPosition: fraction)
            // XCTest's drag is approximate. Verify a substantial move in the
            // requested direction, then require playback to hold that selection.
            let selected = seconds()
            if fraction > 0.3 { XCTAssertGreaterThan(selected, previous + 1000) }
            else { XCTAssertLessThan(selected, previous - 1000) }
            assertPlaying(near: selected)
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Real IPTV after scrub \(fraction)"; shot.lifetime = .keepAlways; add(shot)
        }
        revealControls(); let saved = seconds(); app.buttons["Close player"].tap()
        XCTAssertTrue(app.buttons["Open real catch-up"].waitForExistence(timeout: 10))
        app.buttons["Open real catch-up"].tap()
        XCTAssertTrue(app.sliders["player.timeline"].waitForExistence(timeout: 10))
        assertPlaying(near: saved)
        let reopened = XCTAttachment(screenshot: app.screenshot()); reopened.name = "Real IPTV reopened at saved scrub position"; reopened.lifetime = .keepAlways; add(reopened)
    }
    @MainActor func testLiveSearchOpensChannelAndCatchupProgram() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_IPTV_CATEGORY_FIXTURE"] = "1"
        app.launchEnvironment["VELAGRAM_IPTV_PLAYER_FIXTURE"] = "1"
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_DIRECT"] = "1"
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launch()
        let search = app.searchFields["Search channels and programs"]
        XCTAssertTrue(search.waitForExistence(timeout: 20)); search.tap(); search.typeText("Channel 000")
        let channel = app.buttons["live.search.channel.fixture:0"]
        XCTAssertTrue(channel.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Catch-up · 3 days"].exists)
        channel.tap()
        XCTAssertTrue(app.otherElements["Video"].waitForExistence(timeout: 10))
        let closeButtons = app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Done', 'Close video'}"))
        if !closeButtons.allElementsBoundByIndex.contains(where: { $0.isHittable }) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap()
        }
        let close = try XCTUnwrap(closeButtons.allElementsBoundByIndex.first(where: { $0.isHittable }))
        close.tap()
        XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap()
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Channel 000".count) + "Portland")
        let program = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'live.search.program.fixture:0'")).firstMatch
        XCTAssertTrue(program.waitForExistence(timeout: 10)); program.tap()
        XCTAssertTrue(app.navigationBars["Program details"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Portland highlights"].exists)
    }
    @MainActor func testSelectMultipleChannelsAndMoveTogether() {
        let app = XCUIApplication(); app.launchEnvironment["VELAGRAM_IPTV_CATEGORY_FIXTURE"] = "1"; app.launch()
        XCTAssertTrue(app.staticTexts["News"].waitForExistence(timeout: 20)); app.staticTexts["News"].tap()
        app.navigationBars.buttons.matching(identifier: "More").firstMatch.tap()
        app.buttons["Edit category"].tap()
        XCTAssertTrue(app.navigationBars["Edit category"].waitForExistence(timeout: 5))
        app.buttons["Select multiple channels"].tap()
        app.buttons["Select Channel 000"].tap(); app.buttons["Select Channel 002"].tap()
        XCTAssertTrue(app.staticTexts["2 selected"].exists)
        app.buttons["Send to bottom"].tap()
        XCTAssertTrue(app.switches["Channel 004"].isHittable)
        app.buttons["Send to top"].tap()
        XCTAssertTrue(app.switches["Channel 000"].isHittable)
        XCTAssertTrue(app.switches["Channel 002"].isHittable)
    }

    @MainActor func testGuideSearchZoomAndLandscape() {
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_IPTV_GUIDE_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Program guide"].waitForExistence(timeout: 20))
        app.swipeDown()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Channel 000")
        XCTAssertTrue(app.staticTexts["1 channels"].waitForExistence(timeout: 10))
        app.keyboards.buttons["Search"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let now = app.buttons["Now"]
        XCTAssertTrue(now.waitForExistence(timeout: 10))
        let timeline = app.scrollViews["epg.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        timeline.pinch(withScale: 2, velocity: 1)
        XCTAssertNotEqual(timeline.value as? String, "Zoom 100 percent")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Channel 000'")).firstMatch.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Filtered landscape guide after pinch"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor func testLiveCategoriesAndBulkVisibilityEditor() {
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_IPTV_CATEGORY_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["News"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Channel 000"].exists)
        app.staticTexts["News"].tap()
        XCTAssertTrue(app.staticTexts["Channel 000"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["live.options"].tap(); app.buttons["Edit categories"].tap()
        XCTAssertTrue(app.navigationBars["Edit categories"].waitForExistence(timeout: 5))
        let search = app.textFields["Search categories"]
        XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap(); search.typeText("News")
        app.buttons["Hide all"].tap()
        XCTAssertEqual(app.switches["Hide News"].value as? String, "1")
        app.buttons["Flip choices"].tap()
        XCTAssertEqual(app.switches["Hide News"].value as? String, "0")
        app.buttons["Hide all"].tap(); app.navigationBars.buttons["Done"].tap()
        XCTAssertFalse(app.staticTexts["News"].exists)
        app.buttons["live.options"].tap(); app.buttons["Edit categories"].tap()
        app.buttons["Show all"].tap(); app.navigationBars.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["News"].waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Live category navigation"; shot.lifetime = .keepAlways; add(shot)
    }
    @MainActor func testLiveInfoTracksNativeControls() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_DIRECT"] = "1"
        app.launchEnvironment["VELAGRAM_IPTV_PLAYER_FIXTURE"] = "1"
        app.launch()
        let epg = app.buttons["live.epg"]
        if !epg.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap() }
        XCTAssertTrue(epg.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["live.close"].exists)
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: epg)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 12), .completed)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap()
        XCTAssertTrue(epg.waitForExistence(timeout: 5))
        let nativeButtons = XCTAttachment(string: app.debugDescription); nativeButtons.name = "Native controls hierarchy"; nativeButtons.lifetime = .keepAlways; add(nativeButtons)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Synchronized native live controls"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testOfflineLibraryShowsDownloadedAndCachedShelves() {
        let app = XCUIApplication(); app.launchEnvironment["VELAGRAM_OFFLINE_LIBRARY_FIXTURE"] = "1"; app.launch()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        let title = app.buttons["downloads.title.tmdb:tv:-901"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "downloads.title.tmdb:tv:-901").count, 1)
        XCTAssertFalse(app.staticTexts["Continue Watching"].exists)
        XCTAssertFalse(app.staticTexts["S01E01 • 00:05:00"].exists)
        XCTAssertTrue(app.staticTexts["Downloading S01E02 · Episode 2"].exists)
        XCTAssertTrue(app.staticTexts["2 episodes"].exists)
        let root = XCTAttachment(screenshot: app.screenshot()); root.name = "Offline title navigator"; root.lifetime = .keepAlways; add(root)
        title.tap()
        let first = app.buttons["downloads.episode.tmdb:tv:-901:s1e1"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["downloads.episode.tmdb:tv:-901:s1e2"].exists)
        let episodes = XCTAttachment(screenshot: app.screenshot()); episodes.name = "Offline episode navigator"; episodes.lifetime = .keepAlways; add(episodes)
        first.tap()
        XCTAssertTrue(app.staticTexts["Sources · 2"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "The.Offline.Collection.S01E01.1080p.mp4").count, 1)
        XCTAssertTrue(app.staticTexts["Downloaded"].exists)
        XCTAssertTrue(app.buttons["Keep download"].exists)
        let sources = XCTAttachment(screenshot: app.screenshot()); sources.name = "Deduplicated offline releases"; sources.lifetime = .keepAlways; add(sources)
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["downloads.episode.tmdb:tv:-901:s1e2"].tap()
        XCTAssertTrue(app.staticTexts["25%"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["128 MB of 512 MB"].exists)
        XCTAssertTrue(app.buttons["Cancel download"].exists)
        app.buttons["Cancel download"].tap()
        XCTAssertTrue(app.buttons["Keep downloading"].waitForExistence(timeout: 3))
        app.buttons["Keep downloading"].tap()
        XCTAssertTrue(app.staticTexts["25%"].exists)
        let transfer = XCTAttachment(screenshot: app.screenshot()); transfer.name = "Source transfer metrics"; transfer.lifetime = .keepAlways; add(transfer)
    }

    @MainActor func testHomeOpensUnifiedOfflineLibrary() {
        let app = XCUIApplication(); app.launch()
        let downloads = app.buttons["home.downloads"].firstMatch
        XCTAssertTrue(downloads.waitForExistence(timeout: 45))
        downloads.tap()
        XCTAssertTrue(app.navigationBars["Downloads"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.segmentedControls.buttons["Cached"].exists)
        app.segmentedControls.buttons["Cached"].tap()
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.name = "Unified offline library"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45)))
        XCTAssertTrue(downloads.waitForExistence(timeout: 5))
    }

    @MainActor func testGuideNowReturnsFromHistoryAndShowsFullDateRange() throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_IPTV_GUIDE_FIXTURE"] = "1"
        app.launchEnvironment["VELAGRAM_IPTV_DATE_RANGE_FIXTURE"] = "1"
        app.launch()
        let search = app.searchFields["Find a channel"]
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        search.tap(); search.typeText("Channel 000\n")
        let yesterday = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Yesterday'")).firstMatch
        XCTAssertTrue(yesterday.waitForExistence(timeout: 20)); yesterday.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Guide day -1'")).firstMatch.waitForExistence(timeout: 10))
        app.buttons["Now"].tap()
        let today = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Today'")).firstMatch
        XCTAssertTrue(today.waitForExistence(timeout: 5))
        XCTAssertEqual(today.value as? String, "Selected")
        let stripY = today.frame.midY
        let left = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 60, dy: stripY))
        let right = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width - 60, dy: stripY))
        let start = Calendar.current.startOfDay(for: .now)
        for offset in [-14, 15] {
            let date = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: offset, to: start))
            let button = app.buttons["epg.day." + String(Int(date.timeIntervalSince1970))]
            for _ in 0..<12 {
                if button.exists {
                    let frame = button.frame
                    if frame.width > 0 && frame.minX >= 0 && frame.maxX <= app.frame.width { break }
                }
                if offset < 0 { left.press(forDuration: 0.05, thenDragTo: right) }
                else { right.press(forDuration: 0.05, thenDragTo: left) }
            }
            XCTAssertTrue(button.exists)
            let frame = button.frame
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThanOrEqual(frame.minX, 0)
            XCTAssertLessThanOrEqual(frame.maxX, app.frame.width)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: stripY)).tap()
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Guide day \(offset)")).firstMatch.waitForExistence(timeout: 10))
            app.buttons["Now"].tap()
            XCTAssertEqual(today.value as? String, "Selected")
        }
    }

    @MainActor func testLargeIPTVGuideScrollsAndOpensProgram() {
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_IPTV_GUIDE_FIXTURE"] = "1"
        app.launch()
        // Keep this scrolling fixture scoped to its imported channels; the full
        // guide now also retains bundled channels without schedule data.
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        search.tap(); search.typeText("Channel ")
        app.keyboards.buttons["Search"].tap()
        XCTAssertTrue(app.staticTexts["727 channels"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Channel 000'")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Channel 000'")).firstMatch.isHittable)
        let initial = XCTAttachment(screenshot: app.screenshot()); initial.name = "727 channel timeline"; initial.lifetime = .keepAlways; add(initial)
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.7))
        from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.4)))
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        right.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertTrue(app.buttons["Now"].exists)
        app.buttons["Now"].tap()
        let final = XCTAttachment(screenshot: app.screenshot()); final.name = "Timeline after two-axis scrolling"; final.lifetime = .keepAlways; add(final)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.4)).tap()
        XCTAssertTrue(app.navigationBars["Program details"].waitForExistence(timeout: 10))
    }

    @MainActor func testCacheSettingsOverviewAndSafeCleanupConfirmation() {
        let app = XCUIApplication(); app.launch()
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 30)); more.tap()
        let settings = app.staticTexts["Settings & backup"]
        for _ in 0..<3 where !settings.isHittable { app.swipeUp() }
        XCTAssertTrue(settings.waitForExistence(timeout: 10)); settings.tap()
        let cache = app.buttons["settings.cache"]
        XCTAssertTrue(cache.waitForExistence(timeout: 10)); cache.tap()
        XCTAssertTrue(app.navigationBars["Cache & Storage"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["cache.total"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Video & Telegram files"].exists)
        let overview = XCTAttachment(screenshot: app.screenshot()); overview.name = "Cache overview"; overview.lifetime = .keepAlways; add(overview)
        let clear = app.buttons["cache.clear.all"]
        for _ in 0..<4 where !clear.isHittable { app.swipeUp() }
        XCTAssertTrue(clear.waitForExistence(timeout: 10)); clear.tap()
        if app.buttons["Cancel"].waitForExistence(timeout: 2) { app.buttons["Cancel"].tap() }
        else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.65)).tap() }
        XCTAssertTrue(app.navigationBars["Cache & Storage"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.name = "Cache management"; screenshot.lifetime = .keepAlways; add(screenshot)
    }

    @MainActor func testEveryMoreDestinationSupportsBackButtonAndEdgeSwipe() {
        let app = XCUIApplication(); app.launch()
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 30)); more.tap()
        let pages = ["Telegram account & files", "Radio & music", "Jellyfin & Emby", "Files & direct streams", "Program guide",
                     "Favorite channels", "IPTV movies & episodes", "Playlists & Xtream", "Live TV profiles", "Stream add-on", "Settings & backup"]
        func open(_ name: String) {
            let row = app.staticTexts[name]
            for _ in 0..<6 where !row.isHittable { app.swipeUp() }
            XCTAssertTrue(row.isHittable, "More link must be reachable: " + name)
            row.tap()
        }
        for name in pages {
            open(name)
            // iOS 26's glass back control is not consistently exposed as a
            // hittable navigationBars.buttons descendant. Exercise its real
            // leading tap target, then require an actual pop to the More root.
            let bar = app.navigationBars.firstMatch
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            // Searchable pages include the search row in the bar's AX frame;
            // its midpoint activates search rather than pressing Back.
            // Portrait iPhone 17 Pro test destination: the native leading
            // control is above the searchable navigation bar's AX frame.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.096)).tap()
            guard app.navigationBars["More"].waitForExistence(timeout: 5) else {
                XCTFail("Back did not return from " + name); return
            }
            open(name)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)))
            guard app.navigationBars["More"].waitForExistence(timeout: 5) else {
                XCTFail("Edge swipe did not return to More: " + name); return
            }
        }
    }

    @MainActor func testPlayerHUDSafeAreaAndPortraitUnlock() throws {
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_UI_PERSIST_TRANSIENT_HUD"] = "1"
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launch() // The fixture's default .mkv name selects the compatibility player.
        let lock = app.buttons["Lock controls"]
        if !lock.waitForExistence(timeout: 10) { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap() }
        XCTAssertTrue(lock.waitForExistence(timeout: 5)); lock.tap()
        let unlock = app.buttons["player.unlock"]
        if !unlock.waitForExistence(timeout: 1) { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap() }
        XCTAssertTrue(unlock.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(unlock.frame.minY, 62, "Unlock must sit below the portrait status bar.")
        unlock.tap()
        // Black-bar drags use the same video-height sensitivity as drags over the image.
        func portraitDrag(from y: CGFloat, to end: CGFloat) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: y))
                .press(forDuration: 0.03, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: end)))
        }
        portraitDrag(from: 0.78, to: 0.70)
        XCTAssertTrue(app.descendants(matching: .any)["player.levelIndicator"].firstMatch.waitForExistence(timeout: 2))
        portraitDrag(from: 0.44, to: 0.40)
        XCTAssertTrue(app.descendants(matching: .any)["player.levelIndicator"].firstMatch.waitForExistence(timeout: 2))
        for orientation in [UIDeviceOrientation.landscapeLeft, .landscapeRight] {
            XCUIDevice.shared.orientation = orientation
            Thread.sleep(forTimeInterval: 1) // Width is unchanged when flipping between landscape sides.
            let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
            var margins: [CGFloat] = []
            for x in [0.2, 0.8] {
                app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.65))
                    .press(forDuration: 0.04, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.3)))
                let hud = app.descendants(matching: .any)["player.levelIndicator"].firstMatch
                XCTAssertTrue(hud.waitForExistence(timeout: 2), "Missing HUD at x=\(x) orientation=\(orientation.rawValue)")
                margins.append(x < 0.5 ? hud.frame.minX : app.frame.width - hud.frame.maxX)
            }
            XCTAssertGreaterThanOrEqual(margins.max() ?? 0, 59, "The HUD on the camera-island side must respect its inset.")
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = "HUD safe area · \(orientation.rawValue)"; shot.lifetime = .keepAlways; add(shot)
        }
    }

    @MainActor func testNativePortraitLevelGestureAlsoWorksOutsideVideo() throws {
        XCUIDevice.shared.orientation = .portrait
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_CONTAINER"] = "mp4"
        app.launchEnvironment["VELAGRAM_UI_PERSIST_TRANSIENT_HUD"] = "1"
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launch()
        XCTAssertTrue(app.buttons["Playback settings"].waitForExistence(timeout: 10))
        func drag(_ start: CGFloat, _ end: CGFloat) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: start))
                .press(forDuration: 0.03, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: end)))
        }
        drag(0.78, 0.70)
        XCTAssertTrue(app.descendants(matching: .any)["player.levelIndicator"].firstMatch.waitForExistence(timeout: 2))
        drag(0.44, 0.40)
        XCTAssertTrue(app.descendants(matching: .any)["player.levelIndicator"].firstMatch.waitForExistence(timeout: 2))
    }

    @MainActor func testMarkWatchedOffersCleanupAndTitlePolicyCanBeChanged() {
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_WATCHED_CLEANUP_FIXTURE"] = "1"
        app.launch()
        app.buttons["Mark as Watched"].tap()
        for title in ["Yes", "Always yes", "Always yes for this title", "No", "Never"] {
            XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 5))
        }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Delete episode files (")).firstMatch.exists)
        app.buttons["No"].tap()
        XCTAssertTrue(app.staticTexts["Files present"].exists)
        XCTAssertTrue(app.staticTexts["Watched"].exists)
        app.buttons["Mark as Watched"].tap()
        app.buttons["Always yes for this title"].tap()
        XCTAssertTrue(app.staticTexts["Files removed"].waitForExistence(timeout: 5))
        app.buttons["Cleanup settings"].tap()
        let policy = app.descendants(matching: .any)["settings.watchedCleanup"].firstMatch
        for _ in 0..<5 where !policy.exists { app.swipeUp() }
        XCTAssertTrue(policy.waitForExistence(timeout: 5))
        for _ in 0..<3 where !app.staticTexts["Cleanup Fixture"].exists && !app.buttons["Cleanup Fixture"].exists { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["Cleanup Fixture"].exists || app.buttons["Cleanup Fixture"].exists)
    }

    @MainActor func testScannerEpisodeSwipeRetainsResults() {
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_SCANNER_EPISODE_FIXTURE"] = "1"
        app.launch()
        let title = app.staticTexts["Scanner.Fixture.S01E02.mkv"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        app.buttons["scanner.pause"].tap()
        XCTAssertTrue(app.staticTexts["Scan paused"].waitForExistence(timeout: 3))
        func swipe(_ forward: Bool) {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: forward ? 0.8 : 0.2, dy: 0.55))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: forward ? 0.2 : 0.8, dy: 0.55))
            start.press(forDuration: 0.03, thenDragTo: end)
        }
        swipe(true)
        XCTAssertTrue(app.staticTexts["Scanner.Fixture.S01E03.mkv"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["scanner.nextEpisode"].isEnabled)
        swipe(false)
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Scan paused"].exists)
        app.buttons["scanner.pause"].tap()
        XCTAssertTrue(app.buttons["Resume scanner"].waitForNonExistence(timeout: 3))
        // The same cached release is already visible after paging back.
        app.buttons["scanner.previousEpisode"].tap()
        XCTAssertTrue(app.staticTexts["Scanner.Fixture.S01E01.mkv"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["scanner.previousEpisode"].isEnabled)
    }

    @MainActor func testDownloadLiveActivityLayoutAndLifecycle() {
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_DOWNLOAD_ACTIVITY_PREVIEW"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["אדון המסתורין"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Season 1 · Episode 4"].exists)
        XCTAssertTrue(app.staticTexts["Dune: Part Two"].exists)
        XCTAssertTrue(app.staticTexts["3 downloads"].exists)
        let card = app.descendants(matching: .any)["activity.preview.card"].firstMatch
        XCTAssertLessThanOrEqual(card.frame.height, 160)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Download Live Activity · multiple titles"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["Start Live Activity"].tap()
        XCTAssertTrue(app.staticTexts["Live Activity active"].waitForExistence(timeout: 5), app.staticTexts["activity.preview.status"].label)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1)
        let island = XCTAttachment(screenshot: XCUIApplication(bundleIdentifier: "com.apple.springboard").screenshot())
        island.name = "Download Live Activity · Dynamic Island"; island.lifetime = .keepAlways; add(island)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        Thread.sleep(forTimeInterval: 1) // Wait for the SpringBoard activation transition before tapping.
        app.buttons["End Live Activity"].tap()
        XCTAssertTrue(app.staticTexts["Ending Live Activity"].waitForExistence(timeout: 2) || app.staticTexts["Live Activity ended"].exists)
        XCTAssertTrue(app.staticTexts["Live Activity ended"].waitForExistence(timeout: 20))
    }

    @MainActor func testLiveAndMoreNavigation() {
        let app = XCUIApplication()
        app.launch()
        let live = app.tabBars.buttons["Live"]
        XCTAssertTrue(live.waitForExistence(timeout: 15))
        XCTAssertTrue(NSPredicate(format: "hittable == true").evaluate(with: live) || XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: live)], timeout: 15) == .completed)
        live.tap()
        XCTAssertTrue(app.staticTexts["Live TV"].waitForExistence(timeout: 10))
        let liveScreenshot = XCTAttachment(screenshot: app.screenshot())
        liveScreenshot.name = "Velagram Live TV"
        liveScreenshot.lifetime = .keepAlways
        add(liveScreenshot)
        app.tabBars.buttons["More"].tap()
        XCTAssertTrue(app.staticTexts["Jellyfin & Emby"].waitForExistence(timeout: 5))
        app.staticTexts["Files & direct streams"].tap()
        XCTAssertTrue(app.buttons["Play stream"].waitForExistence(timeout: 5))
        let filesScreenshot = XCTAttachment(screenshot: app.screenshot())
        filesScreenshot.name = "Velagram Files"
        filesScreenshot.lifetime = .keepAlways
        add(filesScreenshot)
    }
    @MainActor func testTelegramAccountRemainsAvailableUnderMore() {
        let app = XCUIApplication()
        app.launch()
        let more = app.tabBars.buttons["More"]
        XCTAssertTrue(more.waitForExistence(timeout: 30))
        more.tap()
        app.staticTexts["Telegram account & files"].tap()
        XCTAssertTrue(app.navigationBars["Telegram"].waitForExistence(timeout: 15))
    }

    @MainActor func testCatalogOpensCombinedSourcePicker() throws {
        let app = XCUIApplication()
        app.launch()
        let candidates = app.buttons.matching(identifier: "View Details")
        XCTAssertTrue(candidates.firstMatch.waitForExistence(timeout: 45))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            candidates.allElementsBoundByIndex.contains { $0.isHittable }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        let details = try XCTUnwrap(candidates.allElementsBoundByIndex.first { $0.isHittable })
        details.tap()
        let play = app.buttons["catalog.chooseSource"]
        XCTAssertTrue(play.waitForExistence(timeout: 30))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: play)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 30), .completed)
        play.tap()
        XCTAssertTrue(app.navigationBars["Sources"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Choose a source to play"].exists)
        XCTAssertTrue(app.segmentedControls.buttons["Telegram"].exists)
        XCTAssertTrue(app.segmentedControls.buttons["Web"].exists)
        app.navigationBars.buttons.firstMatch.tap()
    }
    @MainActor func testLiveSourcesMenuAndHorizontalSwipes() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_DIRECT"] = "1"
        app.launchEnvironment["VELAGRAM_IPTV_PLAYER_FIXTURE"] = "1"
        app.launchEnvironment["VELAGRAM_IPTV_SOURCES_FIXTURE"] = "1"
        app.launch()
        let menu = app.buttons["live.changeSource"]
        func revealControls() {
            if !menu.isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap() }
            XCTAssertTrue(menu.waitForExistence(timeout: 10))
        }
        XCTAssertTrue(app.otherElements["Video"].waitForExistence(timeout: 15))
        revealControls()
        XCTAssertEqual(menu.value as? String, "News One")
        menu.tap()
        app.buttons["News One - (גיבוי 2)"].tap()
        revealControls()
        XCTAssertEqual(menu.value as? String, "News One - (גיבוי 2)")
        XCTAssertEqual(app.staticTexts["live.sourceName"].label, "גיבוי 2")
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7))
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.7))
        left.press(forDuration: 0.05, thenDragTo: right)
        revealControls()
        XCTAssertEqual(menu.value as? String, "News One - (גיבוי 3)")
        XCTAssertEqual(app.staticTexts["live.sourceName"].label, "גיבוי 3")
        right.press(forDuration: 0.05, thenDragTo: left)
        revealControls()
        XCTAssertEqual(menu.value as? String, "News One - (גיבוי 2)")
        XCTAssertEqual(app.staticTexts["live.sourceName"].label, "גיבוי 2")
        XCTAssertTrue(app.staticTexts["Morning news"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Combined channel source controls"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testLiveChannelSwipesAndFocusedEPG() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_DIRECT"] = "1"
        app.launchEnvironment["VELAGRAM_IPTV_PLAYER_FIXTURE"] = "1"
        app.launch()
        if !app.buttons["live.epg"].exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap() }
        XCTAssertTrue(app.staticTexts["Morning news"].waitForExistence(timeout: 15))
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.7))
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.3))
        low.press(forDuration: 0.05, thenDragTo: high)
        if !app.buttons["live.epg"].exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap() }
        XCTAssertTrue(app.staticTexts["News Two"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Sports roundup"].exists)
        high.press(forDuration: 0.05, thenDragTo: low)
        if !app.buttons["live.epg"].exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap() }
        XCTAssertTrue(app.staticTexts["News One"].waitForExistence(timeout: 10))
        if !app.buttons["live.epg"].exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap() }
        XCTAssertTrue(app.buttons["live.epg"].waitForExistence(timeout: 5))
        app.buttons["live.epg"].tap()
        XCTAssertTrue(app.otherElements["epg.onNow"].firstMatch.waitForExistence(timeout: 5) || app.staticTexts["On now"].isHittable)
        XCTAssertTrue(app.staticTexts["On now"].isHittable)
        XCTAssertTrue(app.navigationBars["News One"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Sports roundup"].exists)
        app.buttons["Full EPG"].tap()
        XCTAssertTrue(app.navigationBars["Program guide"].waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Full guide from live player"; shot.lifetime = .keepAlways; add(shot)
        let otherChannel = app.buttons.matching(NSPredicate(format: "label CONTAINS 'News Two'")).firstMatch
        XCTAssertTrue(otherChannel.waitForExistence(timeout: 5)); otherChannel.tap()
        if !app.buttons["live.epg"].exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap() }
        XCTAssertTrue(app.staticTexts["Sports roundup"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["live.epg"].exists)
        XCTAssertFalse(app.navigationBars["Program guide"].exists)
    }

    @MainActor func testLivePlayerNativeCloseDismissesPresentation() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_DIRECT"] = "1"
        app.launch()
        let close = app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Done', 'Close video'}")).firstMatch
        if !close.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.28)).tap() }
        XCTAssertTrue(close.waitForExistence(timeout: 15))
        close.tap()
        XCTAssertTrue(app.staticTexts["Playback closed"].waitForExistence(timeout: 5))
    }

    @MainActor func testPhysicalContinueWatchingLoadComparison() throws {
        try physicalContinueWatchingLoad(title: "Guardians of the Galaxy Vol. 3")
    }
    @MainActor func testPhysicalFringeContinueWatchingLoad() throws {
        try physicalContinueWatchingLoad(title: "Fringe")
    }
    @MainActor private func physicalContinueWatchingLoad(title: String) throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone verification")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-player.diagnosticsEnabled", "YES"]
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Home"].waitForExistence(timeout: 20), app.debugDescription)
        app.tabBars.buttons["Home"].tap()
        let all = app.buttons["Show All"].firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 15), app.debugDescription)
        all.tap()
        let list = XCTAttachment(string: app.debugDescription)
        list.name = "Actual Continue Watching titles"; list.lifetime = .keepAlways; add(list)
        let matches = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title + ","))
        XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        let movie = try XCTUnwrap(matches.allElementsBoundByIndex.last)
        movie.tap()
        let source = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ AND (label BEGINSWITH %@ OR label BEGINSWITH %@)", ".mp4", "Downloaded", "Cached")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 30), app.debugDescription)
        for _ in 0..<5 where !source.isHittable { app.swipeUp() }
        let scanner = XCTAttachment(string: app.debugDescription)
        scanner.name = "Actual Guardians scanner before playback"; scanner.lifetime = .keepAlways; add(scanner)
        Thread.sleep(forTimeInterval: 25)
        source.tap()
        Thread.sleep(forTimeInterval: 30)
        let playing = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        playing.name = "Actual Guardians playing"; playing.lifetime = .keepAlways; add(playing)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        let controls = XCTAttachment(string: app.debugDescription)
        controls.name = "Actual Guardians player controls"; controls.lifetime = .keepAlways; add(controls)
        let close = app.buttons["Close Button"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), app.debugDescription)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: close.frame.midX, dy: close.frame.midY)).tap()
        for _ in 0..<4 { app.swipeUp(); app.swipeDown() }
        Thread.sleep(forTimeInterval: 10)
        let closed = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        closed.name = "Actual \(title) scanner after closing and scrolling"; closed.lifetime = .keepAlways; add(closed)
        #endif
    }

    @MainActor func testPhysicalScannerNativePiPRoundTrip() throws {
        try physicalScannerPiPRoundTrip(title: "Guardians of the Galaxy Vol. 3")
    }
    @MainActor func testPhysicalFringeScannerPiPRoundTrip() throws {
        try physicalScannerPiPRoundTrip(title: "Fringe")
    }
    @MainActor private func physicalScannerPiPRoundTrip(title: String) throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone verification")
        #else
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["-player.diagnosticsEnabled", "YES"]
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Home"].waitForExistence(timeout: 20), app.debugDescription)
        app.tabBars.buttons["Home"].tap()
        let all = app.buttons["Show All"].firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 15), app.debugDescription)
        all.tap()
        let movies = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title + ","))
        XCTAssertTrue(movies.firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        let movie = try XCTUnwrap(movies.allElementsBoundByIndex.last)
        movie.tap()
        let source = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ AND (identifier BEGINSWITH %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@)", ".mp4", "source.telegram.", "Downloaded", "Cached")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 90), app.debugDescription)
        for _ in 0..<5 where !source.isHittable { app.swipeUp() }
        let scanner = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        scanner.name = "Actual scanner source selection"; scanner.lifetime = .keepAlways; add(scanner)
        source.tap()
        let video = app.otherElements["Video"].firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 30), app.debugDescription)
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.staticTexts["Opening media…"])
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 40), .completed)
        Thread.sleep(forTimeInterval: 3)
        for cycle in 1...2 {
            XCUIDevice.shared.press(.home)
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let restore = springboard.buttons["Restore full screen"]
            XCTAssertTrue(restore.waitForExistence(timeout: 10), springboard.debugDescription)
            Thread.sleep(forTimeInterval: 4)
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16)).tap()
            XCTAssertTrue(restore.waitForExistence(timeout: 5))
            restore.tap()
            XCTAssertTrue(video.waitForExistence(timeout: 10), app.debugDescription)
            for orientation in [UIDeviceOrientation.portrait, .landscapeLeft, .portrait] {
                XCUIDevice.shared.orientation = orientation
                Thread.sleep(forTimeInterval: 2)
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "Actual scanner PiP cycle \(cycle) orientation \(orientation.rawValue)"
                shot.lifetime = .keepAlways; add(shot)
            }
        }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        let close = app.buttons["Close Button"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), app.debugDescription)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: close.frame.midX, dy: close.frame.midY)).tap()
        for _ in 0..<3 { app.swipeUp(); app.swipeDown() }
        #endif
    }

    @MainActor func testPhysicalApplePiPRoundTripAndRotation() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone verification")
        #else
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_RETRY_LAST_TELEGRAM"] = "1"
        app.launchArguments = ["-player.defaultPlaybackRate", "2", "-player.diagnosticsEnabled", "YES"]
        app.launch()
        XCTAssertTrue(app.otherElements["Video"].firstMatch.waitForExistence(timeout: 30), app.debugDescription)
        let ready = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        ready.name = "Physical Telegram playback before PiP"; ready.lifetime = .keepAlways; add(ready)
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let restore = springboard.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Full Screen", "Restore", "Return to")).firstMatch
        XCTAssertTrue(restore.waitForExistence(timeout: 10), springboard.debugDescription)
        Thread.sleep(forTimeInterval: 4)
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16)).tap()
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        restore.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(app.otherElements["Video"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        Thread.sleep(forTimeInterval: 2)
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            Thread.sleep(forTimeInterval: 1)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "Physical native PiP return and rotation \(orientation.rawValue)"
            shot.lifetime = .keepAlways; add(shot)
        }
        #endif
    }

    @MainActor func testNativePlayerSettingsAutoHideAndReturnOnTap() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "NativeInteraction", withExtension: "mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_CONTAINER"] = "mp4"
        app.launch()
        let settings = app.buttons["player.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["player.playPause"].exists)
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !settings.exists }, object: settings)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 10), .completed)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap()
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in settings.exists && settings.isHittable }, object: settings)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed, app.debugDescription)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Native player Vela settings control"; screenshot.lifetime = .keepAlways; add(screenshot)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Playback settings"].waitForExistence(timeout: 5))
        let skip = app.sliders["settings.doubleTapSkip"]
        for _ in 0..<6 where !skip.exists { app.swipeUp() }
        XCTAssertTrue(skip.exists)
    }

    @MainActor func testModernTelegramPlayerControlsAndGestures() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "TelegramInteraction", withExtension: "mkv"))
        let app = XCUIApplication()
        app.launchEnvironment["VELAGRAM_PLAYER_TEST_FIXTURE"] = try Data(contentsOf: url).base64EncodedString()
        app.launch()
        let playPause = app.buttons["player.playPause"]
        XCTAssertTrue(playPause.waitForExistence(timeout: 15))
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Pause'"), object: playPause)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 10), .completed)
        let video = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        video.doubleTap()
        if !playPause.exists { video.tap() }
        let paused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Play'"), object: playPause)
        XCTAssertEqual(XCTWaiter.wait(for: [paused], timeout: 5), .completed)
        playPause.doubleTap()
        let resumed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Pause'"), object: playPause)
        XCTAssertEqual(XCTWaiter.wait(for: [resumed], timeout: 5), .completed)
        playPause.doubleTap()
        let pausedAgain = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Play'"), object: playPause)
        XCTAssertEqual(XCTWaiter.wait(for: [pausedAgain], timeout: 5), .completed)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.35)).doubleTap()
        if !app.sliders["player.timeline"].exists { video.tap() }
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value MATCHES %@", "0:(1[5-9]|2[0-9])"), object: app.sliders["player.timeline"])
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 5), .completed)
        app.buttons["player.settings"].tap()
        XCTAssertTrue(app.navigationBars["Playback settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Open subtitle file…"].exists)
        app.buttons["Done"].tap()
        app.buttons["player.subtitles"].tap()
        XCTAssertTrue(app.buttons["Find or import subtitles…"].waitForExistence(timeout: 5))
        app.buttons["Find or import subtitles…"].tap()
        XCTAssertTrue(app.navigationBars["Subtitles"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Audio delay"].exists)
        app.buttons["Done"].tap()
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Velagram modern player — generated media"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

}
