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
