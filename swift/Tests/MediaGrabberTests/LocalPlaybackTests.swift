import AVFoundation
import XCTest
@testable import MediaGrabber

final class LocalPlaybackTests: XCTestCase {
    func testReferenceRelinkStopsWhenOriginalLocationBecomesReadable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.wav")
        let before = try await LocalPlayback.canRelinkReference(at: original)
        XCTAssertTrue(before)
        try Data([0]).write(to: original)
        let after = try await LocalPlayback.canRelinkReference(at: original)
        XCTAssertFalse(after)
        let remote = try XCTUnwrap(URL(string: "https://example.test/original.wav"))
        let remoteAllowed = try await LocalPlayback.canRelinkReference(at: remote)
        XCTAssertFalse(remoteAllowed)
    }

    func testLibraryAvailabilityRechecksReferencesAndDoesNotClaimPlayableMedia() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clip = directory.appendingPathComponent("clip.mp4")
        let initial = try await LocalPlayback.referenceAvailability(at: clip)
        XCTAssertEqual(initial, .unavailable)
        try Data([0]).write(to: clip)
        let restored = try await LocalPlayback.referenceAvailability(at: clip)
        XCTAssertEqual(restored, .readable)
        try FileManager.default.removeItem(at: clip)
        let missing = try await LocalPlayback.referenceAvailability(at: clip)
        XCTAssertEqual(missing, .unavailable)
        let remote = try XCTUnwrap(URL(string: "https://example.test/clip.mp4"))
        let rejected = try await LocalPlayback.referenceAvailability(at: remote)
        XCTAssertEqual(rejected, .unverified)
    }

    func testDriveNotificationsMatchTheRecordedMountOrTheExactPathBoundary() {
        let file = URL(fileURLWithPath: "/Volumes/Media/clip.mp4")
        let mount = URL(fileURLWithPath: "/Volumes/Media")
        let similar = URL(fileURLWithPath: "/Volumes/Media Backup")
        XCTAssertEqual(LocalPlayback.driveEvent(for: file, observedVolume: nil, eventVolume: mount, mounted: true), .reconnected)
        XCTAssertEqual(LocalPlayback.driveEvent(for: file, observedVolume: mount, eventVolume: similar, mounted: true), .unrelated)
        XCTAssertEqual(LocalPlayback.driveEvent(for: file, observedVolume: nil, eventVolume: similar, mounted: false), .unrelated)
        XCTAssertEqual(LocalPlayback.driveEvent(for: file, observedVolume: mount, eventVolume: mount, mounted: false), .disconnected)
    }

    func testPlaybackStorageProbeDoesNotReadMetadataOnTheMainThread() async throws {
        let volume = URL(fileURLWithPath: "/Volumes/Media", isDirectory: true)
        let file = volume.appendingPathComponent("clip.wav")
        let observed = try await Task { @MainActor in
            try await LocalPlayback.inspectFile(at: file) { url in
                XCTAssertEqual(url, file)
                XCTAssertFalse(Thread.isMainThread, "A mounted drive lookup must not block the window")
                return volume
            }
        }.value
        XCTAssertEqual(observed, volume)
    }

    func testPlaybackFailureRechecksMissingFileBeforeOfferingUnsupportedFormatActions() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let readable = try await LocalPlayback.playbackFileUnavailable(at: file, playerReportedUnavailable: false)
        XCTAssertFalse(readable)
        try FileManager.default.removeItem(at: file)
        let missing = try await LocalPlayback.playbackFileUnavailable(at: file, playerReportedUnavailable: false)
        XCTAssertTrue(missing)
    }

    func testDurationLabelUsesOnlyFiniteMediaDuration() {
        XCTAssertNil(LocalPlayback.durationLabel(.nan))
        XCTAssertNil(LocalPlayback.durationLabel(.infinity))
        XCTAssertNil(LocalPlayback.durationLabel(-1))
        XCTAssertEqual(LocalPlayback.durationLabel(61.9), "1:01")
        XCTAssertEqual(LocalPlayback.durationLabel(3661), "1:01:01")
    }
    func testUnmountPathMatchDoesNotConfuseSiblingVolumes() {
        let volume = URL(fileURLWithPath: "/Volumes/Media", isDirectory: true)
        XCTAssertTrue(LocalPlayback.contains(URL(fileURLWithPath: "/Volumes/Media/folder/song.wav"), on: volume))
        XCTAssertFalse(LocalPlayback.contains(URL(fileURLWithPath: "/Volumes/Media Backup/song.wav"), on: volume))
        XCTAssertFalse(LocalPlayback.contains(URL(fileURLWithPath: "/Volumes/Media/../Other/song.wav"), on: volume))
    }

    func testReadabilityIsRecheckedAfterSelectedFileDisappears() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        try LocalPlayback.checkReadableFile(at: file)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try LocalPlayback.checkReadableFile(at: file)) {
            XCTAssertTrue(LocalPlayback.isUnavailable($0))
        }
    }

    func testMissingFileOffersLocationRecoveryButUnsupportedCodecDoesNot() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("wav")
        do {
            _ = try await LocalPlayback.asset(at: missing)
            XCTFail("No asset should load from a nonexistent file")
        } catch {
            XCTAssertTrue(LocalPlayback.isUnavailable(error))
        }
        XCTAssertFalse(LocalPlayback.isUnavailable(LocalPlayback.Failure.unsupported))
    }

    func testRemoteURLIsRejectedBeforeAssetLoad() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/media.mp4"))
        do {
            _ = try await LocalPlayback.asset(at: url)
            XCTFail("Remote input must not be handed to playback")
        } catch LocalPlayback.Failure.notLocal {
            // Expected before touching disk or network.
        }
    }

    func testRealAVFoundationReadsLocalPCMFixture() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        pcm.frameLength = 8_000
        let channel = try XCTUnwrap(pcm.floatChannelData?[0])
        for index in 0..<8_000 { channel[index] = 0 }
        do {
            let output = try AVAudioFile(forWriting: url, settings: format.settings)
            try output.write(from: pcm)
        }
        let (asset, volume) = try await LocalPlayback.prepare(at: url)
        let expectedVolume = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeURLKey]).volume
        XCTAssertNotNil(expectedVolume)
        XCTAssertEqual(volume, expectedVolume)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.05)
        let tracks = await PlaybackTracks.load(for: asset)
        XCTAssertFalse(tracks.groups.contains { $0.title == "Subtitles" })
        XCTAssertTrue(tracks.groups.allSatisfy { !$0.options.isEmpty })
    }
}
