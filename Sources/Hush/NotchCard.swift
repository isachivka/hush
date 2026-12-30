import Foundation

/// Shows this app as a card in the Notch Limits panel instead of a menu bar icon.
/// The protocol: https://github.com/isachivka/notch-limits/blob/main/docs/api.md
/// The same file lives in hush and meet-recorder.
@MainActor
final class NotchCard {
    private let card: () -> [String: Any]
    private let onAction: (_ item: String, _ value: Any?) -> Void
    private let onEmbedded: (Bool) -> Void

    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var input = Data()
    private var lastSent: Data?
    /// Uptime, not the date: time asleep does not count.
    private var lastShown: TimeInterval?
    private var embedded = false
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var updating = false

    private static let interval: TimeInterval = 2
    private static let patience: TimeInterval = 6

    /// `card` is the "card" object of the protocol, asked for on every send.
    init(card: @escaping () -> [String: Any],
         onAction: @escaping (_ item: String, _ value: Any?) -> Void,
         onEmbedded: @escaping (Bool) -> Void) {
        self.card = card
        self.onAction = onAction
        self.onEmbedded = onEmbedded
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.async { [weak self] in self?.tick() }
    }

    /// Something in the card may have changed. Cheap to call often.
    func update() {
        guard !updating else { return }
        updating = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updating = false
            self.send(evenIfSame: false)
        }
    }

    private func tick() {
        if fd < 0 { connect() }
        send(evenIfSame: true)
        let fresh = lastShown.map { ProcessInfo.processInfo.systemUptime - $0 < Self.patience } ?? false
        if !fresh { setEmbedded(false) }
    }

    private func setEmbedded(_ on: Bool) {
        guard on != embedded else { return }
        embedded = on
        // With no icon on screen macOS would slow the timer down.
        if on {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "card in Notch Limits")
        } else if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        onEmbedded(on)
    }

    private func connect() {
        let path = NSHomeDirectory() + "/Library/Application Support/NotchLimits/notch.sock"
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

        let new = socket(AF_UNIX, SOCK_STREAM, 0)
        guard new >= 0 else { return }
        _ = fcntl(new, F_SETFL, O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(new, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(new, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected else { close(new); return }

        fd = new
        input = Data()
        lastSent = nil
        let source = DispatchSource.makeReadSource(fileDescriptor: new, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.read() }
        }
        source.setCancelHandler { close(new) }
        source.resume()
        self.source = source
    }

    private func disconnect() {
        source?.cancel()
        source = nil
        fd = -1
    }

    private func send(evenIfSame: Bool) {
        guard fd >= 0,
              var line = try? JSONSerialization.data(withJSONObject: ["card": card()], options: .sortedKeys)
        else { return }
        guard evenIfSame || line != lastSent else { return }
        lastSent = line
        line.append(0x0A)
        if line.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) != line.count { disconnect() }
    }

    private func read() {
        guard fd >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let count = Darwin.read(fd, &chunk, chunk.count)
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else { return disconnect() }
        input.append(contentsOf: chunk[0..<count])
        while let end = input.firstIndex(of: 0x0A) {
            let line = Data(input[input.startIndex..<end])
            input = Data(input[(end + 1)...])
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            switch message["type"] as? String {
            case "shown":
                lastShown = ProcessInfo.processInfo.systemUptime
                setEmbedded(true)
            case "action":
                if let item = message["item"] as? String { onAction(item, message["value"]) }
                update()
            case "error":
                NSLog("Notch Limits refused the card: \(message["message"] ?? "")")
            default:
                break
            }
        }
    }
}
