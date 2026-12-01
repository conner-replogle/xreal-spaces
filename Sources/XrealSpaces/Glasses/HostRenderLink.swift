import Darwin
import QuartzCore
import Foundation
import XrealSpacesCore

/// The connections that put the glasses in host render and keep it fed (see `HostRender`):
/// - **poses**: one TCP connection to the control port carrying a head pose per IMU sample (~1000/s) to the
///   glasses' remote tracker; never blocks the caller (a full buffer drops that pose, as the reference does);
/// - **control**: a second connection with a heartbeat every 50 ms (as XREAL's software keeps), which sends
///   scene mode 1 (host render on) and glasses mode LSR, and scene mode 0 on the way out.
///
/// Both read whatever the glasses send so nothing backs up, and redial if dropped.
final class HostRenderLink: @unchecked Sendable {
    private let host = "169.254.2.1", port: UInt16 = 52999
    private let lock = NSLock()
    private var poseFD: Int32 = -1
    private var controlFD: Int32 = -1
    private var running = false
    private var generation = 0
    private var sent = 0, failed = 0
    private var lastSent = 0.0
    private var nextTx: UInt32 = 0x4000_0000
    private var pending: [UInt32: (ControlCodec.Response?) -> Void] = [:]

    var isRunning: Bool { lock.withLock { running } }
    /// A pose reached the socket in the last 100 ms.
    var isFed: Bool { lock.withLock { running && poseFD >= 0 && CACurrentMediaTime() - lastSent < 0.1 } }

    func start() {
        let gen = lock.withLock { () -> Int? in
            guard !running else { return nil }
            running = true
            generation += 1
            return generation
        }
        guard let gen else { return }
        thread("xreal.hostrender.poses") { [weak self] in self?.holdPoses(gen) }
        thread("xreal.hostrender.control") { [weak self] in self?.holdControl(gen) }
        thread("xreal.hostrender.heartbeat") { [weak self] in self?.beat(gen) }
    }

    private func alive(_ gen: Int) -> Bool { lock.withLock { running && generation == gen } }

    func stop() {
        let (p, c) = lock.withLock { () -> (Int32, Int32) in
            running = false
            defer { poseFD = -1; controlFD = -1 }
            return (poseFD, controlFD)
        }
        if p >= 0 { shutdown(p, SHUT_RDWR); close(p) }
        if c >= 0 { shutdown(c, SHUT_RDWR); close(c) }
        let waiting = lock.withLock { () -> [(ControlCodec.Response?) -> Void] in defer { pending.removeAll() }; return Array(pending.values) }
        waiting.forEach { $0(nil) }
    }

    /// (sent, not sent) since the last call.
    func takeStats() -> (sent: Int, failed: Int) {
        lock.withLock { defer { sent = 0; failed = 0 }; return (sent, failed) }
    }

    /// One head pose (head → world, x y z w) at `timestampNs` on the glasses' IMU clock. Any thread; never waits.
    func sendPose(_ q: SIMD4<Float>, timestampNs: UInt64) {
        let msg = HostRender.poseMessage(q, timestampNs: timestampNs)
        lock.lock()
        defer { lock.unlock() }
        guard poseFD >= 0 else { failed += 1; return }
        let n = msg.withUnsafeBytes { Darwin.send(poseFD, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        if n == msg.count {
            sent += 1
            lastSent = CACurrentMediaTime()
        } else {
            failed += 1
            // Nothing sent for a full buffer leaves the stream whole; part of a message, or an error, doesn't.
            if n >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK) { shutdown(poseFD, SHUT_RDWR) }
        }
    }

    /// Scene mode 1 (host render on), then glasses mode LSR. Completion: the glasses' status (0 = accepted),
    /// or nil without an answer.
    func enter(completion: @escaping (UInt32?) -> Void) {
        transact(HostRender.sceneModeCommand, ControlCodec.setBody(1)) { [weak self] r in
            let status: UInt32? = { if case .status(let s)? = r { return s }; return r == nil ? nil : 0 }()
            if status == 0, let self {
                self.sendControl(HostRender.lateWarpMessage())
            }
            completion(status)
        }
    }

    /// Scene mode 0 (host render off), waiting at most `timeout`.
    func leave(timeout: TimeInterval = 0.8) {
        let sem = DispatchSemaphore(value: 0)
        transact(HostRender.sceneModeCommand, ControlCodec.actionBody()) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + timeout)
    }

    /// The glasses' own screen-size factor, or nil.
    func screenSize() -> Float? {
        let sem = DispatchSemaphore(value: 0)
        var out: Float?
        transactRaw(HostRender.getScreenSize, ControlCodec.getBody()) { body in out = body.flatMap(HostRender.floatField2); sem.signal() }
        _ = sem.wait(timeout: .now() + 3)
        return out
    }

    /// Sets the glasses' own screen-size factor; true if they accepted it.
    @discardableResult
    func setScreenSize(_ v: Float) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        transact(HostRender.setScreenSize, HostRender.floatSetBody(v)) { r in
            if case .status(let st)? = r { ok = st == 0 }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 3)
        return ok
    }

    /// The glasses' own log on (they connect back to 169.254.2.10:51989) or off.
    func setNetLog(_ on: Bool, completion: @escaping (ControlCodec.Response?) -> Void = { _ in }) {
        transact(HostRender.netLogCommand, on ? ControlCodec.setBody(1) : ControlCodec.actionBody(), completion: completion)
    }

    // MARK: Connections

    private func thread(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let t = Thread(block: body)
        t.name = name
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func dial() -> Int32? {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { close(s); return nil }
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        return s
    }

    private func holdPoses(_ gen: Int) {
        var said = false
        while alive(gen) {
            guard let s = dial() else {
                if !said { Log.info("hostrender", "no connection for the poses yet"); said = true }
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            guard lock.withLock({ () -> Bool in guard running && generation == gen else { return false }; poseFD = s; return true }) else { close(s); return }
            Log.info("hostrender", "streaming head poses to the glasses")
            said = false
            readFrames(s) { _ in }             // the glasses ask for poses now and then; drained
            lock.withLock { if poseFD == s { poseFD = -1 } }
            close(s)
            if alive(gen) { Log.info("hostrender", "pose connection closed; dialling again"); Thread.sleep(forTimeInterval: 1) }
        }
    }

    private func holdControl(_ gen: Int) {
        while alive(gen) {
            guard let s = dial() else { Thread.sleep(forTimeInterval: 1); continue }
            guard lock.withLock({ () -> Bool in guard running && generation == gen else { return false }; controlFD = s; return true }) else { close(s); return }
            readFrames(s) { [weak self] frame in
                guard let self else { return }
                if frame.command == HostRender.heartbeatCommand { return }
                if frame.command == 0xFFDE {
                    Log.info("hostrender", "the glasses don't support a command: \(frame.body)")
                }
                if self.rawWanted.withLock({ $0.contains(frame.command) }) {
                    self.lastRaw.withLock { $0[frame.command] = frame.body }
                }
                if let reply = self.lock.withLock({ self.pending.removeValue(forKey: frame.transactionID) }) {
                    reply(ControlCodec.parseResponse(frame.body))
                }
            }
            lock.withLock { if controlFD == s { controlFD = -1 } }
            close(s)
            if alive(gen) { Log.info("hostrender", "control connection closed; dialling again"); Thread.sleep(forTimeInterval: 1) }
        }
    }

    private func beat(_ gen: Int) {
        while alive(gen) {
            sendControl(HostRender.heartbeat(hostNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func sendControl(_ bytes: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        guard controlFD >= 0 else { return }
        let n = bytes.withUnsafeBytes { Darwin.send(controlFD, $0.baseAddress, $0.count, 0) }
        if n != bytes.count { shutdown(controlFD, SHUT_RDWR) }
    }

    private func transactRaw(_ command: UInt16, _ body: [UInt8], completion: @escaping ([UInt8]?) -> Void) {
        rawWanted.withLock { $0.insert(command) }
        transact(command, body) { [weak self] _ in
            let b = self?.lastRaw.withLock { $0[command] }
            completion(b)
        }
    }
    private let rawWanted = Locked<Set<UInt16>>([])
    private let lastRaw = Locked<[UInt16: [UInt8]]>([:])

    private func transact(_ command: UInt16, _ body: [UInt8], completion: @escaping (ControlCodec.Response?) -> Void) {
        // Wait (briefly) for the control connection after start().
        let deadline = CACurrentMediaTime() + 3
        while lock.withLock({ controlFD < 0 && running }), CACurrentMediaTime() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        let tx = lock.withLock { () -> UInt32 in nextTx = (nextTx + 1) & 0x7FFF_FFFF; pending[nextTx] = completion; return nextTx }
        sendControl(ControlFrame(command: command, transactionID: tx, body: body).encoded())
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            if let c = self?.lock.withLock({ self?.pending.removeValue(forKey: tx) }) {
                Log.info("hostrender", String(format: "no reply to 0x%04X", command))
                c(nil)
            }
        }
    }

    /// Reads length-framed messages until the connection ends.
    private func readFrames(_ s: Int32, _ handle: (ControlFrame) -> Void) {
        var buffer: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(s, $0.baseAddress, $0.count) }
            if n <= 0 { return }
            buffer += chunk[0..<n]
            let (frames, consumed) = ControlCodec.decodeFrames(buffer)
            buffer.removeFirst(consumed)
            frames.forEach(handle)
            if buffer.count > 1 << 22 { return }
        }
    }
}

/// The glasses' own log (net log, 0x2828): their modules connect to 169.254.2.10:51989 and write lines. We
/// keep the ones that matter and watch the compositor's status (every 1000 frames): host render is
/// `scene:1` with tracker (`percep`) 100.
final class GlassesNetLog: @unchecked Sendable {
    private var server: Int32 = -1
    private let lock = NSLock()
    private var file: FileHandle?
    /// (held, status line) for every compositor status line.
    var onStatus: ((Bool, String) -> Void)?
    /// The picture as the compositor places it: quad width, height and distance (m), and its own fov factor.
    var onQuad: ((_ width: Double, _ height: Double, _ distance: Double, _ fov: Double) -> Void)?
    private(set) var lines = 0

    func start(path: String) -> Bool {
        FileManager.default.createFile(atPath: path, contents: nil)
        file = FileHandle(forWritingAtPath: path)
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(51989).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(s, 16) == 0 else { close(s); return false }
        server = s
        let t = Thread { [weak self] in self?.accept() }
        t.name = "xreal.netlog"
        t.start()
        return true
    }

    func stop() {
        if server >= 0 { shutdown(server, SHUT_RDWR); close(server); server = -1 }
        lock.withLock { try? file?.close(); file = nil }
    }

    private func accept() {
        while server >= 0 {
            let c = Darwin.accept(server, nil, nil)
            if c < 0 { return }
            let t = Thread { [weak self] in self?.read(c) }
            t.name = "xreal.netlog.conn"
            t.start()
        }
    }

    private static let status = try! NSRegularExpression(pattern: #"space:\d+ scene:(\d+) plane:\d+ percep:(\d+) .*?duty:([\d.]+)"#)
    private static let quad = try! NSRegularExpression(pattern: #"quad:([\d.]+)x([\d.]+)\(([-\d.]+),([-\d.]+),([-\d.]+)\)(?: fov:\(([\d.]+))?"#)
    private static let shown = try! NSRegularExpression(pattern: #"scene_mode changed|perception_type|Switch perception|SetPoseGuid|Warp error|invalid scene|unsupported|unexpected metadata|metadata_internal"#, options: .caseInsensitive)

    private func read(_ c: Int32) {
        defer { close(c) }
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(c, $0.baseAddress, $0.count) }
            if n <= 0 { return }
            pending.append(contentsOf: chunk[0..<n])
            while let nl = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...nl)
                handle(line)
            }
        }
    }

    private func handle(_ line: String) {
        lock.withLock {
            lines += 1
            file?.write(Data((line + "\n").utf8))
        }
        let r = NSRange(line.startIndex..., in: line)
        if Self.shown.firstMatch(in: line, range: r) != nil { Log.info("glasses", String(line.suffix(220))) }
        if let m = Self.status.firstMatch(in: line, range: r),
           let scene = Range(m.range(at: 1), in: line), let percep = Range(m.range(at: 2), in: line),
           let duty = Range(m.range(at: 3), in: line) {
            let held = line[scene] == "1" && line[percep] == "100"
            let worn = (Double(line[duty]) ?? 1) > 0
            if worn { onStatus?(held, String(line.suffix(200))) }
            if worn, held, let q = Self.quad.firstMatch(in: line, range: r),
               let w = Range(q.range(at: 1), in: line).flatMap({ Double(line[$0]) }),
               let h = Range(q.range(at: 2), in: line).flatMap({ Double(line[$0]) }),
               let z = Range(q.range(at: 5), in: line).flatMap({ Double(line[$0]) }) {
                let fov = Range(q.range(at: 6), in: line).flatMap { Double(line[$0]) } ?? 1
                onQuad?(w, h, abs(z), fov)
            }
        }
    }
}

/// A value behind a lock.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func withLock<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}
