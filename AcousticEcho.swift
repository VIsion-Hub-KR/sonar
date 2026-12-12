import Foundation

// The system capture is the far-end reference. Only the microphone is cleaned;
// computer audio is passed through unchanged. No model, network, or audio output.
// A bounded 120ms microphone buffer accommodates callback ordering and a 40ms
// reference lookahead. The adaptive filter handles the remaining acoustic delay.
final class AcousticEchoCanceller {
    static let rate = 16_000
    static let frame = 160
    private let native: UnsafeMutableRawPointer
    private let capacity = 65_536
    private var reference = [Float](repeating: 0, count: 65_536)
    private var stamps = [Int](repeating: -1, count: 65_536)
    private var pending: [Float] = []
    private var head = 0
    private var pendingStart: Double?
    private var far = [Float](repeating: 0, count: 160)
    private var near = [Float](repeating: 0, count: 160)
    private var clean = [Float](repeating: 0, count: 160)
    private(set) var frames = 0
    private(set) var referenceMisses = 0
    private(set) var resets = 0
    var onOutput: (([Float], Double) throws -> Void)?

    init() throws {
        guard let state = LectureEchoCreate() else {
            throw NSError(domain: "LectureEcho", code: 1, userInfo: [NSLocalizedDescriptionKey: "스피커 소리 중복 제거를 준비하지 못했습니다."])
        }
        native = state
    }
    deinit { LectureEchoDestroy(native) }
    func addReference(_ values: [Float], at time: Double) {
        guard time.isFinite, time >= 0 else { return }
        let start = Int((time*Double(Self.rate)).rounded())
        for (offset, value) in values.enumerated() {
            let index = start+offset, slot = index & (capacity-1)
            reference[slot] = value.isFinite ? value : 0; stamps[slot] = index
        }
    }
    func addMicrophone(_ values: [Float], at time: Double, now: Double) throws {
        guard !values.isEmpty, time.isFinite, time >= 0 else { return }
        if let start = pendingStart {
            let expected = start+Double(pending.count-head)/Double(Self.rate)
            if abs(time-expected) > 0.05 {
                try flush(); LectureEchoReset(native); resets += 1
            }
        }
        if pendingStart == nil { pendingStart = time }
        pending.append(contentsOf: values)
        try drain(before: now-0.12)
        // A stalled timer cannot grow a second recording-sized in-memory buffer.
        if pending.count-head > Self.rate/2 { try drain(before: now) }
    }
    func drain(before time: Double) throws {
        guard let start = pendingStart else { return }
        var output: [Float] = [], position = start
        while pending.count-head >= Self.frame && position+0.01 <= time {
            let at = Int(((position+0.04)*Double(Self.rate)).rounded())
            var present = 0
            for i in 0..<Self.frame {
                near[i] = pending[head+i]
                let index = at+i, slot = index & (capacity-1)
                if stamps[slot] == index { far[i] = reference[slot]; present += 1 }
                else { far[i] = 0 }
            }
            if present == Self.frame {
                near.withUnsafeBufferPointer { n in far.withUnsafeBufferPointer { f in clean.withUnsafeMutableBufferPointer { c in
                    LectureEchoProcess(native, n.baseAddress!, f.baseAddress!, c.baseAddress!)
                } } }
                output.append(contentsOf: clean); frames += 1
            } else {
                // Unknown reference must not be interpreted as silence or mute
                // an unrelated speaker. Reset stale filters, preserve the input.
                output.append(contentsOf: near); referenceMisses += 1
                LectureEchoReset(native)
            }
            head += Self.frame; position += 0.01
        }
        guard !output.isEmpty else { return }
        pendingStart = position
        if head >= 4096 || head == pending.count { pending.removeFirst(head); head = 0 }
        try onOutput?(output, start)
    }
    func flush() throws {
        try drain(before: .infinity)
        if let start = pendingStart, head < pending.count {
            // Preserve the final partial 10ms verbatim; never drop the last word.
            try onOutput?(Array(pending[head...]), start)
        }
        pending.removeAll(keepingCapacity: true); head = 0; pendingStart = nil
    }
}
