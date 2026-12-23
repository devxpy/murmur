import SwiftUI

/// Peak envelope of a recording: one value in 0…1 per `1 / WaveformData.rate` seconds.
struct WaveformData: Equatable {
    static let rate = 25.0  // peaks per second (40 ms each)
    let peaks: [Float]
    var duration: Double { Double(peaks.count) / Self.rate }

    /// Downsamples to `count` bars (max of each group), for the overview strip.
    func resampled(to count: Int) -> [Float] {
        guard count > 0, !peaks.isEmpty else { return [] }
        if peaks.count <= count { return peaks }
        let step = Double(peaks.count) / Double(count)
        return (0..<count).map { i in
            let lo = Int(Double(i) * step), hi = max(lo + 1, Int(Double(i + 1) * step))
            return peaks[lo..<min(hi, peaks.count)].max() ?? 0
        }
    }
}

enum WaveformLoader {
    private static var cache: [URL: WaveformData] = [:]
    private static let lock = NSLock()

    /// Reads a 16-bit mono WAV and builds its peak envelope. Cached per file.
    private static func cached(_ url: URL) -> WaveformData? {
        lock.lock(); defer { lock.unlock() }
        return cache[url]
    }

    private static func store(_ data: WaveformData, for url: URL) {
        lock.lock(); defer { lock.unlock() }
        cache[url] = data
    }

    static func load(_ url: URL) async -> WaveformData? {
        if let hit = cached(url) { return hit }

        let result: WaveformData? = await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url), data.count > 44 else { return nil }
            let sampleRate = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self) }
            let samplesPerPeak = max(1, Int(Double(sampleRate) / WaveformData.rate))
            var peaks: [Float] = []
            data.withUnsafeBytes { raw in
                let samples = UnsafeRawBufferPointer(rebasing: raw[44...]).bindMemory(to: Int16.self)
                var i = 0
                while i < samples.count {
                    let end = min(i + samplesPerPeak, samples.count)
                    var m: Int32 = 0
                    for j in i..<end { m = max(m, abs(Int32(samples[j]))) }
                    peaks.append(Float(m) / 32768)
                    i = end
                }
            }
            // Normalise to the loudest moment and lift quiet parts a little, like Voice Memos.
            let top = max(peaks.max() ?? 0, 0.02)
            return WaveformData(peaks: peaks.map { min(1, pow($0 / top, 0.7)) })
        }.value

        if let result { store(result, for: url) }
        return result
    }
}

private let playheadColor = Color(red: 0.04, green: 0.52, blue: 1.0)

/// Big waveform that scrolls under a fixed, centred playhead. Drag to scrub.
struct LiveWaveformView: View {
    let waveform: WaveformData?
    let time: TimeInterval
    let duration: TimeInterval
    let onScrub: (TimeInterval) -> Void

    static let pointsPerSecond: CGFloat = 75
    private let barWidth: CGFloat = 2
    @State private var dragStartTime: TimeInterval?

    var body: some View {
        VStack(spacing: 0) {
            Canvas { ctx, size in
                let mid = size.width / 2
                let pps = Self.pointsPerSecond
                let maxBar = size.height * 0.86

                // Centre line across the whole track.
                ctx.fill(Path(CGRect(x: 0, y: size.height / 2 - 0.5, width: size.width, height: 1)),
                         with: .color(.secondary.opacity(0.25)))

                if let peaks = waveform?.peaks, !peaks.isEmpty {
                    let first = max(0, Int((time - Double(mid / pps)) * WaveformData.rate) - 1)
                    let last = min(peaks.count - 1, Int((time + Double(mid / pps)) * WaveformData.rate) + 1)
                    if first <= last {
                        for i in first...last {
                            let x = mid + (CGFloat(Double(i) / WaveformData.rate - time)) * pps
                            let h = max(2, CGFloat(peaks[i]) * maxBar)
                            let rect = CGRect(x: x, y: (size.height - h) / 2, width: barWidth, height: h)
                            let played = x + barWidth <= mid
                            ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2),
                                     with: .color(played ? .secondary.opacity(0.55) : .primary.opacity(0.9)))
                        }
                    }
                }

                // Playhead with end dots.
                ctx.fill(Path(CGRect(x: mid - 1, y: 4, width: 2, height: size.height - 8)), with: .color(playheadColor))
                for y in [CGFloat(4), size.height - 4] {
                    ctx.fill(Path(ellipseIn: CGRect(x: mid - 4, y: y - 4, width: 8, height: 8)), with: .color(playheadColor))
                }
            }
            .background(Color.black.opacity(0.22))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        if dragStartTime == nil { dragStartTime = time }
                        let t = (dragStartTime ?? 0) - Double(g.translation.width / Self.pointsPerSecond)
                        onScrub(min(max(t, 0), duration))
                    }
                    .onEnded { _ in dragStartTime = nil }
            )

            TimeRulerView(time: time)
                .frame(height: 24)
        }
    }
}

/// Second labels and quarter-second ticks that scroll with the big waveform.
struct TimeRulerView: View {
    let time: TimeInterval

    var body: some View {
        Canvas { ctx, size in
            let mid = size.width / 2
            let pps = LiveWaveformView.pointsPerSecond
            let start = max(0, Int(floor((time - Double(mid / pps)) * 4)))
            let end = Int(ceil((time + Double(mid / pps)) * 4))
            guard start <= end else { return }
            for q in start...end {
                let t = Double(q) / 4
                let x = mid + CGFloat(t - time) * pps
                let major = q % 4 == 0
                ctx.fill(Path(CGRect(x: x, y: 0, width: 1, height: major ? 7 : 4)),
                         with: .color(.secondary.opacity(major ? 0.7 : 0.4)))
                if major {
                    let label = Text(String(format: "%d:%02d", Int(t) / 60, Int(t) % 60))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(.secondary)
                    ctx.draw(label, at: CGPoint(x: x + 3, y: 9), anchor: .topLeading)
                }
            }
        }
    }
}

/// Whole-recording overview with a playhead marker. Click or drag to seek.
struct OverviewWaveformView: View {
    let waveform: WaveformData?
    let progress: Double  // 0…1
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let step: CGFloat = 3
                let bars = waveform?.resampled(to: Int(size.width / step)) ?? []
                let maxBar = size.height * 0.8
                for (i, p) in bars.enumerated() {
                    let h = max(1.5, CGFloat(p) * maxBar)
                    let rect = CGRect(x: CGFloat(i) * step + 1, y: (size.height - h) / 2, width: 1.5, height: h)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(.primary.opacity(0.75)))
                }
                let x = min(max(CGFloat(progress) * size.width, 1), size.width - 1)
                ctx.fill(Path(roundedRect: CGRect(x: x - 1.5, y: 0, width: 3, height: size.height), cornerRadius: 1.5),
                         with: .color(playheadColor))
            }
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.18)))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in onSeek(min(max(Double((g.location.x - 6) / (geo.size.width - 12)), 0), 1)) }
            )
        }
    }
}
