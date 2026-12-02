import Foundation
import Testing
import UniSpaceDomain

struct DisplayLayoutHistoryTests {
    @Test
    func restoresLinksAndPositionsForReturningDisplaysAfterRestart() throws {
        let suite = "UniSpace.layout-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = DeviceID()
        let remote = DeviceID()
        let dock = display(for: local)
        let builtin = display(for: local)
        let receiver = display(for: remote)
        let workspaceID = WorkspaceID()
        var docked = workspace(workspaceID, local: dock, remote: receiver)
        let source = DisplayEndpoint(displayID: dock.id, edge: .bottom)
        let target = DisplayEndpoint(displayID: receiver.id, edge: .top)
        docked.topology.connect(source, to: target)
        docked.topology.editedAt = Date(timeIntervalSince1970: 10)
        let dockPosition = CGPoint(x: 0.35, y: 0.6)
        var undocked = workspace(workspaceID, local: builtin, remote: receiver)
        undocked.topology.connect(.init(displayID: builtin.id, edge: .left),
                                  to: .init(displayID: receiver.id, edge: .right))
        undocked.topology.editedAt = Date(timeIntervalSince1970: 20)

        var history = DisplayLayoutHistory(defaults: defaults)
        history.remember(docked, positions: [dock.id: dockPosition])
        history.remember(undocked)

        history = DisplayLayoutHistory(defaults: defaults)
        var reattached = undocked
        reattached.updateDevice(docked.devices[0])
        reattached.devices.reverse()
        let restored = history.applying(to: reattached, replacing: undocked, received: undocked)
        #expect(restored.topology.destination(from: dock.id, edge: .bottom) == target)
        #expect(history.positions(for: restored) == [dock.id: dockPosition])

        var olderReplica = docked
        olderReplica.topology.disconnect(source)
        olderReplica.topology.editedAt = Date(timeIntervalSince1970: 5)
        let afterReconnect = history.applying(to: olderReplica, replacing: restored, received: olderReplica)
        #expect(afterReconnect.topology.destination(from: dock.id, edge: .bottom) == target)

        olderReplica.topology.editedAt = Date(timeIntervalSince1970: 30)
        let afterPeerEdit = history.applying(to: olderReplica, replacing: restored, received: olderReplica)
        #expect(afterPeerEdit.topology.links.isEmpty)
    }

    @Test
    func retainsTenConfigurationsAndEvictsTheLeastRecentlyUsed() throws {
        let suite = "UniSpace.layout-tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspaceID = WorkspaceID()
        let local = DeviceID()
        let receiver = display(for: DeviceID())
        let monitors = (0..<11).map { _ in display(for: local) }
        let position = CGPoint(x: 0.25, y: 0.75)
        let configurations = monitors.map { workspace(workspaceID, local: $0, remote: receiver) }
        var history = DisplayLayoutHistory(defaults: defaults)
        for (configuration, monitor) in zip(configurations.prefix(10), monitors) {
            history.remember(configuration, positions: [monitor.id: position])
        }
        history.remember(history.applying(to: configurations[0], replacing: configurations[9]))
        history.remember(configurations[10], positions: [monitors[10].id: position])

        let reloaded = DisplayLayoutHistory(defaults: defaults)
        #expect(reloaded.positions(for: configurations[0]) == [monitors[0].id: position])
        #expect(reloaded.positions(for: configurations[1]).isEmpty)
        for index in 2...10 {
            #expect(reloaded.positions(for: configurations[index]) == [monitors[index].id: position])
        }
    }

    private func workspace(_ id: WorkspaceID, local: DisplayDescriptor,
                           remote: DisplayDescriptor) -> WorkspaceSnapshot {
        WorkspaceSnapshot(id: id, name: "Desk", localDeviceID: local.deviceID, devices: [
            DeviceDescriptor(id: local.deviceID, name: "Mac", displays: [local]),
            DeviceDescriptor(id: remote.deviceID, name: "Receiver", displays: [remote]),
        ])
    }

    private func display(for deviceID: DeviceID) -> DisplayDescriptor {
        DisplayDescriptor(id: DisplayID(), deviceID: deviceID, name: "Display",
                          frame: DisplayRect(x: 0, y: 0, width: 1920, height: 1080),
                          scaleFactor: 1, isMain: true)
    }
}
