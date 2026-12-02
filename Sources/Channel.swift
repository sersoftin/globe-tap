import Foundation

/// The supervisor–agent link: fixed 8-byte frames (kind: u8, 3 zero bytes, seq: u32 LE) over a nonblocking socketpair.
final class Channel {
    enum Kind: UInt8 { case ready = 1, paused, ping, pong }

    /// Runs before exiting on a broken channel; the supervisor uses it to kill and reap its agent first.
    static var onBrokenWrite: () -> Void = {}

    private let fd: Int32
    private var buffer: [UInt8] = []
    private var source: DispatchSourceRead?

    init(fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    func onReadable(_ handler: @escaping () -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler(handler: handler)
        source.setCancelHandler { [fd] in Darwin.close(fd) } // only once the source is gone may the fd number be reused
        source.resume()
        self.source = source
    }

    func close() {
        source?.cancel()
        source = nil
    }

    /// Writes one whole frame. false = nothing written: EAGAIN, or EPIPE (the peer is gone; its EOF reaches the reader).
    @discardableResult
    func send(_ kind: Kind, _ seq: UInt32 = 0) -> Bool {
        var frame = [UInt8](repeating: 0, count: 8)
        frame[0] = kind.rawValue
        withUnsafeBytes(of: seq.littleEndian) { frame.replaceSubrange(4..<8, with: $0) }
        let written = write(fd, frame, 8)
        if written == 8 { return true }
        if written < 0 && (errno == EAGAIN || errno == EPIPE) { return false }
        // shortcut: a torn frame or a write error ends this process instead of buffering the rest; Globe falls back
        // to native. Upgrade if ever logged.
        log("frame write failed (\(written), errno \(errno)): exiting")
        Self.onBrokenWrite()
        exit(1)
    }

    /// Everything available as complete frames; a partial frame waits for the rest. nil = EOF or error.
    func receive() -> [(kind: Kind, seq: UInt32)]? {
        var chunk = [UInt8](repeating: 0, count: 256)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count > 0 { buffer += chunk[..<count]; continue }
            if count == 0 { return nil }
            if errno == EINTR { continue }
            if errno == EAGAIN { break }
            return nil
        }
        var frames: [(kind: Kind, seq: UInt32)] = []
        while buffer.count >= 8 {
            let seq = buffer[4..<8].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            if let kind = Kind(rawValue: buffer[0]) { frames.append((kind, seq)) } // unknown kinds are skipped
            buffer.removeFirst(8)
        }
        return frames
    }
}
