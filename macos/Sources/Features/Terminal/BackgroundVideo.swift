import AppKit
import AVFoundation
import Combine
import CoreImage
import OSLog

/// Plays the `background-video` config behind terminal windows.
///
/// A single player is shared by every window. Each window only adds its own
/// `AVPlayerLayer`, so many tabs still decode one stream and play one audio
/// track. Page URLs (YouTube and the like) are resolved to a direct stream
/// with `yt-dlp`.
final class BackgroundVideoPlayer: ObservableObject {
    static let shared = BackgroundVideoPlayer()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: String(describing: BackgroundVideoPlayer.self)
    )

    let player: AVPlayer = {
        let player = AVPlayer()
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.preventsDisplaySleepDuringVideoPlayback = false
        return player
    }()

    @Published private(set) var source: String?

    /// Paused by hand from the Background Video panel or menu. Unlike the
    /// automatic pause, this holds even while a window showing the video is
    /// visible, until it is resumed or another video is played.
    @Published private(set) var isPaused = false

    /// From `background-video-play-in-background`.
    private(set) var playsInBackground = false

    /// From `background-video-max-fps`.
    private(set) var maxFps = 60

    /// Bumped on every source change or retry so late results from an older
    /// load are dropped.
    private var generation = 0
    private var retryDelay: TimeInterval = BackgroundVideoPlayer.initialRetryDelay
    private var itemObservers: [NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?
    private let views = NSHashTable<BackgroundVideoView>.weakObjects()

    /// AVAssetResourceLoader only holds its delegate weakly.
    private var playlistLoader: PlaylistLoader?

    /// Where playback is, for the Background Video panel. A separate object so
    /// its per-second updates don't redraw everything that watches the player.
    let progress = BackgroundVideoProgress()

    private let positions = BackgroundVideoPositions()
    private var timeObserver: Any?

    /// The link the current item was made for. `source` already holds the next
    /// link while the old item is still being replaced, so positions are saved
    /// under this one.
    private var itemSource: String?

    /// Set once a stored position has been seeked to, or when there was none.
    /// Until then the player sits near 0 and must not overwrite the stored one.
    private var canSavePosition = false

    /// Bumped on every seek, so the completion of a superseded one leaves the
    /// newer target alone.
    private var seekGeneration = 0
    private var lastPositionSave = ProcessInfo.processInfo.systemUptime

    /// Told once why `source` failed to load, so a bad link entered in the
    /// Background Video dialog doesn't fail silently. Cleared once it plays.
    private var failureHandler: (source: String, handler: (String) -> Void)?

    private static let progressInterval: TimeInterval = 1
    private static let positionSaveInterval: TimeInterval = 5

    /// Seeks don't need to land on an exact frame, which would cost a decode
    /// from the previous keyframe.
    private static let seekTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)

    private static let initialRetryDelay: TimeInterval = 5
    private static let maxRetryDelay: TimeInterval = 300

    /// A stream can stall without ever failing, for example when the server
    /// keeps redirecting, so an item that isn't ready by then counts as failed.
    private static let loadTimeout: TimeInterval = 30

    /// The largest frame the player may pick from an adaptive stream. The
    /// video is blurred and dimmed, so more pixels only cost CPU.
    private static let maxResolution = CGSize(width: 1920, height: 1080)

    init() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: Self.progressInterval, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            self?.tick(time)
        }

        // No queue, so the position is written before the app exits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.savePosition()
        }
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
    }

    func setSource(_ newSource: String?) {
        guard newSource != source else { return }
        source = newSource
        isPaused = false
        generation += 1
        retryDelay = Self.initialRetryDelay
        load()
    }

    func onNextFailure(of source: String, _ handler: @escaping (String) -> Void) {
        failureHandler = (source, handler)
    }

    private func reportFailure(_ message: String) {
        guard let failureHandler, failureHandler.source == source else { return }
        self.failureHandler = nil
        failureHandler.handler(message)
    }

    func setVolume(_ volume: Double) {
        player.volume = Float(volume)
        player.isMuted = volume <= 0
    }

    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        updatePlayback()
    }

    func setPlaysInBackground(_ enabled: Bool) {
        guard enabled != playsInBackground else { return }
        playsInBackground = enabled
        updatePlayback()
    }

    /// The frame rate is picked when the link is resolved, so a change
    /// resolves a web link again. Local files play at their own frame rate.
    func setMaxFps(_ fps: Int) {
        guard fps != maxFps else { return }
        maxFps = fps
        reloadWebLink()
    }

    /// Resolves a web link again, after the frame rate cap or the YouTube
    /// sign-in changed. A local file is left playing.
    func reloadWebLink() {
        guard let source, source.lowercased().hasPrefix("http") else { return }
        generation += 1
        retryDelay = Self.initialRetryDelay
        load()
    }

    /// Applies tint and blur to every window right away, for the sliders in
    /// the Background Video panel. The saved config catches up on reload.
    func preview(opacity: Double, blurRadius: Double) {
        for view in views.allObjects {
            view.tintOpacity = CGFloat(opacity)
            view.blurRadius = CGFloat(blurRadius)
        }
    }

    func register(_ view: BackgroundVideoView) {
        views.add(view)
        updatePlayback()
    }

    func unregister(_ view: BackgroundVideoView) {
        views.remove(view)
        updatePlayback()
    }

    /// Plays while at least one window showing the video is visible, or while
    /// any such window exists when `playsInBackground` is set. A manual pause
    /// overrides both.
    func updatePlayback() {
        let windows = views.allObjects.compactMap(\.window)
        let wanted = !windows.isEmpty
            && (playsInBackground || windows.contains { $0.occlusionState.contains(.visible) })
        if wanted && !isPaused && player.currentItem != nil {
            player.play()
        } else {
            if player.rate > 0 { savePosition() }
            player.pause()
        }
    }

    /// Jumps to a time in a video with a known length. Does nothing for live
    /// streams or while nothing is loaded.
    func seek(to seconds: TimeInterval) {
        guard let item = player.currentItem, item.status == .readyToPlay,
              case .finite(let duration) = progress.duration else { return }
        let target = min(max(seconds, 0), duration)
        seekGeneration += 1
        let generation = seekGeneration
        progress.beginSeek(to: target)
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: Self.seekTolerance,
            toleranceAfter: Self.seekTolerance
        ) { [weak self, weak item] _ in
            DispatchQueue.main.async {
                self?.finishSeek(generation, of: item)
            }
        }

        // A deliberate seek supersedes a resume still in flight, so the time
        // the user picked is the one worth remembering.
        canSavePosition = true
        savePosition(at: target)
    }

    private func load() {
        setItem(nil)
        guard let source else { return }

        let generation = self.generation
        let maxFps = self.maxFps
        DispatchQueue.global(qos: .utility).async {
            let result = Self.resolve(source, maxFps: maxFps)
            DispatchQueue.main.async {
                guard generation == self.generation else { return }
                switch result {
                case .success(let stream):
                    // Host and path only: the query holds a signature.
                    let target = (stream.url.host ?? "") + stream.url.path.prefix(60)
                    Self.logger.info("background-video playing \(target, privacy: .public)")
                    self.setItem(self.makeItem(for: stream), source: source)
                case .failure(let error):
                    Self.logger.warning("background-video unavailable: \(error.description, privacy: .public)")
                    self.reportFailure(error.description)
                    if error.isRetryable { self.scheduleRetry() }
                }
            }
        }
    }

    private func makeItem(for stream: Stream) -> AVPlayerItem {
        let item: AVPlayerItem
        if let playlist = stream.playlist {
            let loader = PlaylistLoader(playlist: playlist)
            let asset = AVURLAsset(url: PlaylistLoader.url)
            asset.resourceLoader.setDelegate(loader, queue: .main)
            playlistLoader = loader
            item = AVPlayerItem(asset: asset)
        } else {
            let headers = stream.headers
            let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            item = AVPlayerItem(asset: AVURLAsset(url: stream.url, options: options))
        }

        // Direct HLS links skip the playlist narrowing above, so cap what the
        // player may pick from them. Plain files play at their own size.
        item.preferredMaximumResolution = Self.maxResolution
        return item
    }

    /// `source` is the link `item` was made for. The position of the item being
    /// replaced is saved first, so reloads continue where they left off.
    private func setItem(_ item: AVPlayerItem?, source: String? = nil) {
        savePosition()
        itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
        itemObservers = []
        statusObservation = nil
        itemSource = source
        canSavePosition = false
        progress.reset()
        player.replaceCurrentItem(with: item)

        if let item {
            let center = NotificationCenter.default
            itemObservers = [
                center.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
                ) { [weak self, weak item] _ in
                    // A notification queued before the item was replaced is stale.
                    guard let self, let item, player.currentItem === item else { return }
                    // It loops, so the next play starts from the top.
                    if let source { positions.remove(for: source) }
                    player.seek(to: .zero)
                },
                center.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
                ) { [weak self, weak item] _ in
                    guard let self, let item, player.currentItem === item else { return }
                    Self.logger.warning("background-video stream stopped, reloading")
                    scheduleRetry()
                },
            ]
            statusObservation = item.observe(\.status) { [weak self] item, _ in
                let status = item.status
                let message = item.error?.localizedDescription ?? "unknown error"
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item else { return }
                    switch status {
                    case .readyToPlay:
                        self.retryDelay = Self.initialRetryDelay
                        self.failureHandler = nil
                        self.refreshDuration(of: item)
                    case .failed:
                        Self.logger.warning("background-video failed to play: \(message, privacy: .public)")
                        self.reportFailure(message)
                        self.scheduleRetry()
                    default:
                        break
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.loadTimeout) { [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item, item.status == .unknown else { return }
                let lastError = item.errorLog()?.events.last?.errorComment ?? "none"
                Self.logger.warning(
                    "background-video timed out loading, reloading (last error: \(lastError, privacy: .public))")
                self.reportFailure("The video did not start loading within \(Int(Self.loadTimeout)) seconds.")
                self.scheduleRetry()
            }
        }

        updatePlayback()
    }

    private func tick(_ time: CMTime) {
        guard let item = player.currentItem else { return }
        if time.isNumeric {
            progress.report(time.seconds)
        }
        if item.status == .readyToPlay {
            refreshDuration(of: item)
        }

        // The observer also fires when playback starts, stops or jumps, so
        // counting its ticks would save too often. A seek in flight already
        // saved where it is going, and the player still reports the old
        // position, so it saves nothing until the seek lands.
        if progress.seekTarget == nil, player.rate > 0,
           ProcessInfo.processInfo.systemUptime - lastPositionSave >= Self.positionSaveInterval {
            savePosition()
        }
    }

    /// Ends a seek, landed or not, so the times the player reports count
    /// again. A seek that has been superseded leaves the newer one alone.
    private func finishSeek(_ generation: Int, of item: AVPlayerItem?) {
        guard let item, generation == seekGeneration, player.currentItem === item else { return }
        progress.endSeek()
    }

    /// Follows the length of a ready item, which can change: a live stream
    /// that ends becomes a plain video. Only the first length picks up where
    /// the video was left off; later changes never seek. Live streams are
    /// never resumed.
    private func refreshDuration(of item: AVPlayerItem) {
        guard player.currentItem === item else { return }
        let updated = BackgroundVideoProgress.Duration(item.duration)

        // A length that is briefly unknown again must not wipe what is known.
        let previous = progress.duration
        guard updated != .unavailable, updated != previous else { return }
        progress.duration = updated

        guard case .finite(let duration) = updated else { return }
        if previous == .unavailable {
            resumePosition(of: item, duration: duration)
        } else if previous == .live {
            canSavePosition = true
        }
    }

    private func resumePosition(of item: AVPlayerItem, duration: TimeInterval) {
        guard let itemSource, let position = positions.resumePosition(for: itemSource, duration: duration) else {
            canSavePosition = true
            return
        }

        Self.logger.info("background-video resuming at \(Int(position), privacy: .public)s")
        seekGeneration += 1
        let generation = seekGeneration
        progress.beginSeek(to: position)
        player.seek(
            to: CMTime(seconds: position, preferredTimescale: 600),
            toleranceBefore: Self.seekTolerance,
            toleranceAfter: Self.seekTolerance
        ) { [weak self, weak item] finished in
            DispatchQueue.main.async {
                guard let self else { return }
                self.finishSeek(generation, of: item)

                // An interrupted seek never reached the stored position. A seek
                // by the user enables saving itself.
                guard finished, let item, self.player.currentItem === item else { return }
                self.canSavePosition = true
            }
        }
    }

    /// Remembers where the current item is, unless it never got ready, is
    /// still seeking to a stored position, or has no length. An item that
    /// failed after playing is still saved, so the retry loses no more than a
    /// second: it can't report its time any more, so the last tick stands in.
    private func savePosition(at seconds: TimeInterval? = nil) {
        lastPositionSave = ProcessInfo.processInfo.systemUptime
        guard canSavePosition, let itemSource, let item = player.currentItem,
              case .finite(let duration) = progress.duration else { return }
        let current = item.status == .readyToPlay ? player.currentTime().seconds : progress.elapsed
        let position = min(max(seconds ?? current, 0), duration)
        guard position.isFinite else { return }
        positions.save(position, for: itemSource)
    }

    /// Stream URLs from yt-dlp expire after a few hours and networks drop,
    /// so failures reload the source with an increasing delay.
    private func scheduleRetry() {
        generation += 1
        setItem(nil)

        let generation = self.generation
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.generation else { return }
            self.load()
        }
    }
}

// MARK: Progress

/// How far along the current video is. Published apart from
/// `BackgroundVideoPlayer` because it changes every second.
final class BackgroundVideoProgress: ObservableObject {
    enum Duration: Equatable {
        /// Nothing is playing, or the item is not ready yet.
        case unavailable

        /// An indefinite stream, which cannot be seeked.
        case live
        case finite(TimeInterval)

        /// Classifies an item's `duration`. A value that is not known yet is
        /// `.unavailable`.
        init(_ time: CMTime) {
            if time.isIndefinite || time.isPositiveInfinity {
                self = .live
            } else if time.isNumeric, time.seconds > 0 {
                self = .finite(time.seconds)
            } else {
                self = .unavailable
            }
        }
    }

    @Published fileprivate(set) var elapsed: TimeInterval = 0
    @Published fileprivate(set) var duration = Duration.unavailable

    /// Where a seek is headed while it is still in flight. A stream that has
    /// to buffer keeps reporting the position it is leaving, and letting those
    /// reports through dragged the slider back to it until the seek landed.
    private(set) var seekTarget: TimeInterval?

    /// A reported time this close to the target of a seek in flight counts as
    /// the seek having landed, even when its completion hasn't arrived yet: a
    /// tick of playback can pass in between, and the seek itself is allowed to
    /// miss by half a second.
    static let seekSettleTolerance: TimeInterval = 1.5

    /// Moves to where a seek is going and holds there until it arrives.
    func beginSeek(to target: TimeInterval) {
        let target = max(target, 0)
        seekTarget = target
        elapsed = target
    }

    /// The seek is over, landed or not, so the player's times count again.
    func endSeek() {
        seekTarget = nil
    }

    /// Takes a time reported by the player, unless a seek in flight says it is
    /// the position being left behind.
    func report(_ seconds: TimeInterval) {
        let seconds = max(seconds, 0)
        guard accepts(seconds) else { return }
        seekTarget = nil
        elapsed = seconds
    }

    /// Whether a reported time should move `elapsed`.
    func accepts(_ seconds: TimeInterval) -> Bool {
        guard let seekTarget else { return true }
        return abs(seconds - seekTarget) <= Self.seekSettleTolerance
    }

    fileprivate func reset() {
        elapsed = 0
        duration = .unavailable
        seekTarget = nil
    }
}

// MARK: Remembered Positions

/// Where each video was left, so it continues from there the next time it
/// plays. Kept in user defaults, by link, for the most recent links only.
struct BackgroundVideoPositions {
    static let defaultsKey = "BackgroundVideoPositions"
    static let maxEntries = 50

    /// A position this close to the end starts over instead of resuming.
    static let endMargin: TimeInterval = 10

    private static let positionField = "position"
    private static let updatedField = "updated"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Links that differ only in surrounding whitespace are the same video.
    private static func key(for source: String) -> String {
        source.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var mapEntries: [String: [String: Double]] {
        defaults.dictionary(forKey: Self.defaultsKey) as? [String: [String: Double]] ?? [:]
    }

    func position(for source: String) -> TimeInterval? {
        mapEntries[Self.key(for: source)]?[Self.positionField]
    }

    func save(_ position: TimeInterval, for source: String, at date: Date = Date()) {
        let key = Self.key(for: source)
        guard !key.isEmpty else { return }

        var mapEntries = self.mapEntries
        mapEntries[key] = [Self.positionField: position, Self.updatedField: date.timeIntervalSince1970]
        if mapEntries.count > Self.maxEntries {
            let listOldest = mapEntries
                .sorted { ($0.value[Self.updatedField] ?? 0) < ($1.value[Self.updatedField] ?? 0) }
                .prefix(mapEntries.count - Self.maxEntries)
            for (oldKey, _) in listOldest {
                mapEntries.removeValue(forKey: oldKey)
            }
        }
        defaults.set(mapEntries, forKey: Self.defaultsKey)
    }

    func remove(for source: String) {
        var mapEntries = self.mapEntries
        guard mapEntries.removeValue(forKey: Self.key(for: source)) != nil else { return }
        defaults.set(mapEntries, forKey: Self.defaultsKey)
    }

    /// Whether a video `duration` long should start at `position`. A video
    /// without a finite length, a live stream, never resumes.
    static func shouldResume(at position: TimeInterval, duration: TimeInterval) -> Bool {
        duration.isFinite && position > 0 && position < duration - endMargin
    }

    /// The stored position to start at, or nil to start from the beginning.
    /// A position in the last seconds is forgotten.
    func resumePosition(for source: String, duration: TimeInterval) -> TimeInterval? {
        guard duration.isFinite, let position = position(for: source) else { return nil }
        if Self.shouldResume(at: position, duration: duration) {
            return position
        }
        if position >= duration - Self.endMargin {
            remove(for: source)
        }
        return nil
    }
}

// MARK: Source Resolution

extension BackgroundVideoPlayer {
    struct Stream {
        var url: URL
        let headers: [String: String]

        /// An HLS master playlist to play instead of `url`, carrying audio.
        var playlist: Data?
    }

    enum ResolveError: Error, CustomStringConvertible {
        case fileNotFound(String)
        case ytDlpNotFound
        case ytDlpFailed(String)

        var description: String {
            switch self {
            case .fileNotFound(let path):
                return "file not found: \(path)"
            case .ytDlpNotFound:
                return "yt-dlp is required for page URLs (brew install yt-dlp)"
            case .ytDlpFailed(let message):
                return "yt-dlp failed: \(message)"
            }
        }

        var isRetryable: Bool {
            if case .ytDlpFailed = self { return true }
            return false
        }
    }

    /// Files AVFoundation can stream directly, without asking yt-dlp.
    private static let directExtensions: Set<String> = ["mp4", "m4v", "mov", "m3u8"]

    /// H.264 because AVFoundation cannot play YouTube's VP9/WebM streams.
    /// HLS comes first: for long videos the single-file stream is gigabytes,
    /// and YouTube redirects the open-ended range requests AVPlayer makes for
    /// it, so playback never starts. An HLS format also comes with the master
    /// playlist that carries the audio. Muxed HLS comes right after video-only
    /// HLS: it is all that the `web_safari` client and live streams offer, and
    /// it must beat the single-file fallbacks. `fps<=?` also accepts formats
    /// that don't report a frame rate.
    private static func ytDlpFormat(maxFps: Int) -> String {
        let limits = "[vcodec^=avc1][height<=1080][fps<=?\(maxFps)]"
        return [
            "bestvideo\(limits)[protocol^=m3u8]",
            "best\(limits)[protocol^=m3u8]",
            "bestvideo\(limits)",
            "best\(limits)",
            "best",
        ].joined(separator: "/")
    }

    /// Apps launched from the Dock get a minimal PATH, which hides Homebrew's
    /// yt-dlp and the JavaScript runtime it needs for YouTube.
    private static let extraSearchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "~/.local/bin"]
        .map { ($0 as NSString).expandingTildeInPath }

    static func resolve(_ source: String, maxFps: Int) -> Result<Stream, ResolveError> {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)

        if let url = URL(string: source), let scheme = url.scheme?.lowercased() {
            if scheme == "file" {
                return .success(Stream(url: url, headers: [:]))
            }
            if scheme == "http" || scheme == "https" {
                if directExtensions.contains(url.pathExtension.lowercased()) {
                    return .success(Stream(url: url, headers: [:]))
                }
                return resolveWithYtDlp(source, maxFps: maxFps)
            }
        }

        let path = (source as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else {
            return .failure(.fileNotFound(path))
        }
        return .success(Stream(url: URL(fileURLWithPath: path), headers: [:]))
    }

    private static func resolveWithYtDlp(_ page: String, maxFps: Int) -> Result<Stream, ResolveError> {
        let result = runYtDlp(page, maxFps: maxFps, signedIn: false)

        // YouTube asks for a sign-in when it takes a request for a bot, which
        // happens on a VPN. Signing in changes which formats yt-dlp can see,
        // and the plain run finds the HLS ones, so the sign-in is a fallback.
        if case .failure(.ytDlpFailed(let message)) = result,
           message.contains("Sign in to confirm"),
           BackgroundVideoLogin.hasCookies {
            return runYtDlp(page, maxFps: maxFps, signedIn: true)
        }
        return result
    }

    private static func runYtDlp(_ page: String, maxFps: Int, signedIn: Bool) -> Result<Stream, ResolveError> {
        let environment = ProcessInfo.processInfo.environment
        let searchPaths = extraSearchPaths + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let ytDlp = searchPaths
            .map({ ($0 as NSString).appendingPathComponent("yt-dlp") })
            .first(where: FileManager.default.isExecutableFile(atPath:)) else {
            return .failure(.ytDlpNotFound)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ytDlp)
        var arguments = ["--dump-json", "--no-playlist", "--no-warnings", "-f", ytDlpFormat(maxFps: maxFps), page]
        if signedIn {
            // The sign-in from the panel, instead of any browser the user's
            // yt-dlp config reads cookies from. The default clients for a
            // signed-in session offer no HLS, so ask for `web_safari` too.
            arguments = [
                "--no-cookies-from-browser", "--cookies", BackgroundVideoLogin.cookiesURL.path,
                "--extractor-args", "youtube:player_client=default,web_safari",
            ] + arguments
        }
        process.arguments = arguments
        process.environment = environment.merging(["PATH": searchPaths.joined(separator: ":")]) { $1 }
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            return .failure(.ytDlpFailed(error.localizedDescription))
        }

        // Drain stderr concurrently so a chatty yt-dlp cannot fill the pipe
        // and block while we wait on stdout.
        var errorData = Data()
        let errorRead = DispatchGroup()
        errorRead.enter()
        DispatchQueue.global(qos: .utility).async {
            errorData = stderr.fileHandleForReading.readDataToEndOfFile()
            errorRead.leave()
        }
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        errorRead.wait()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(bytes: errorData, encoding: .utf8)?
                .split(separator: "\n").last.map(String.init) ?? "exit code \(process.terminationStatus)"
            return .failure(.ytDlpFailed(message))
        }

        guard let info = try? JSONSerialization.jsonObject(with: outputData) as? [String: Any],
              let urlString = info["url"] as? String,
              let url = URL(string: urlString) else {
            return .failure(.ytDlpFailed("no stream URL in yt-dlp output"))
        }

        var stream = Stream(url: url, headers: info["http_headers"] as? [String: String] ?? [:])
        if (info["protocol"] as? String)?.hasPrefix("m3u8") == true,
           let manifest = (info["manifest_url"] as? String).flatMap(URL.init(string:)),
           let multivariant = fetchText(manifest) {
            if PlaylistLoader.bestVariantHasAudioGroup(multivariant, maxFps: maxFps) {
                stream.playlist = PlaylistLoader.narrow(multivariant, maxFps: maxFps)
            } else if let variant = PlaylistLoader.bestVariantURL(multivariant, relativeTo: manifest, maxFps: maxFps) {
                // Muxed variants carry their own audio, and `url` is not this
                // variant's playlist: YouTube answers 403 to it.
                stream.url = variant
            }
        }
        return .success(stream)
    }

    /// Blocking fetch, only called off the main thread while resolving.
    private static func fetchText(_ url: URL) -> String? {
        var text: String?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 15)) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data {
                text = String(bytes: data, encoding: .utf8)
            }
            done.signal()
        }.resume()
        done.wait()
        return text
    }
}

// MARK: HLS Master Playlist

/// Serves a rewritten HLS master playlist to AVPlayer on a custom URL scheme.
/// The variant and audio playlists it lists are still loaded from YouTube.
final class PlaylistLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let url = URL(string: "ghostty-background-video://master.m3u8")!

    private let playlist: Data

    init(playlist: Data) {
        self.playlist = playlist
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url == Self.url else { return false }
        loadingRequest.contentInformationRequest?.contentType = "public.m3u-playlist"
        loadingRequest.contentInformationRequest?.contentLength = Int64(playlist.count)
        loadingRequest.contentInformationRequest?.isByteRangeAccessSupported = false
        loadingRequest.dataRequest?.respond(with: playlist)
        loadingRequest.finishLoading()
        return true
    }

    private struct Variant {
        let height: Int
        let bandwidth: Int
        let index: Int
        let audio: String?
    }

    /// The best H.264 variant up to 1080p and `maxFps`; `index` is its
    /// `#EXT-X-STREAM-INF` line.
    private static func bestVariant(in lines: [String], maxFps: Int) -> Variant? {
        var best: Variant?
        for (index, line) in lines.enumerated()
        where line.hasPrefix("#EXT-X-STREAM-INF:") && index + 1 < lines.count {
            let mapAttributes = attributes(of: line)
            // Not hasPrefix: muxed variants list the audio codec first.
            guard mapAttributes["CODECS"]?.contains("avc1") == true else { continue }
            let height = mapAttributes["RESOLUTION"]?.split(separator: "x").last.flatMap { Int($0) } ?? 0
            let bandwidth = mapAttributes["BANDWIDTH"].flatMap { Int($0) } ?? 0
            guard height <= 1080 else { continue }
            // 29.97 and 59.94 are the usual "30" and "60", so allow a little slack.
            let frameRate = mapAttributes["FRAME-RATE"].flatMap { Double($0) } ?? 0
            guard frameRate <= Double(maxFps) + 1 else { continue }
            if let best, (height, bandwidth) <= (best.height, best.bandwidth) { continue }
            best = Variant(height: height, bandwidth: bandwidth, index: index, audio: mapAttributes["AUDIO"])
        }
        return best
    }

    /// Whether the best variant takes its audio from an `#EXT-X-MEDIA` group,
    /// which then has to be kept with it. Parsed rather than searched for:
    /// YouTube puts `URI` before `TYPE=AUDIO` in those lines.
    static func bestVariantHasAudioGroup(_ multivariant: String, maxFps: Int) -> Bool {
        let lines = multivariant.components(separatedBy: .newlines)
        guard let audio = bestVariant(in: lines, maxFps: maxFps)?.audio else { return false }
        return lines.contains { line in
            guard line.hasPrefix("#EXT-X-MEDIA:") else { return false }
            let mapAttributes = attributes(of: line)
            return mapAttributes["TYPE"] == "AUDIO" && mapAttributes["GROUP-ID"] == audio
        }
    }

    /// The playlist of the best variant, to play on its own. For muxed
    /// variants, which carry their audio, this avoids AVPlayer starting on
    /// the lowest one, 144p on YouTube, and staying there.
    static func bestVariantURL(_ multivariant: String, relativeTo base: URL, maxFps: Int) -> URL? {
        let lines = multivariant.components(separatedBy: .newlines)
        guard let best = bestVariant(in: lines, maxFps: maxFps) else { return nil }
        return URL(string: lines[best.index + 1].trimmingCharacters(in: .whitespaces), relativeTo: base)?.absoluteURL
    }

    /// Keeps only the best H.264 variant up to 1080p and `maxFps`, and its
    /// audio group. YouTube lists a 240p variant first and gives every better
    /// variant a different audio group; AVPlayer starts on the first variant
    /// and won't switch audio groups, so it would otherwise stay at 240p.
    static func narrow(_ multivariant: String, maxFps: Int) -> Data? {
        let lines = multivariant.components(separatedBy: .newlines)
        guard let best = bestVariant(in: lines, maxFps: maxFps) else { return nil }

        let listHeaderPrefixes = ["#EXTM3U", "#EXT-X-VERSION", "#EXT-X-INDEPENDENT-SEGMENTS"]
        var listOutput = lines.filter { line in listHeaderPrefixes.contains { line.hasPrefix($0) } }
        if let audio = best.audio {
            listOutput += lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") && attributes(of: $0)["GROUP-ID"] == audio }
        }
        listOutput += [lines[best.index], lines[best.index + 1]]
        return (listOutput.joined(separator: "\n") + "\n").data(using: .utf8)
    }

    /// Parses the attribute list after the tag, e.g. `A=1,B="x,y"`.
    private static func attributes(of line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        var mapResult: [String: String] = [:]
        var key = ""
        var value = ""
        var inKey = true
        var inQuotes = false
        for char in line[line.index(after: colon)...] {
            switch char {
            case "\"":
                inQuotes.toggle()
            case "=" where inKey:
                inKey = false
            case "," where !inQuotes:
                mapResult[key] = value
                key = ""
                value = ""
                inKey = true
            default:
                if inKey { key.append(char) } else { value.append(char) }
            }
        }
        if !key.isEmpty { mapResult[key] = value }
        return mapResult
    }
}

// MARK: View

/// Shows the shared background video. Sits below the terminal and never
/// takes mouse events.
final class BackgroundVideoView: NSView {
    /// Gaussian blur applied to the video, from `background-video-blur`.
    var blurRadius: CGFloat = 0 {
        didSet {
            guard blurRadius != oldValue else { return }
            updateBlur()
            needsLayout = true
        }
    }

    /// The terminal background color laid over the video. The renderer draws
    /// no background while a video is set, so this is what dims the video.
    var tintColor: NSColor = .black {
        didSet { updateTint() }
    }

    /// From `background-video-opacity`.
    var tintOpacity: CGFloat = 0 {
        didSet { updateTint() }
    }

    private let clipLayer: CALayer = {
        let layer = CALayer()
        layer.masksToBounds = true
        return layer
    }()

    private let playerLayer: AVPlayerLayer = {
        let layer = AVPlayerLayer(player: BackgroundVideoPlayer.shared.player)
        layer.videoGravity = .resizeAspectFill
        return layer
    }()

    private let tintLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        clipLayer.addSublayer(playerLayer)
        clipLayer.addSublayer(tintLayer)
        layer?.addSublayer(clipLayer)
        updateTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()

        // A Gaussian blur fades to transparent near the edges, so the video
        // is drawn past our bounds and the blurred fringe is clipped away.
        let margin = blurRadius * 3
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipLayer.frame = bounds
        playerLayer.frame = clipLayer.bounds.insetBy(dx: -margin, dy: -margin)
        tintLayer.frame = clipLayer.bounds
        CATransaction.commit()
    }

    private func updateTint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.backgroundColor = tintColor.withAlphaComponent(tintOpacity).cgColor
        CATransaction.commit()
    }

    private func updateBlur() {
        guard blurRadius > 0, let blur = CIFilter(name: "CIGaussianBlur") else {
            playerLayer.filters = nil
            return
        }
        blur.setValue(blurRadius, forKey: kCIInputRadiusKey)
        playerLayer.filters = [blur]
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let window {
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            BackgroundVideoPlayer.shared.unregister(self)
            return
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(occlusionStateDidChange(_:)),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window)
        BackgroundVideoPlayer.shared.register(self)
    }

    @objc private func occlusionStateDidChange(_ notification: Notification) {
        BackgroundVideoPlayer.shared.updatePlayback()
    }
}
