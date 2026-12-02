import Foundation
import UniSpaceDomain

struct DisplayLayoutHistory {
    private struct Configuration: Codable, Equatable {
        let workspaceID: WorkspaceID
        let displaysByDevice: [DeviceID: Set<DisplayID>]
        var displayIDs: Set<DisplayID> { Set(displaysByDevice.values.joined()) }

        init(_ workspace: WorkspaceSnapshot) {
            workspaceID = workspace.id
            displaysByDevice = workspace.devices.reduce(into: [:]) { result, device in
                result[device.id] = Set(device.displays.map(\.id))
            }
        }
    }

    private struct Layout: Codable, Equatable {
        let configuration: Configuration
        let topology: DisplayTopology
        let positions: [DisplayID: CGPoint]
    }

    private let defaults: UserDefaults
    private let key = "UniSpace.DisplayLayoutHistory"
    private var layouts: [Layout]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Layout].self, from: $0) }
        layouts = Array((stored ?? []).prefix(10))
    }

    func positions(for workspace: WorkspaceSnapshot) -> [DisplayID: CGPoint] {
        let configuration = Configuration(workspace)
        return layouts.first { $0.configuration == configuration }?.positions ?? [:]
    }

    func applying(to snapshot: WorkspaceSnapshot, replacing previous: WorkspaceSnapshot?,
                  received incoming: WorkspaceSnapshot? = nil) -> WorkspaceSnapshot {
        let configuration = Configuration(snapshot)
        let switched = previous.map(Configuration.init) != configuration
        let saved = switched ? layouts.first { $0.configuration == configuration } : nil
        var result = snapshot
        if incoming != nil, let previous { result.topology = previous.topology }
        if let saved {
            result.topology = saved.topology
        } else if switched, let previous, result.topology.editedAt == previous.topology.editedAt {
            result.topology.editedAt = nil
        }

        // A peer can still have the previous display set, even after reconnecting.
        if let incoming, Configuration(incoming) == configuration {
            let localEdit = result.topology.editedAt
            let remoteEdit = incoming.topology.editedAt
            if (remoteEdit ?? .distantPast) > (localEdit ?? .distantPast) ||
                (remoteEdit == nil && localEdit == nil && saved == nil) {
                result.topology = incoming.topology
            }
        }

        let displays = configuration.displayIDs
        result.topology.links.removeAll {
            !displays.contains($0.source.displayID) || !displays.contains($0.destination.displayID)
        }
        return result
    }

    mutating func remember(_ workspace: WorkspaceSnapshot, positions: [DisplayID: CGPoint]? = nil) {
        let configuration = Configuration(workspace)
        let existing = layouts.first { $0.configuration == configuration }
        let sharedPositions = layouts.first?.configuration.workspaceID == workspace.id
            ? layouts.first?.positions : nil
        let displays = configuration.displayIDs
        let layout = Layout(configuration: configuration, topology: workspace.topology,
                            positions: (positions ?? existing?.positions ?? sharedPositions ?? [:])
                                .filter { displays.contains($0.key) })
        guard layouts.first != layout else { return }
        layouts.removeAll { $0.configuration == configuration }
        layouts.insert(layout, at: 0)
        layouts = Array(layouts.prefix(10))
        if let data = try? JSONEncoder().encode(layouts) { defaults.set(data, forKey: key) }
    }
}
