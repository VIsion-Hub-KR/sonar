import AVFoundation
import Combine
import SwiftUI

struct LectureAudioClip: Equatable {
    let url: URL
    let start: Double
    let end: Double
    static func scan(_ run: URL) -> [Self] {
        let directory = run.appendingPathComponent("recordings")
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { meta in
            guard let object = try? JSONSerialization.jsonObject(with: Data(contentsOf: meta)) as? [String: Any],
                  let start = object["start"] as? Double, start.isFinite, start >= 0 else { return nil }
            // A finished record keeps its recording as MP3; its metadata end was
            // written from the WAV length during conversion.
            let mp3 = meta.deletingPathExtension().appendingPathExtension("mp3")
            if FileManager.default.fileExists(atPath: mp3.path) {
                guard let end = object["end"] as? Double, end > start else { return nil }
                return Self(url: mp3, start: start, end: end)
            }
            let wav = meta.deletingPathExtension().appendingPathExtension("wav")
            guard let bytes = try? FileManager.default.attributesOfItem(atPath: wav.path)[.size] as? NSNumber,
                  bytes.intValue > 44 else { return nil }
            // The app writes PCM16, mono, 16kHz WAV. File size also covers a
            // recording whose final metadata checkpoint was interrupted.
            let duration = Double(bytes.intValue-44)/32000
            return Self(url: wav, start: start, end: start+duration)
        }.sorted { ($0.start, $0.url.lastPathComponent) < ($1.start, $1.url.lastPathComponent) }
    }
    static func resolve(_ time: Double, in clips: [Self]) -> (Int, Double)? {
        guard time.isFinite, !clips.isEmpty else { return nil }
        for (index, clip) in clips.enumerated() {
            if time < clip.end { return (index, max(time, clip.start)) }
        }
        return (clips.count-1, clips.last!.end)
    }
}

@MainActor final class LecturePlayback: ObservableObject {
    @Published private(set) var position = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var isPlaying = false
    @Published private(set) var engaged = false
    @Published private(set) var loading = false
    @Published private(set) var hasAudio = false
    @Published private(set) var error = ""
    @Published var followText = true
    @Published var speed = 1.0 { didSet { if isPlaying { player.rate = Float(speed) } } }
    let alignment = AudioTextAlignment()
    let player = AVPlayer()
    private(set) var clips: [LectureAudioClip] = []
    private(set) var recordID = ""
    private var clipIndex: Int?
    private var observer: Any?
    private var ended: AnyCancellable?
    private var scan: Task<Void, Never>?
    private var seekToken = UUID()
    private var lastTick = -Double.infinity
    private var seeking = false
    private var recording = false

    init() {
        player.automaticallyWaitsToMinimizeStalling = false
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in self?.tick(self?.player.currentTime().seconds ?? time.seconds) }
        }
        ended = NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime).sink { [weak self] event in
            Task { @MainActor in
                guard let self, let item = event.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.advance()
            }
        }
    }
    deinit { if let observer { player.removeTimeObserver(observer) }; scan?.cancel() }

    func load(run: URL, recordID: String) {
        pause(); scan?.cancel(); alignment.cancel()
        self.recordID = recordID; engaged = false; position = 0; duration = 0; clips = []; clipIndex = nil
        player.replaceCurrentItem(with: nil); hasAudio = false; error = ""; loading = true
        scan = Task { [weak self] in
            let clips = await Task.detached(priority: .utility) { LectureAudioClip.scan(run) }.value
            guard !Task.isCancelled, let self, self.recordID == recordID else { return }
            self.clips = clips; self.duration = clips.map(\.end).max() ?? 0
            self.position = clips.first?.start ?? 0; self.hasAudio = !clips.isEmpty; self.loading = false
        }
    }
    func setRecording(_ value: Bool) {
        recording = value
        if value { stop(); alignment.cancel() }
    }
    func toggle() {
        guard !recording else { return }
        if isPlaying { pause() }
        else {
            let target = position >= duration-0.05 ? clips.first?.start ?? 0 : position
            seek(target, play: true)
        }
    }
    func pause() {
        let wasSeeking = seeking
        seekToken = UUID(); seeking = false
        player.pause(); isPlaying = false
        if !wasSeeking, let index = clipIndex, clips.indices.contains(index) {
            let local = player.currentTime().seconds
            if local.isFinite { position = min(clips[index].end, clips[index].start+max(0, local)) }
        }
    }
    func stop() { pause(); engaged = false; seekToken = UUID() }
    func shutdown() { stop(); scan?.cancel(); alignment.cancel(); player.replaceCurrentItem(with: nil) }
    func seek(_ time: Double, play: Bool? = nil) {
        guard !recording, let (index, target) = LectureAudioClip.resolve(time, in: clips) else { return }
        let resume = play ?? isPlaying, token = UUID(); seekToken = token; seeking = true
        player.pause(); engaged = true; position = target; error = ""
        if index != clipIndex {
            clipIndex = index
            // Precise timing keeps MP3 seeks on the transcript time.
            let item = AVPlayerItem(asset: AVURLAsset(url: clips[index].url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]))
            item.audioTimePitchAlgorithm = .timeDomain
            player.replaceCurrentItem(with: item)
        }
        let local = max(0, target-clips[index].start)
        player.seek(to: CMTime(seconds: local, preferredTimescale: 16000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekToken == token else { return }
                self.seeking = false
                if !finished { self.isPlaying = false; return }
                self.isPlaying = resume
                if resume { self.player.playImmediately(atRate: Float(self.speed)) }
            }
        }
    }
    private func tick(_ local: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now-lastTick >= 0.2 else { return }; lastTick = now
        guard isPlaying, !seeking, let index = clipIndex, clips.indices.contains(index), local.isFinite else { return }
        let next = min(clips[index].end, clips[index].start+max(0, local))
        if abs(position-next) > 0.02 { position = next }
        if player.currentItem?.status == .failed {
            error = "녹음본을 재생하지 못했습니다."; pause()
        }
    }
    private func advance() {
        guard !seeking, let index = clipIndex else { return }
        if clips.indices.contains(index+1) { seek(clips[index+1].start, play: isPlaying) }
        else { position = duration; pause() }
    }
}

struct AudioPlaybackBar: View {
    @ObservedObject var playback: LecturePlayback
    @ObservedObject var alignment: AudioTextAlignment
    @Environment(\.lectureUIScale) private var scale
    let recording: Bool
    @State private var scrubbing = false
    @State private var draft = 0.0
    var body: some View {
        if playback.hasAudio || playback.loading || !playback.error.isEmpty {
            VStack(alignment: .leading, spacing: 4*scale) {
                HStack(spacing: 8*scale) {
                    Button { playback.toggle() } label: { Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill") }
                        .accessibilityLabel(playback.isPlaying ? "녹음 일시정지" : "녹음 재생").disabled(recording || !playback.hasAudio)
                    Button { playback.seek(playback.position-10) } label: { Image(systemName: "gobackward.10") }.help("10초 뒤로").disabled(recording)
                    Slider(value: Binding(get: { scrubbing ? draft : playback.position }, set: { draft = $0 }), in: 0...max(1, playback.duration)) { editing in
                        if editing { draft = playback.position; scrubbing = true }
                        else { scrubbing = false; playback.seek(draft) }
                    }.accessibilityLabel("녹음 재생 위치").disabled(recording || !playback.hasAudio)
                    Text(timeLabel(scrubbing ? draft : playback.position)+" / "+timeLabel(playback.duration))
                        .monospacedDigit().font(.system(size: 10*scale))
                    Picker("재생 속도", selection: $playback.speed) {
                        ForEach([0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { Text(String(format: "%g×", $0)).tag($0) }
                    }.labelsHidden().frame(width: 66*scale).help("재생 속도 · 최대 2배속")
                    Toggle(isOn: $playback.followText) { Image(systemName: "text.line.first.and.arrowtriangle.forward") }
                        .toggleStyle(.button).help("재생 중인 내용 따라가기").accessibilityLabel("재생 중인 내용 따라가기")
                }.buttonStyle(.borderless).controlSize(.small)
                if !playback.error.isEmpty { Text(playback.error).foregroundStyle(.orange).font(.system(size: 10*scale)) }
                else if recording { Text("녹음 중 · 녹음을 마치면 재생할 수 있습니다").font(.system(size: 10*scale)).foregroundStyle(.secondary) }
                else if !alignment.status.isEmpty && playback.engaged {
                    HStack {
                        Text(alignment.status).font(.system(size: 10*scale)).foregroundStyle(.secondary)
                        if alignment.failed { Button("다시 연결") { alignment.retry() }.font(.system(size: 10*scale)) }
                    }
                }
            }.padding(.vertical, 6*scale)
        }
    }
}
