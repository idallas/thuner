import SwiftUI
import ThunerCore

/// A switch per source (Settings → Scrobbling → Scrobble from, and → Display → Notifications), AirPlay senders
/// indented under their group. For scrobbling, a button beside each switch says where that source's plays go.
struct SourceSwitchList: View {
    var rows: [SourceSwitches.Row]
    var switches: SourceSwitches
    var set: (String, Bool) -> Void
    /// Scrobbling only: where each source goes, the services to choose from, and how to change it.
    var routes: SourceRoutes? = nil
    var services: [(id: String, name: String)] = []
    var setRoute: ((String, Set<String>?) -> Void)? = nil

    var body: some View {
        ForEach(rows, id: \.name) { row in
            Toggle(isOn: Binding(get: { switches.allows(row.name) }, set: { set(row.name, $0) })) {
                HStack(spacing: 6) {
                    Text(row.name)
                    if row.isGroup {
                        Text("every sender").font(.caption).foregroundStyle(.secondary)
                    } else if let group = row.group {
                        Text(switches.overrides(row.name) || routes?.overrides(row.name) == true
                             ? "its own setting" : "follows \(group)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let routes, let setRoute, services.count > 1, switches.allows(row.name) {
                        DestinationPicker(row: row, routes: routes, services: services, setRoute: setRoute)
                    }
                }
            }
            .padding(.leading, row.group == nil ? 0 : 20)
        }
    }
}

/// Where one source's scrobbles go: a button saying so, opening a popover that stays open while services are
/// ticked (a menu closed after every click), with "Only" beside each service for the one-service case.
private struct DestinationPicker: View {
    var row: SourceSwitches.Row
    var routes: SourceRoutes
    var services: [(id: String, name: String)]
    var setRoute: (String, Set<String>?) -> Void
    @State private var shown = false

    private var all: Set<String> { Set(services.map(\.id)) }
    private var chosen: Set<String>? { routes.services(for: row.name) }
    private var effective: Set<String> { chosen ?? all }
    private var follows: Bool { chosen == nil || (row.group != nil && !routes.overrides(row.name)) }

    private var summary: String {
        if chosen == nil { return "Every service" }
        let names = services.filter { effective.contains($0.id) }.map(\.name)
        return names.isEmpty ? "No service" : names.joined(separator: ", ")
    }

    private func choose(_ next: Set<String>) {
        // Every service is the same as no choice, so a service added later is included too.
        setRoute(row.name, next == all && row.group == nil ? nil : next)
    }

    var body: some View {
        Button {
            shown.toggle()
        } label: {
            HStack(spacing: 2) {
                Text(summary)
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .font(.caption)
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help("Where scrobbles from \(row.name) go")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Scrobble \(row.name) to").font(.headline)
                Toggle(row.group.map { "As \($0)" } ?? "Every service", isOn: Binding(
                    get: { follows },
                    set: { on in if on { setRoute(row.name, nil) } }))
                    .disabled(follows)
                Divider()
                ForEach(services, id: \.id) { service in
                    HStack {
                        Toggle(service.name, isOn: Binding(
                            get: { effective.contains(service.id) },
                            set: { on in
                                var next = effective
                                if on { next.insert(service.id) } else { next.remove(service.id) }
                                choose(next)
                            }))
                            // Somewhere to go: switch the source off instead of unticking the last one.
                            .disabled(effective == [service.id])
                        Spacer(minLength: 16)
                        Button("Only") { choose([service.id]) }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(effective == [service.id])
                    }
                }
            }
            .toggleStyle(.checkbox)
            .padding(14)
            .frame(minWidth: 220)
        }
    }
}
