import XCTest
@testable import Faders

/// The slider → loudness curve.
final class VolumeCurveTests: XCTestCase {

    func testEndsStayPut() {
        XCTAssertEqual(AppVolumeTap.gain(forLevel: 0), 0)
        XCTAssertEqual(AppVolumeTap.gain(forLevel: 1), 1)
    }

    /// Half way sounds about half as loud: a quarter of the signal, −12 dB.
    func testHalfWayIsAQuarterOfTheSignal() {
        XCTAssertEqual(AppVolumeTap.gain(forLevel: 0.5), 0.25, accuracy: 1e-6)
    }

    func testOutOfRangeLevelsAreClamped() {
        XCTAssertEqual(AppVolumeTap.gain(forLevel: -0.2), 0)
        XCTAssertEqual(AppVolumeTap.gain(forLevel: 1.5), 1)
    }

    func testAlwaysGetsLouderAsTheSliderGoesUp() {
        let gains = stride(from: Float(0), through: 1, by: 0.05).map(AppVolumeTap.gain(forLevel:))
        XCTAssertEqual(gains, gains.sorted())
        XCTAssertEqual(Set(gains).count, gains.count)
    }
}

/// The input streams Faders tells Core Audio it uses: only the tap's, so the
/// output's microphone can stay off.
final class InputStreamUsageTests: XCTestCase {

    /// AirPods: the microphone's stream comes first, then the tap's.
    func testTheMicrophoneGoesOff() {
        XCTAssertEqual(AppVolumeTap.inputStreamUsage(streamCount: 2, tapBuffers: 1..<2), [0, 1])
    }

    func testEveryDeviceInputGoesOff() {
        XCTAssertEqual(AppVolumeTap.inputStreamUsage(streamCount: 4, tapBuffers: 2..<4), [0, 0, 1, 1])
    }

    /// Speakers have no inputs, so there's nothing to tell Core Audio.
    func testNothingToDoWithoutAMicrophone() {
        XCTAssertNil(AppVolumeTap.inputStreamUsage(streamCount: 1, tapBuffers: 0..<1))
    }

    /// Only streams known to be the device's go off.
    func testAnUnexpectedStreamAfterTheTapStaysOn() {
        XCTAssertEqual(AppVolumeTap.inputStreamUsage(streamCount: 3, tapBuffers: 1..<2), [0, 1, 1])
    }

    /// Fewer streams than the layout expects, or none read at all: switching
    /// them all off could silence the tap, so better leave them alone.
    func testNeverSwitchesOffTheTap() {
        XCTAssertNil(AppVolumeTap.inputStreamUsage(streamCount: 1, tapBuffers: 1..<2))
        XCTAssertNil(AppVolumeTap.inputStreamUsage(streamCount: 0, tapBuffers: 1..<2))
    }
}

/// How the renderer tells real sound from the silence macOS hands over when
/// Faders isn't allowed to hear an app.
final class HeardSoundTests: XCTestCase {

    private let stereo = RenderLayout(tapBuffers: 0..<1, left: 0, right: 1)

    private func render(_ renderer: TapRenderer, input: BufferListFixture) {
        let output = BufferListFixture(channelsPerBuffer: [2], frames: input.frames)
        renderer.render(from: input.pointer, to: output.pointer)
    }

    func testSilenceIsNotSound() {
        let renderer = TapRenderer(gain: 0.5, layout: stereo)
        render(renderer, input: BufferListFixture(channelsPerBuffer: [2], frames: 64))
        XCTAssertFalse(renderer.hasHeardSound)
    }

    func testOneNonZeroSampleIsSound() {
        let renderer = TapRenderer(gain: 0.5, layout: stereo)
        let input = BufferListFixture(channelsPerBuffer: [2], frames: 64)
        input[0, 1, 63] = 0.001
        render(renderer, input: input)
        XCTAssertTrue(renderer.hasHeardSound)
    }

    func testStaysTrueThroughLaterSilence() {
        let renderer = TapRenderer(gain: 0.5, layout: stereo)
        render(renderer, input: BufferListFixture(channelsPerBuffer: [2], frames: 8, fill: 0.2))
        render(renderer, input: BufferListFixture(channelsPerBuffer: [2], frames: 8))
        XCTAssertTrue(renderer.hasHeardSound)
    }

    /// Sound turned all the way down is still sound: the check reads the tap, not the output.
    func testCountsEvenAtZeroGain() {
        let renderer = TapRenderer(gain: 0, layout: stereo)
        render(renderer, input: BufferListFixture(channelsPerBuffer: [2], frames: 8, fill: 0.2))
        XCTAssertTrue(renderer.hasHeardSound)
    }

    /// Should AirPods' microphone be live after all, it must not pass for the app's sound.
    func testDeviceMicrophoneDoesNotCount() {
        let renderer = TapRenderer(gain: 1, layout: RenderLayout(tapBuffers: 1..<2, left: 0, right: 1))
        let input = BufferListFixture(channelsPerBuffer: [1, 2], frames: 8)
        input.fill(buffer: 0, channel: 0, with: 0.3)   // the mic
        render(renderer, input: input)
        XCTAssertFalse(renderer.hasHeardSound)
    }
}

/// Grouping helper processes with the app they belong to, by where they live.
final class BundleContainmentTests: XCTestCase {

    private let apps = ["/Applications/Google Chrome.app", "/Applications/Discord.app", "/Applications/Disc.app"]

    func testHelperInsideItsApp() {
        let helper = "/Applications/Discord.app/Contents/Frameworks/Discord Helper (Renderer).app/Contents/MacOS/Discord Helper (Renderer)"
        XCTAssertEqual(AudioAppScanner.bundle(containing: helper, among: apps), "/Applications/Discord.app")
    }

    /// "/Applications/Disc.app" must not claim "/Applications/Disc.app2/…".
    func testNamePrefixIsNotContainment() {
        XCTAssertNil(AudioAppScanner.bundle(containing: "/Applications/Disc.app2/Contents/MacOS/x", among: apps))
    }

    func testToolOutsideAnyApp() {
        XCTAssertNil(AudioAppScanner.bundle(containing: "/usr/bin/afplay", among: apps))
    }

    func testInnermostBundleWins() {
        let nested = ["/Applications/Suite.app", "/Applications/Suite.app/Contents/Applications/Player.app"]
        let path = "/Applications/Suite.app/Contents/Applications/Player.app/Contents/MacOS/Player"
        XCTAssertEqual(AudioAppScanner.bundle(containing: path, among: nested), nested[1])
    }
}

/// Remembered per-app levels.
final class AppSettingTests: XCTestCase {

    private var defaults: UserDefaults!
    private let suite = "FadersTests.AppSetting"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testMutedMeansSilentButKeepsTheLevel() {
        let setting = AppSetting(volume: 0.4, isMuted: true)
        XCTAssertEqual(setting.effectiveVolume, 0)
        XCTAssertEqual(setting.volume, 0.4)
        XCTAssertTrue(setting.isCustom)
    }

    func testFullVolumeIsTheDefault() {
        XCTAssertFalse(AppSetting().isCustom)
    }

    func testRoundTripKeepsOnlyCustomLevels() {
        AppSetting.saveAll([
            "com.spotify.client": AppSetting(volume: 0.3, isMuted: false),
            "com.google.Chrome": AppSetting(volume: 0.8, isMuted: true),
            "com.apple.Music": AppSetting(volume: 1, isMuted: false),   // default: not stored
        ], to: defaults)

        let loaded = AppSetting.loadAll(from: defaults)
        XCTAssertEqual(Set(loaded.keys), ["com.spotify.client", "com.google.Chrome"])
        XCTAssertEqual(loaded["com.spotify.client"]?.volume, 0.3)
        XCTAssertEqual(loaded["com.google.Chrome"]?.isMuted, true)
    }

    func testNothingSavedLoadsEmpty() {
        XCTAssertTrue(AppSetting.loadAll(from: defaults).isEmpty)
    }

    /// A damaged or older settings file must not crash the app or invent levels.
    func testUnreadableDataLoadsEmpty() {
        defaults.set(Data("not json".utf8), forKey: "appSettings")
        XCTAssertTrue(AppSetting.loadAll(from: defaults).isEmpty)
    }
}

/// Giving WebKit's per-app processes to their app.
final class WebKitOwnerTests: XCTestCase {

    private let apps = ["Safari", "Finder", "Mail", "Safari Technology Preview"]

    func testNamedAfterItsApp() {
        XCTAssertEqual(AudioAppScanner.appName(in: "Safari Graphics and Media", among: apps), "Safari")
        XCTAssertEqual(AudioAppScanner.appName(in: "Mail Graphics and Media", among: apps), "Mail")
    }

    func testOtherWordOrder() {
        XCTAssertEqual(AudioAppScanner.appName(in: "Gráficos y multimedia de Safari", among: apps), "Safari")
    }

    func testLongestNameWins() {
        XCTAssertEqual(
            AudioAppScanner.appName(in: "Safari Technology Preview Graphics and Media", among: apps),
            "Safari Technology Preview"
        )
    }

    func testWholeWordsOnly() {
        XCTAssertNil(AudioAppScanner.appName(in: "Mailbox Graphics and Media", among: apps))
    }

    func testNotAnApp() {
        XCTAssertNil(AudioAppScanner.appName(in: "WebThumbnailExtension Graphics and Media", among: apps))
    }
}

/// Which changes of the output's sample rate rebuild the taps (AirPods
/// switching to call quality and back).
final class RateChangeTests: XCTestCase {

    private let start = Date(timeIntervalSinceReferenceDate: 0)

    func testCallQualityRebuilds() {
        var rates = RateChangeGuard(rate: 48_000)
        XCTAssertEqual(rates.check(24_000, hasTaps: true, at: start), .rebuild)
        XCTAssertEqual(rates.rate, 24_000)
    }

    /// Core Audio also sends notifications that change nothing.
    func testSameRateIsNoChange() {
        var rates = RateChangeGuard(rate: 48_000)
        XCTAssertEqual(rates.check(48_000, hasTaps: true, at: start), .ignore)
    }

    /// A failed reading must not become the baseline, or the real change
    /// after it would look like no change.
    func testFailedReadingIsIgnoredAndNotRemembered() {
        var rates = RateChangeGuard(rate: 48_000)
        XCTAssertEqual(rates.check(0, hasTaps: true, at: start), .ignore)
        XCTAssertEqual(rates.rate, 48_000)
        XCTAssertEqual(rates.check(24_000, hasTaps: true, at: start + 1), .rebuild)
    }

    /// If the rate couldn't be read when the output was chosen, the taps may
    /// have been built at any rate, so the first real reading counts.
    func testUnknownStartingRate() {
        var rates = RateChangeGuard(rate: 0)
        XCTAssertEqual(rates.check(48_000, hasTaps: true, at: start), .rebuild)
    }

    /// No taps, nothing to rebuild; but taps built later get the new rate, so
    /// it's remembered.
    func testWithoutTapsTheRateIsOnlyRemembered() {
        var rates = RateChangeGuard(rate: 48_000)
        XCTAssertEqual(rates.check(24_000, hasTaps: false, at: start), .ignore)
        XCTAssertEqual(rates.check(24_000, hasTaps: true, at: start + 1), .ignore)
        XCTAssertEqual(rates.check(48_000, hasTaps: true, at: start + 2), .rebuild)
    }

    /// Building taps can itself switch AirPods to call quality and back. The
    /// fourth change within a minute stops the rebuilding, for good.
    func testStopsGoingRoundInCircles() {
        var rates = RateChangeGuard(rate: 48_000)
        XCTAssertEqual(rates.check(24_000, hasTaps: true, at: start), .rebuild)
        XCTAssertEqual(rates.check(48_000, hasTaps: true, at: start + 10), .rebuild)
        XCTAssertEqual(rates.check(24_000, hasTaps: true, at: start + 20), .rebuild)
        XCTAssertEqual(rates.check(48_000, hasTaps: true, at: start + 30), .stop)
        XCTAssertEqual(rates.check(24_000, hasTaps: true, at: start + 600), .ignore)
    }

    /// Only the last minute counts: a change every 25 s never reaches the limit.
    func testChangesSpreadOutKeepRebuilding() {
        var rates = RateChangeGuard(rate: 48_000)
        for change in 0..<12 {
            let rate: Double = change.isMultiple(of: 2) ? 24_000 : 48_000
            XCTAssertEqual(rates.check(rate, hasTaps: true, at: start + Double(change) * 25), .rebuild, "change \(change)")
        }
    }
}

/// Noticing a tap whose callback stopped coming while its app plays. The
/// mixer looks once a second, so the tests do too.
final class TapWatchdogTests: XCTestCase {

    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func look(
        _ watchdog: inout TapWatchdog, at second: Double, callbacks: Int, isPlaying: Bool = true, app: String = "app"
    ) -> TapWatchdog.Verdict {
        watchdog.check(app, callbacks: callbacks, isPlaying: isPlaying, at: start + second)
    }

    func testRunningTapIsLeftAlone() {
        var watchdog = TapWatchdog()
        for second in 0..<10 {
            XCTAssertEqual(look(&watchdog, at: Double(second), callbacks: second * 90), .wait)
        }
    }

    /// The device idles on purpose while its app plays nothing.
    func testQuietAppIsLeftAlone() {
        var watchdog = TapWatchdog()
        for second in 0..<10 {
            XCTAssertEqual(look(&watchdog, at: Double(second), callbacks: 500, isPlaying: false), .wait)
        }
    }

    func testStalledTapIsRebuiltAfterTwoSeconds() {
        var watchdog = TapWatchdog()
        XCTAssertEqual(look(&watchdog, at: 0, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 1, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 500), .rebuild)
    }

    /// The clock starts at the first look that finds the app playing, not
    /// at the last callback before it started.
    func testClockStartsWhenTheAppPlays() {
        var watchdog = TapWatchdog()
        XCTAssertEqual(look(&watchdog, at: 0, callbacks: 500, isPlaying: false), .wait)
        XCTAssertEqual(look(&watchdog, at: 1, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 3, callbacks: 500), .rebuild)
    }

    /// A tap that stalls again after its rebuild, without ever running, means
    /// the app is better off at its own volume.
    func testRebuiltTapThatStallsTooIsGivenUp() {
        var watchdog = TapWatchdog()
        XCTAssertEqual(look(&watchdog, at: 0, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 1, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 500), .rebuild)

        watchdog.restart("app")   // the new tap starts reading; its count starts at zero
        XCTAssertEqual(look(&watchdog, at: 3, callbacks: 0), .wait)
        XCTAssertEqual(look(&watchdog, at: 4, callbacks: 0), .wait)
        XCTAssertEqual(look(&watchdog, at: 5, callbacks: 0), .giveUp)
    }

    /// Once the rebuilt tap runs, a later stall gets a rebuild again.
    func testRunningAgainEarnsAnotherRebuild() {
        var watchdog = TapWatchdog()
        XCTAssertEqual(look(&watchdog, at: 0, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 1, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 500), .rebuild)

        watchdog.restart("app")
        XCTAssertEqual(look(&watchdog, at: 3, callbacks: 0), .wait)
        XCTAssertEqual(look(&watchdog, at: 4, callbacks: 90), .wait)    // it runs
        XCTAssertEqual(look(&watchdog, at: 5, callbacks: 90), .wait)
        XCTAssertEqual(look(&watchdog, at: 6, callbacks: 90), .rebuild)
    }

    /// After the Mac sleeps, the first look finds the old count. That gap
    /// isn't a stall; a stall after it still is.
    func testSleepIsNotAStall() {
        var watchdog = TapWatchdog()
        XCTAssertEqual(look(&watchdog, at: 0, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 1, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 3_600, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 3_601, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 3_602, callbacks: 500), .rebuild)
    }

    /// A tap that has just started reading gets the full two seconds.
    func testRestartTimesAfresh() {
        var watchdog = TapWatchdog()
        XCTAssertEqual(look(&watchdog, at: 0, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 1, callbacks: 500), .wait)
        watchdog.restart("app")
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 3, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 4, callbacks: 500), .rebuild)
    }

    /// An app whose tap went away (back to 100%, say) starts over.
    func testForgottenAppStartsOver() {
        var watchdog = TapWatchdog()
        XCTAssertEqual(look(&watchdog, at: 0, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 1, callbacks: 500), .wait)
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 500), .rebuild)

        watchdog.forget("app")
        XCTAssertEqual(look(&watchdog, at: 3, callbacks: 0), .wait)
        XCTAssertEqual(look(&watchdog, at: 4, callbacks: 0), .wait)
        XCTAssertEqual(look(&watchdog, at: 5, callbacks: 0), .rebuild)
    }

    func testAppsAreWatchedSeparately() {
        var watchdog = TapWatchdog()
        for second in 0..<2 {
            XCTAssertEqual(look(&watchdog, at: Double(second), callbacks: 500, app: "stuck"), .wait)
            XCTAssertEqual(look(&watchdog, at: Double(second), callbacks: second * 90, app: "fine"), .wait)
        }
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 500, app: "stuck"), .rebuild)
        XCTAssertEqual(look(&watchdog, at: 2, callbacks: 180, app: "fine"), .wait)
    }
}
