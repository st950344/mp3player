import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

// MARK: - 資料模型

struct Track: Identifiable {
    let url: URL
    var title: String
    var artist: String
    var artwork: UIImage?
    var id: URL { url }
}

enum RepeatMode {
    case off, all, one

    var icon: String { self == .one ? "repeat.1" : "repeat" }
    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

// MARK: - 播放器核心

@MainActor
final class PlayerManager: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var tracks: [Track] = []
    @Published var currentIndex: Int?
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var shuffle = false
    @Published var repeatMode: RepeatMode = .off
    @Published var linkedFolderNames: [String] = []

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var history: [Int] = []

    private let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private let supportedExts: Set<String> = ["mp3", "m4a", "wav", "aac", "flac"]

    // 外部資料夾（security-scoped bookmark），不複製檔案，直接讀取
    private let bookmarkKey = "folderBookmarks"
    private var scopedFolders: [URL] = []

    var currentTrack: Track? {
        guard let i = currentIndex, tracks.indices.contains(i) else { return nil }
        return tracks[i]
    }

    override init() {
        super.init()
        setupAudioSession()
        setupRemoteCommands()
        restoreFolders()
        Task { await reload() }
    }

    // MARK: 音訊 Session（背景播放關鍵）

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                guard let self else { return }
                if type == .began {
                    self.isPlaying = false
                } else if let optRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt,
                          AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume) {
                    self.resume()
                }
            }
        }
    }

    // MARK: 鎖定畫面 / 控制中心 / 耳機按鈕

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()

        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlay() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                Task { @MainActor in self?.seek(to: e.positionTime) }
                return .success
            }
            return .commandFailed
        }
    }

    private func updateNowPlaying() {
        guard let t = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let img = t.artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: 資料夾連結（不複製檔案）

    /// App 啟動時，從儲存的書籤還原資料夾存取權
    private func restoreFolders() {
        let saved = UserDefaults.standard.array(forKey: bookmarkKey) as? [Data] ?? []
        var refreshed: [Data] = []
        for data in saved {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [],
                                     relativeTo: nil, bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { continue }
            scopedFolders.append(url)
            // 書籤過期就重新產生
            refreshed.append(stale ? ((try? url.bookmarkData()) ?? data) : data)
        }
        UserDefaults.standard.set(refreshed, forKey: bookmarkKey)
        linkedFolderNames = scopedFolders.map { $0.lastPathComponent }
    }

    /// 連結一個「檔案」App 裡的資料夾
    func addFolder(_ url: URL) {
        guard !scopedFolders.contains(url),
              url.startAccessingSecurityScopedResource() else { return }
        guard let data = try? url.bookmarkData() else {
            url.stopAccessingSecurityScopedResource()
            return
        }
        scopedFolders.append(url)
        var saved = UserDefaults.standard.array(forKey: bookmarkKey) as? [Data] ?? []
        saved.append(data)
        UserDefaults.standard.set(saved, forKey: bookmarkKey)
        linkedFolderNames = scopedFolders.map { $0.lastPathComponent }
        Task { await reload() }
    }

    /// 取消所有資料夾連結（不會刪除原檔）
    func removeAllFolders() {
        if let cur = currentTrack, !cur.url.path.hasPrefix(docsDir.path) {
            stop()
            currentIndex = nil
        }
        scopedFolders.forEach { $0.stopAccessingSecurityScopedResource() }
        scopedFolders.removeAll()
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        linkedFolderNames = []
        Task { await reload() }
    }

    // MARK: 檔案管理

    /// 舊方式：複製檔案進 App 的 Documents
    func importFiles(_ urls: [URL]) {
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let dest = docsDir.appendingPathComponent(url.lastPathComponent)
            if !FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.copyItem(at: url, to: dest)
            }
        }
        Task { await reload() }
    }

    func reload() async {
        let currentURL = currentTrack?.url

        // 同時掃描 App 自己的資料夾與已連結的外部資料夾（含子資料夾）
        var files: [URL] = []
        for dir in [docsDir] + scopedFolders {
            if let en = FileManager.default.enumerator(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for case let u as URL in en { files.append(u) }
            }
        }

        var result: [Track] = []
        var seen = Set<URL>()
        for url in files where supportedExts.contains(url.pathExtension.lowercased()) {
            guard seen.insert(url).inserted else { continue }
            result.append(await Self.loadTrack(url: url))
        }
        result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        tracks = result
        history.removeAll()
        if let u = currentURL {
            currentIndex = tracks.firstIndex { $0.url == u }
        }
    }

    private static func loadTrack(url: URL) async -> Track {
        let asset = AVURLAsset(url: url)
        var title = url.deletingPathExtension().lastPathComponent
        var artist = "未知演出者"
        var art: UIImage?
        if let meta = try? await asset.load(.commonMetadata) {
            for item in meta {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    if let v = try? await item.load(.stringValue), !v.isEmpty { title = v }
                case .commonKeyArtist:
                    if let v = try? await item.load(.stringValue), !v.isEmpty { artist = v }
                case .commonKeyArtwork:
                    if let d = try? await item.load(.dataValue) { art = UIImage(data: d) }
                default: break
                }
            }
        }
        return Track(url: url, title: title, artist: artist, artwork: art)
    }

    /// 只刪除 App 自己資料夾內的檔案；外部資料夾的原檔不會被刪除
    func delete(at offsets: IndexSet) {
        let removing = offsets.map { tracks[$0] }
            .filter { $0.url.path.hasPrefix(docsDir.path) }
        guard !removing.isEmpty else { return }
        if let cur = currentTrack, removing.contains(where: { $0.url == cur.url }) {
            stop()
            currentIndex = nil
        }
        for t in removing { try? FileManager.default.removeItem(at: t.url) }
        Task { await reload() }
    }

    // MARK: 播放控制

    func play(at index: Int, pushHistory: Bool = true) {
        guard tracks.indices.contains(index) else { return }
        if pushHistory, let c = currentIndex, c != index { history.append(c) }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: tracks[index].url)
            p.delegate = self
            p.prepareToPlay()
            p.play()
            player = p
            currentIndex = index
            duration = p.duration
            currentTime = 0
            isPlaying = true
            startTimer()
            updateNowPlaying()
        } catch {
            print("播放失敗：\(error)")
        }
    }

    func togglePlay() {
        if player == nil {
            guard !tracks.isEmpty else { return }
            play(at: shuffle ? Int.random(in: 0..<tracks.count) : 0)
        } else if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        updateNowPlaying()
    }

    func resume() {
        guard let p = player else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        p.play()
        isPlaying = true
        startTimer()
        updateNowPlaying()
    }

    func stop() {
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        timer?.invalidate()
        updateNowPlaying()
    }

    func next(auto: Bool = false) {
        guard !tracks.isEmpty else { return }
        guard let cur = currentIndex else { play(at: 0); return }

        // 單曲循環：自動播完時重播同一首
        if auto && repeatMode == .one {
            play(at: cur, pushHistory: false)
            return
        }

        var target: Int
        if shuffle && tracks.count > 1 {
            repeat { target = Int.random(in: 0..<tracks.count) } while target == cur
        } else {
            target = cur + 1
            if target >= tracks.count {
                if auto && repeatMode == .off { stop(); return }
                target = 0
            }
        }
        play(at: target)
    }

    func previous() {
        guard !tracks.isEmpty else { return }
        // 播放超過 3 秒：回到歌曲開頭
        if currentTime > 3 { seek(to: 0); return }
        if shuffle, let last = history.popLast() {
            play(at: last, pushHistory: false)
            return
        }
        let cur = currentIndex ?? 0
        play(at: cur == 0 ? tracks.count - 1 : cur - 1, pushHistory: false)
    }

    func seek(to time: Double) {
        player?.currentTime = time
        currentTime = time
        updateNowPlaying()
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.player, self.isPlaying else { return }
                self.currentTime = p.currentTime
            }
        }
    }

    // MARK: AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.next(auto: true) }
    }
}

// MARK: - 介面

enum ImportMode { case files, folder }

struct ContentView: View {
    @StateObject private var player = PlayerManager()
    @State private var showImporter = false
    @State private var importMode: ImportMode = .folder
    @State private var scrubbing = false
    @State private var scrubValue = 0.0

    var body: some View {
        NavigationStack {
            Group {
                if player.tracks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "music.note.list")
                            .font(.system(size: 52))
                            .foregroundStyle(.secondary)
                        Text("還沒有歌曲")
                            .font(.headline)
                        Text("點右上角「＋」→「連結資料夾」，\n直接讀取「檔案」裡的音樂（不會複製）")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    List {
                        if !player.linkedFolderNames.isEmpty {
                            Label(player.linkedFolderNames.joined(separator: "、"),
                                  systemImage: "link")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .listRowSeparator(.hidden)
                        }
                        ForEach(Array(player.tracks.enumerated()), id: \.element.id) { index, track in
                            Button { player.play(at: index) } label: {
                                TrackRow(track: track, isCurrent: player.currentIndex == index,
                                         isPlaying: player.isPlaying)
                            }
                            .buttonStyle(.plain)
                        }
                        .onDelete(perform: player.delete)
                    }
                    .listStyle(.plain)
                    .refreshable { await player.reload() }
                }
            }
            .navigationTitle("音樂")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            importMode = .folder
                            showImporter = true
                        } label: {
                            Label("連結資料夾（不複製）", systemImage: "folder")
                        }
                        Button {
                            importMode = .files
                            showImporter = true
                        } label: {
                            Label("匯入檔案（複製進 App）", systemImage: "doc.badge.plus")
                        }
                        if !player.linkedFolderNames.isEmpty {
                            Button(role: .destructive) {
                                player.removeAllFolders()
                            } label: {
                                Label("取消所有資料夾連結", systemImage: "link.badge.minus")
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { playerPanel }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: importMode == .folder ? [.folder] : [.mp3, .audio],
                          allowsMultipleSelection: importMode == .files) { result in
                guard case .success(let urls) = result else { return }
                if importMode == .folder {
                    urls.forEach { player.addFolder($0) }
                } else {
                    player.importFiles(urls)
                }
            }
        }
    }

    private var playerPanel: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                Text(player.currentTrack?.title ?? "未播放")
                    .font(.headline).lineLimit(1)
                Text(player.currentTrack?.artist ?? " ")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }

            VStack(spacing: 2) {
                Slider(
                    value: Binding(
                        get: { scrubbing ? scrubValue : player.currentTime },
                        set: { scrubValue = $0 }),
                    in: 0...max(player.duration, 1)
                ) { editing in
                    if editing { scrubValue = player.currentTime }
                    scrubbing = editing
                    if !editing { player.seek(to: scrubValue) }
                }
                HStack {
                    Text(format(scrubbing ? scrubValue : player.currentTime))
                    Spacer()
                    Text(format(player.duration))
                }
                .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }

            HStack(spacing: 0) {
                Button { player.shuffle.toggle() } label: {
                    Image(systemName: "shuffle")
                        .foregroundStyle(player.shuffle ? Color.accentColor : .secondary)
                }
                .frame(maxWidth: .infinity)

                Button { player.previous() } label: {
                    Image(systemName: "backward.fill").font(.title2)
                }
                .frame(maxWidth: .infinity)

                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 56))
                }
                .frame(maxWidth: .infinity)

                Button { player.next() } label: {
                    Image(systemName: "forward.fill").font(.title2)
                }
                .frame(maxWidth: .infinity)

                Button { player.repeatMode = player.repeatMode.next } label: {
                    Image(systemName: player.repeatMode.icon)
                        .foregroundStyle(player.repeatMode == .off ? Color.secondary : Color.accentColor)
                }
                .frame(maxWidth: .infinity)
            }
            .font(.title3)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.regularMaterial)
    }

    private func format(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct TrackRow: View {
    let track: Track
    let isCurrent: Bool
    let isPlaying: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let img = track.artwork {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    ZStack {
                        Color.gray.opacity(0.2)
                        Image(systemName: "music.note").foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if isCurrent {
                Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                    .foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - App 入口

@main
struct MP3PlayerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
