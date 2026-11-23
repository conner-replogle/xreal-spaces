import Foundation
import Network
import QuartzCore
import XrealSpacesCore

/// TCP client for the One-series IMU stream (169.254.2.1:52998). Reconnects automatically.
final class ImuStream {
    static let host = NWEndpoint.Host("169.254.2.1")
    static let port: NWEndpoint.Port = 52998

    var onSample: ((ImuSample, Double) -> Void)?
    var onStateChange: ((String) -> Void)?

    private let queue = DispatchQueue(label: "imu.stream", qos: .userInteractive)
    private var connection: NWConnection?
    private var parser = ImuFrameParser()
    private var running = false
    private(set) var bytesReceived = 0

    func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.running = false
            self.connection?.cancel()
            self.connection = nil
        }
    }

    private func connect() {
        guard running else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        let conn = NWConnection(host: Self.host, port: Self.port, using: params)
        connection = conn
        parser = ImuFrameParser()
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Log.info("imu", "connected")
                self.onStateChange?("connected")
                self.receive(on: conn)
            case .waiting(let err):
                self.onStateChange?("waiting: \(err.localizedDescription)")
                Log.info("imu", "waiting: \(err)")
                self.retry(conn)
            case .failed(let err):
                self.onStateChange?("failed: \(err.localizedDescription)")
                Log.info("imu", "failed: \(err)")
                self.retry(conn)
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func retry(_ conn: NWConnection) {
        conn.cancel()
        guard running, connection === conn else { return }
        connection = nil
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.connect() }
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.bytesReceived += data.count
                let now = CACurrentMediaTime()
                for s in self.parser.feed(data) { self.onSample?(s, now) }
            }
            if complete || error != nil {
                Log.info("imu", "stream ended: \(error.map { "\($0)" } ?? "closed by glasses")")
                self.onStateChange?("disconnected")
                self.retry(conn)
                return
            }
            self.receive(on: conn)
        }
    }
}
