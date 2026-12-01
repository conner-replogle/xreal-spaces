import Foundation

/// Records both IMU streams (glasses + MacBook) for offline tuning.
/// Lines: `h <t> gx gy gz ax ay az temp` (glasses, raw sensor frame, temperature °C) and
/// `c <t> gx gy gz ax ay az` (MacBook, render frame).
final class MotionRecorder {
    private let queue = DispatchQueue(label: "motion.recorder")
    private var handle: FileHandle?
    private var buffer = ""
    private(set) var url: URL?
    var isRecording: Bool { queue.sync { handle != nil } }

    func start() -> URL? {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/XrealSpaces", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let u = dir.appendingPathComponent("motion-\(f.string(from: Date())).txt")
        FileManager.default.createFile(atPath: u.path, contents: nil)
        queue.sync { handle = try? FileHandle(forWritingTo: u); url = u }
        return u
    }

    func stop() {
        queue.sync {
            flushLocked()
            try? handle?.close()
            handle = nil
        }
    }

    func record(_ kind: Character, _ t: Double, _ g: SIMD3<Double>, _ a: SIMD3<Double>, temperature: Double? = nil) {
        queue.async {
            guard self.handle != nil else { return }
            self.buffer += String(format: "%@ %.6f %.6f %.6f %.6f %.5f %.5f %.5f", String(kind), t, g.x, g.y, g.z, a.x, a.y, a.z)
                + (temperature.map { String(format: " %.2f", $0) } ?? "") + "\n"
            if self.buffer.utf8.count > 64_000 { self.flushLocked() }
        }
    }

    /// The head pose we streamed to the glasses (head → world, x y z w) for the sample at host time t.
    func recordPose(_ t: Double, _ q: SIMD4<Float>) {
        queue.async {
            guard self.handle != nil else { return }
            self.buffer += String(format: "q %.6f %.6f %.6f %.6f %.6f\n", t, q.x, q.y, q.z, q.w)
            if self.buffer.utf8.count > 64_000 { self.flushLocked() }
        }
    }

    /// A free-text marker ("# <time> <text>"), e.g. the wearer pressing ⌃⌥M when they see the problem.
    func note(_ t: Double, _ text: String) {
        queue.async {
            guard self.handle != nil else { return }
            self.buffer += String(format: "# %.6f ", t) + text + "\n"
            self.flushLocked()
        }
    }

    private func flushLocked() {
        guard !buffer.isEmpty else { return }
        handle?.write(Data(buffer.utf8))
        buffer = ""
    }
}
