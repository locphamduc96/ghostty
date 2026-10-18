import CoreMedia
import Foundation
import Testing
@testable import Ghostty

struct BackgroundVideoPlaylistTests {
    private let video1080 = """
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,CODECS="avc1.64002a",RESOLUTION=1920x1080,FRAME-RATE=60,AUDIO="234"
        https://example.com/video-1080.m3u8
        """

    /// YouTube puts `URI` before `TYPE=AUDIO` in its media lines, which is what
    /// made the audio group go unnoticed.
    private var youtubePlaylist: String {
        """
        #EXTM3U
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MEDIA:URI="https://example.com/audio-233.m3u8",TYPE=AUDIO,GROUP-ID="233",NAME="Default",DEFAULT=YES
        #EXT-X-MEDIA:URI="https://example.com/audio-234.m3u8",TYPE=AUDIO,GROUP-ID="234",NAME="Default",DEFAULT=YES
        #EXT-X-STREAM-INF:BANDWIDTH=300000,CODECS="avc1.4d400c",RESOLUTION=426x240,FRAME-RATE=30,AUDIO="233"
        https://example.com/video-240.m3u8
        \(video1080)
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,CODECS="vp09.00.40.08",RESOLUTION=1920x1080,FRAME-RATE=60,AUDIO="234"
        https://example.com/video-1080-vp9.m3u8
        """
    }

    @Test func audioGroupWithUriFirst() {
        #expect(PlaylistLoader.bestVariantHasAudioGroup(youtubePlaylist, maxFps: 60))
    }

    @Test func audioGroupWithTypeFirst() {
        let playlist = """
            #EXTM3U
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",NAME="Default",URI="https://example.com/audio-234.m3u8"
            \(video1080)
            """
        #expect(PlaylistLoader.bestVariantHasAudioGroup(playlist, maxFps: 60))
    }

    @Test func narrowKeepsTheAudioGroupOfTheBestVariant() throws {
        let data = try #require(PlaylistLoader.narrow(youtubePlaylist, maxFps: 60))
        let narrowed = try #require(String(data: data, encoding: .utf8))
        #expect(narrowed.contains("#EXT-X-MEDIA:URI=\"https://example.com/audio-234.m3u8\",TYPE=AUDIO"))
        #expect(narrowed.contains("https://example.com/video-1080.m3u8"))
        #expect(!narrowed.contains("audio-233"))
        #expect(!narrowed.contains("video-240"))
        #expect(!narrowed.contains("vp09"))
    }

    @Test func muxedVariantHasNoAudioGroup() {
        let playlist = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=4500000,CODECS="mp4a.40.2,avc1.64002a",RESOLUTION=1920x1080,FRAME-RATE=30
            https://example.com/muxed-1080.m3u8
            """
        #expect(!PlaylistLoader.bestVariantHasAudioGroup(playlist, maxFps: 60))
    }

    @Test func audioGroupWithoutMediaLine() {
        let playlist = """
            #EXTM3U
            #EXT-X-MEDIA:URI="https://example.com/audio-233.m3u8",TYPE=AUDIO,GROUP-ID="233",NAME="Default"
            \(video1080)
            """
        #expect(!PlaylistLoader.bestVariantHasAudioGroup(playlist, maxFps: 60))
    }

    @Test func frameRateCapChoosesTheVariant() {
        let playlist = """
            #EXTM3U
            #EXT-X-MEDIA:URI="https://example.com/audio-233.m3u8",TYPE=AUDIO,GROUP-ID="233",NAME="Default"
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,CODECS="avc1.4d401f",RESOLUTION=1280x720,FRAME-RATE=30,AUDIO="233"
            https://example.com/video-720.m3u8
            \(video1080)
            """
        // At 60 the best variant is the 1080p one, whose group is missing.
        #expect(!PlaylistLoader.bestVariantHasAudioGroup(playlist, maxFps: 60))
        #expect(PlaylistLoader.bestVariantHasAudioGroup(playlist, maxFps: 30))
    }
}

struct BackgroundVideoPositionsTests {
    private let suiteName = "BackgroundVideoPositionsTests-\(UUID().uuidString)"

    /// Runs `body` on a store backed by a throwaway defaults domain.
    private func withStore(_ body: (BackgroundVideoPositions) throws -> Void) throws {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(BackgroundVideoPositions(defaults: defaults))
    }

    @Test func saveAndLoad() throws {
        try withStore { positions in
            positions.save(754.5, for: "https://youtu.be/abc")
            #expect(positions.position(for: "https://youtu.be/abc") == 754.5)
            #expect(positions.position(for: "https://youtu.be/other") == nil)
        }
    }

    @Test func linksAreTrimmed() throws {
        try withStore { positions in
            positions.save(30, for: "  https://youtu.be/abc\n")
            #expect(positions.position(for: "https://youtu.be/abc") == 30)
            positions.save(45, for: "https://youtu.be/abc ")
            #expect(positions.position(for: " https://youtu.be/abc") == 45)
        }
    }

    @Test func differentSpellingsOfALinkAreDifferentVideos() throws {
        try withStore { positions in
            positions.save(30, for: "https://youtu.be/abc")
            #expect(positions.position(for: "https://www.youtube.com/watch?v=abc") == nil)
        }
    }

    @Test func blankLinkIsNotSaved() throws {
        try withStore { positions in
            positions.save(30, for: " \n")
            #expect(positions.position(for: "") == nil)
        }
    }

    @Test func remove() throws {
        try withStore { positions in
            positions.save(30, for: "a")
            positions.save(40, for: "b")
            positions.remove(for: " a ")
            #expect(positions.position(for: "a") == nil)
            #expect(positions.position(for: "b") == 40)
        }
    }

    @Test func keepsTheMostRecentEntries() throws {
        try withStore { positions in
            let start = Date(timeIntervalSince1970: 1_000_000)
            let total = BackgroundVideoPositions.maxEntries + 5
            for index in 0..<total {
                positions.save(Double(index + 1), for: "video-\(index)", at: start.addingTimeInterval(Double(index)))
            }
            for index in 0..<5 {
                #expect(positions.position(for: "video-\(index)") == nil)
            }
            for index in 5..<total {
                #expect(positions.position(for: "video-\(index)") == Double(index + 1))
            }
        }
    }

    @Test func updatingAnOldEntryMakesItRecent() throws {
        try withStore { positions in
            let start = Date(timeIntervalSince1970: 1_000_000)
            for index in 0..<BackgroundVideoPositions.maxEntries {
                positions.save(10, for: "video-\(index)", at: start.addingTimeInterval(Double(index)))
            }
            positions.save(99, for: "video-0", at: start.addingTimeInterval(1000))
            positions.save(10, for: "video-new", at: start.addingTimeInterval(1001))
            #expect(positions.position(for: "video-0") == 99)
            #expect(positions.position(for: "video-1") == nil)
            #expect(positions.position(for: "video-new") == 10)
        }
    }

    @Test func resumeRule() {
        #expect(!BackgroundVideoPositions.shouldResume(at: 0, duration: 600))
        #expect(!BackgroundVideoPositions.shouldResume(at: 595, duration: 600))
        #expect(!BackgroundVideoPositions.shouldResume(at: 590, duration: 600))
        #expect(!BackgroundVideoPositions.shouldResume(at: 700, duration: 600))
        #expect(BackgroundVideoPositions.shouldResume(at: 300, duration: 600))
        #expect(BackgroundVideoPositions.shouldResume(at: 589.5, duration: 600))
        #expect(!BackgroundVideoPositions.shouldResume(at: 300, duration: .infinity))
        #expect(!BackgroundVideoPositions.shouldResume(at: 300, duration: .nan))
    }

    @Test func resumePositionOfAStoredLink() throws {
        try withStore { positions in
            positions.save(300, for: "video")
            #expect(positions.resumePosition(for: "video", duration: 600) == 300)
            #expect(positions.resumePosition(for: "video", duration: .infinity) == nil)
            #expect(positions.resumePosition(for: "other", duration: 600) == nil)
            // A live stream must not drop what was stored for the same link.
            #expect(positions.position(for: "video") == 300)
        }
    }

    @Test func positionInTheLastSecondsIsForgotten() throws {
        try withStore { positions in
            positions.save(595, for: "video")
            #expect(positions.resumePosition(for: "video", duration: 600) == nil)
            #expect(positions.position(for: "video") == nil)
        }
    }
}

struct BackgroundVideoProgressRowTests {
    @Test func shortVideosUseMinutes() {
        #expect(BackgroundVideoProgressRow.format(0, duration: 754) == "0:00")
        #expect(BackgroundVideoProgressRow.format(65.9, duration: 754) == "1:05")
        #expect(BackgroundVideoProgressRow.format(754, duration: 754) == "12:34")
    }

    @Test func longVideosUseHours() {
        #expect(BackgroundVideoProgressRow.format(0, duration: 5025) == "0:00:00")
        #expect(BackgroundVideoProgressRow.format(754, duration: 5025) == "0:12:34")
        #expect(BackgroundVideoProgressRow.format(5025, duration: 5025) == "1:23:45")
    }

    @Test func invalidTimesShowZero() {
        #expect(BackgroundVideoProgressRow.format(.nan, duration: 60) == "0:00")
        #expect(BackgroundVideoProgressRow.format(-5, duration: 60) == "0:00")
    }
}

struct BackgroundVideoProgressDurationTests {
    @Test func finiteLength() {
        #expect(BackgroundVideoProgress.Duration(CMTime(seconds: 90, preferredTimescale: 600)) == .finite(90))
    }

    @Test func indefiniteLengthIsLive() {
        #expect(BackgroundVideoProgress.Duration(.indefinite) == .live)
        #expect(BackgroundVideoProgress.Duration(.positiveInfinity) == .live)
    }

    @Test func unknownLengthIsUnavailable() {
        #expect(BackgroundVideoProgress.Duration(.invalid) == .unavailable)
        #expect(BackgroundVideoProgress.Duration(.zero) == .unavailable)
        #expect(BackgroundVideoProgress.Duration(.negativeInfinity) == .unavailable)
    }
}
