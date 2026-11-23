import Foundation
import Network
import XrealSpacesCore

/// Best-effort client for the glasses' control port (52999). Command IDs were verified on
/// XREAL One / One Pro firmware; on the 1S responses are logged so they can be checked.
final class ControlChannel {
    private let queue = DispatchQueue(label: "glasses.control")
    private var connection: NWConnection?
    private var buffer: [UInt8] = []
    private var nextTx: UInt32 = 1
    private var pending: [UInt32: (ControlCodec.Response) -> Void] = [:]

    var isConnected: Bool { queue.sync { connection?.state == .ready } }

    func connect(completion: @escaping (Bool) -> Void) {
        queue.async {
            if let c = self.connection, c.state == .ready { completion(true); return }
            let conn = NWConnection(host: "169.254.2.1", port: 52999, using: .tcp)
            self.connection = conn
            var done = false
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !done { done = true; completion(true) }
                    self.receive(conn)
                case .failed, .waiting:
                    if !done { done = true; completion(false) }
                    conn.cancel()
                default: break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    func close() {
        queue.async { self.connection?.cancel(); self.connection = nil; self.pending.removeAll() }
    }

    func get(_ cmd: ControlCommand, completion: @escaping (ControlCodec.Response) -> Void) {
        send(cmd.rawValue, body: ControlCodec.getBody(), completion: completion)
    }

    func set(_ cmd: ControlCommand, _ value: UInt32, completion: @escaping (ControlCodec.Response) -> Void = { _ in }) {
        send(cmd.rawValue, body: ControlCodec.setBody(value), completion: completion)
    }

    /// Re-anchors the glasses' own canvas in front of the current head direction (verified on the 1S).
    func recenterGlasses(completion: @escaping (ControlCodec.Response) -> Void = { _ in }) {
        send(ControlCommand.nativeRecenter.rawValue, body: ControlCodec.actionBody(), completion: completion)
    }

    /// Sends and waits (bounded) — for use during app termination.
    func setAndWait(_ cmd: ControlCommand, _ value: UInt32, timeout: TimeInterval = 0.6) {
        let sem = DispatchSemaphore(value: 0)
        set(cmd, value) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + timeout)
    }

    private func send(_ cmd: UInt16, body: [UInt8], completion: @escaping (ControlCodec.Response) -> Void) {
        queue.async {
            guard let conn = self.connection else { completion(.raw([])); return }
            let tx = self.nextTx
            self.nextTx += 1
            self.pending[tx] = completion
            let frame = ControlFrame(command: cmd, transactionID: tx, body: body)
            conn.send(content: Data(frame.encoded()), completion: .contentProcessed { _ in })
            self.queue.asyncAfter(deadline: .now() + 2) {
                if let c = self.pending.removeValue(forKey: tx) {
                    Log.info("control", String(format: "timeout cmd=0x%04X", cmd))
                    c(.raw([]))
                }
            }
        }
    }

    private func receive(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
            if let data { self.buffer += data }
            let (frames, consumed) = ControlCodec.decodeFrames(self.buffer)
            self.buffer.removeFirst(consumed)
            for f in frames {
                let resp = ControlCodec.parseResponse(f.body)
                if let c = self.pending.removeValue(forKey: f.transactionID) {
                    c(resp)
                } else {
                    Log.info("control", String(format: "event cmd=0x%04X ", f.command) + "\(resp)")
                }
            }
            if complete || error != nil { conn.cancel(); return }
            self.receive(conn)
        }
    }
}
