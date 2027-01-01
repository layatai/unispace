import CoreGraphics
import XCTest
import UniSpaceDomain
@testable import UniSpaceApplication

final class SeamlessWindowTests: XCTestCase {
    private func lease() -> WindowPresentationLease {
        WindowPresentationLease(windowID: RemoteWindowID(), source: DeviceID(), destination: DeviceID())
    }
    private func frame(_ lease: WindowPresentationLease, sequence: UInt64 = 0, key: Bool = true) -> SeamlessVideoFrame {
        SeamlessVideoFrame(epoch: lease.epoch, sequence: sequence, width: 640, height: 480,
            keyframe: key, sps: Data([0x67, 1]), pps: Data([0x68, 1]), bytes: Data([0, 0, 0, 2, key ? 0x65 : 0x41, 1]))
    }
    func testOnlyAcceptedDestinationCanControlUnexpiredLease() throws {
        let lease = lease()
        var state = WindowPresentationState()
        let duration = SeamlessWindowLimits.leaseDuration
        try state.offer(lease, now: 10)
        XCTAssertFalse(state.authorizes(epoch: lease.epoch, peer: lease.destination, now: 11))
        XCTAssertThrowsError(try state.offer(self.lease(), now: 11))
        try state.accept(lease, now: 11)
        XCTAssertTrue(state.authorizes(epoch: lease.epoch, peer: lease.destination, now: 12))
        XCTAssertFalse(state.authorizes(epoch: UUID(), peer: lease.destination, now: 12))
        XCTAssertFalse(state.authorizes(epoch: lease.epoch, peer: lease.source, now: 12))
        XCTAssertFalse(state.authorizes(epoch: lease.epoch, peer: lease.destination, now: 11 + duration))
        XCTAssertTrue(state.expire(now: 11 + duration))
        XCTAssertEqual(state.phase, .idle)
    }
    func testExpiredLeaseCannotBeRevivedByLateHeartbeatOrAcceptance() throws {
        let lease = lease()
        var state = WindowPresentationState()
        let duration = SeamlessWindowLimits.leaseDuration
        try state.offer(lease, now: 0)
        XCTAssertThrowsError(try state.accept(lease, now: duration))
        state.release()
        try state.offer(lease, now: 20)
        try state.accept(lease, now: 21)
        XCTAssertThrowsError(try state.renew(epoch: lease.epoch, now: 21 + duration))
        XCTAssertFalse(state.authorizes(epoch: lease.epoch, peer: lease.destination, now: .nan))
        XCTAssertTrue(state.expire(now: .infinity))
    }
    func testHeartbeatRenewsOnlyCurrentEpoch() throws {
        let lease = lease()
        var state = WindowPresentationState()
        let duration = SeamlessWindowLimits.leaseDuration
        try state.offer(lease, now: 0); try state.accept(lease, now: 1)
        XCTAssertThrowsError(try state.renew(epoch: UUID(), now: 2))
        try state.renew(epoch: lease.epoch, now: 9)
        XCTAssertFalse(state.expire(now: 9 + duration - 1))
        XCTAssertTrue(state.expire(now: 9 + duration))
    }
    func testDecodeRequiresIDRAfterGapAndRejectsReplays() throws {
        let lease = lease()
        var state = WindowPresentationState()
        try state.offer(lease, now: 0); try state.accept(lease, now: 1)
        XCTAssertThrowsError(try state.receive(frame(lease, key: false)))
        try state.receive(frame(lease))
        XCTAssertThrowsError(try state.receive(frame(lease)))
        XCTAssertThrowsError(try state.receive(frame(lease, sequence: 2, key: false)))
        try state.receive(frame(lease, sequence: 3))
        try state.receive(frame(lease, sequence: 4, key: false))
        XCTAssertThrowsError(try state.receive(frame(self.lease(), sequence: 5)))
    }
    func testControlAndVideoRoundTrip() throws {
        let lease = lease()
        let descriptor = SeamlessWindowDescriptor(id: lease.windowID, title: "窗口", application: "Editor", width: 640, height: 480)
        let messages: [SeamlessWindowMessage] = [.offer(lease, descriptor), .accept(lease), .reject(lease.epoch),
            .release(lease.epoch), .heartbeat(lease.epoch), .input(lease.epoch, SeamlessInput(kind: .leftDown, x: 0.5, y: 0.75)),
            .keyframe(lease.epoch), .visibility(lease.epoch, false)]
        for message in messages { XCTAssertEqual(try SeamlessWindowCodec.decode(SeamlessWindowCodec.encode(message)), message) }
        XCTAssertEqual(try SeamlessWindowCodec.decodeFrame(SeamlessWindowCodec.encode(frame(lease))), frame(lease))
    }

    func testDropPlacementRoundTripsAndRejectsOutOfRangeCoordinates() throws {
        let lease = lease()
        var descriptor = SeamlessWindowDescriptor(id: lease.windowID, title: "Editor", application: "Editor", width: 640, height: 480)
        for position in [0.0, 0.5, 1.0] {
            descriptor.placement = SeamlessWindowPlacement(displayID: DisplayID(), edge: .left, position: position)
            let message = SeamlessWindowMessage.offer(lease, descriptor)
            XCTAssertEqual(try SeamlessWindowCodec.decode(SeamlessWindowCodec.encode(message)), message)
        }
        for position in [-0.1, 1.1, .nan, .infinity] {
            descriptor.placement = SeamlessWindowPlacement(displayID: DisplayID(), edge: .left, position: position)
            XCTAssertThrowsError(try SeamlessWindowCodec.encode(.offer(lease, descriptor)))
        }
    }

    func testWindowDropUsesTheLinkedDisplayAndKeepsPhysicalDisplaysLocal() throws {
        let local = DeviceID(), peer = DeviceID()
        let display = DisplayDescriptor(id: DisplayID(), deviceID: local, name: "Local",
            frame: DisplayRect(x: -800, y: -600, width: 800, height: 600), scaleFactor: 2, isMain: false)
        let target = DisplayDescriptor(id: DisplayID(), deviceID: peer, name: "Peer",
            frame: DisplayRect(x: 0, y: 0, width: 1920, height: 1080), scaleFactor: 1, isMain: true)
        var topology = DisplayTopology()
        topology.connect(DisplayEndpoint(displayID: display.id, edge: .right),
            to: DisplayEndpoint(displayID: target.id, edge: .top))
        var workspace = WorkspaceSnapshot(id: WorkspaceID(), name: "Drag", localDeviceID: local,
            devices: [DeviceDescriptor(id: local, name: "Local", displays: [display]),
                      DeviceDescriptor(id: peer, name: "Peer", displays: [target])], topology: topology)
        let point = CGPoint(x: -1, y: -450)
        let transition = try XCTUnwrap(EdgeRouter.windowDropTransition(at: point, workspace: workspace,
            local: local, eligiblePeers: [peer]))
        XCTAssertEqual(transition.targetDisplayID, target.id)
        XCTAssertEqual(transition.entryEdge, .top)
        XCTAssertEqual(transition.normalizedPosition, 0.25)
        XCTAssertNil(EdgeRouter.windowDropTransition(at: point, workspace: workspace, local: local, eligiblePeers: []))
        XCTAssertEqual(EdgeRouter.windowDropTransition(at: CGPoint(x: -8, y: -450), workspace: workspace,
            local: local, eligiblePeers: [peer]), transition)
        for x in [-20.0, 20.0, 1000.0] {
            XCTAssertNil(EdgeRouter.windowDropTransition(at: CGPoint(x: x, y: -450), workspace: workspace,
                local: local, eligiblePeers: [peer]))
        }

        workspace.devices[0].displays.append(DisplayDescriptor(id: DisplayID(), deviceID: local, name: "Physical neighbor",
            frame: DisplayRect(x: 0, y: -600, width: 800, height: 600), scaleFactor: 2, isMain: false))
        XCTAssertNil(EdgeRouter.windowDropTransition(at: point, workspace: workspace, local: local, eligiblePeers: [peer]))
    }
    func testInputAndAllocationBoundsRejectUntrustedValues() throws {
        for input in [SeamlessInput(kind: .move, x: .nan), SeamlessInput(kind: .move, y: 1.1),
                      SeamlessInput(kind: .keyDown, keyCode: 128), SeamlessInput(kind: .scroll, deltaY: .infinity),
                      SeamlessInput(kind: .keyDown, modifiers: UInt64.max)] {
            XCTAssertThrowsError(try input.validate())
        }
        XCTAssertThrowsError(try SeamlessWindowDescriptor.validateSize(width: Int.max, height: Int.max))
        XCTAssertThrowsError(try SeamlessWindowDescriptor.validateSize(width: 0, height: 480))
        XCTAssertThrowsError(try SeamlessWindowCodec.decode(Data(count: SeamlessWindowLimits.maximumControlBytes + 1)))
        XCTAssertThrowsError(try SeamlessWindowCodec.decodeFrame(Data(count: SeamlessWindowLimits.maximumFrameBytes + 16_385)))
    }
    func testInvalidAVCCAndFalseKeyframeClaimsAreRejected() {
        for bytes in [Data([0]), Data([0, 0, 0, 0]), Data([255, 255, 255, 255]), Data([0, 0, 0, 2, 0x41, 0])] {
            let frame = SeamlessVideoFrame(epoch: UUID(), sequence: 0, width: 640, height: 480,
                keyframe: true, sps: Data([0x67]), pps: Data([0x68]), bytes: bytes)
            XCTAssertThrowsError(try frame.validate())
        }
    }
}
