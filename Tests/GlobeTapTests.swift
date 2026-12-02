import AppKit
import Testing
@testable import GlobeTap

@MainActor
struct ChannelTests {
    /// Our end wrapped in a Channel, the peer as a raw fd.
    private let fds: [Int32]
    private let channel: Channel

    init() throws {
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        self.fds = fds
        channel = Channel(fd: fds[0])
    }

    private func writePeer(_ bytes: [UInt8]) { #expect(write(fds[1], bytes, bytes.count) == bytes.count) }

    @Test func framesAreLittleEndianWithKindFirst() {
        #expect(channel.send(.ping, 0x0102_0304))
        var frame = [UInt8](repeating: 0, count: 8)
        #expect(read(fds[1], &frame, 8) == 8)
        #expect(frame == [3, 0, 0, 0, 4, 3, 2, 1])
    }

    @Test(arguments: 0...16)
    func framesSurviveAnySplit(at split: Int) throws {
        let stream: [UInt8] = [3, 0, 0, 0, 7, 0, 0, 0, 4, 0, 0, 0, 7, 0, 0, 0] // ping 7, pong 7
        var received: [Channel.Kind] = []
        for part in [stream[..<split], stream[split...]] where !part.isEmpty {
            writePeer(Array(part))
            received += try #require(channel.receive()).map(\.kind)
        }
        #expect(received == [.ping, .pong])
    }

    @Test func unknownKindsAreSkippedWithoutLosingSync() throws {
        writePeer([9, 0, 0, 0, 1, 0, 0, 0] + [4, 0, 0, 0, 5, 0, 0, 0])
        let frames = try #require(channel.receive())
        #expect(frames.map(\.kind) == [.pong])
        #expect(frames.map(\.seq) == [5])
    }

    @Test func peerGoneIsNil() {
        writePeer([3, 0, 0]) // a torn frame does not count as a frame
        close(fds[1])
        #expect(channel.receive() == nil)
    }
}

@MainActor
struct ChildStatusTests {
    @Test(arguments: [
        (Int32(0x0000), ChildStatus.exited(0)), (0x0100, .exited(1)), (0xFF00, .exited(255)),
        (0x0009, .signaled(9)), (0x008B, .signaled(11)), // 0x80: core dumped
        (0x117F, .stopped), (0x137F, .stopped),
    ])
    func decodesWaitStatus(_ status: Int32, _ expected: ChildStatus) {
        #expect(ChildStatus(status) == expected)
    }
}

@MainActor
struct PlateOriginTests {
    private let size = NSSize(width: 44, height: 26)
    private let main = (frame: NSRect(x: 0, y: 0, width: 1000, height: 800), visible: NSRect(x: 0, y: 50, width: 1000, height: 725))
    private let below = (frame: NSRect(x: 1000, y: -200, width: 800, height: 600), visible: NSRect(x: 1000, y: -200, width: 800, height: 575))

    private func origin(anchor: CGRect?, mouse: NSPoint = .zero, screens: [(frame: NSRect, visible: NSRect)]? = nil) -> NSPoint {
        Indicator.origin(anchor: anchor, mouse: mouse, size: size, primaryHeight: 800, screens: screens ?? [main])
    }

    @Test func belowTheCaret() {
        #expect(origin(anchor: CGRect(x: 100, y: 200, width: 0, height: 18)) == NSPoint(x: 96, y: 552))
    }

    @Test func aboveTheCaretWhenNoRoomBelow() {
        #expect(origin(anchor: CGRect(x: 100, y: 740, width: 0, height: 18)) == NSPoint(x: 96, y: 64))
    }

    @Test func clampedToTheVisibleFrame() {
        #expect(origin(anchor: CGRect(x: 998, y: 200, width: 0, height: 18)) == NSPoint(x: 956, y: 552))
    }

    @Test func onTheScreenOfTheCaret() {
        let anchor = CGRect(x: 1200, y: 482, width: 0, height: 18) // AX y grows down from the primary screen's top
        #expect(origin(anchor: anchor, screens: [main, below]) == NSPoint(x: 1196, y: 270))
    }

    @Test(arguments: [CGRect(x: CGFloat.nan, y: 200, width: 0, height: 18), CGRect(x: 5000, y: 5000, width: 0, height: 18), nil])
    func bogusOrMissingAnchorFallsBackToTheMouse(_ anchor: CGRect?) {
        #expect(origin(anchor: anchor, mouse: NSPoint(x: 500, y: 500)) == NSPoint(x: 512, y: 462))
    }

    @Test func mouseNearTheBottomFlipsAbove() {
        #expect(origin(anchor: nil, mouse: NSPoint(x: 500, y: 60)) == NSPoint(x: 512, y: 72))
    }
}
