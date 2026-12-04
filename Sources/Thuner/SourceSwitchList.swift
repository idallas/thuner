import SwiftUI
import ThunerCore

/// A switch per source (Settings → Scrobbling → Scrobble from, and → Display → Notifications), AirPlay senders
/// indented under their group. For scrobbling, a menu beside each switch says where that source's plays go.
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
                        destinationMenu(row, routes: routes, setRoute: setRoute)
                    }
                }
            }
            .padding(.leading, row.group == nil ? 0 : 20)
        }
    }

    /// "Every service", or the services this source goes to; ticking one adds or removes it.
    private func destinationMenu(_ row: SourceSwitches.Row, routes: SourceRoutes,
                                 setRoute: @escaping (String, Set<String>?) -> Void) -> some View {
        let all = Set(services.map(\.id))
        let chosen = routes.services(for: row.name)
        let effective = chosen ?? all
        let names = services.filter { effective.contains($0.id) }.map(\.name)
        let summary = chosen == nil ? "Every service" : names.isEmpty ? "No service" : names.joined(separator: ", ")
        return Menu {
            Button {
                setRoute(row.name, nil)
            } label: {
                let label = row.group.map { "As \($0)" } ?? "Every service"
                if chosen == nil || (row.group != nil && !routes.overrides(row.name)) {
                    Label(label, systemImage: "checkmark")
                } else {
                    Text(label)
                }
            }
            Divider()
            ForEach(services, id: \.id) { service in
                Toggle(service.name, isOn: Binding(
                    get: { effective.contains(service.id) },
                    set: { on in
                        var next = effective
                        if on { next.insert(service.id) } else { next.remove(service.id) }
                        // Every service is the same as no choice, so a service added later is included too.
                        setRoute(row.name, next == all && row.group == nil ? nil : next)
                    }))
                    // Somewhere to go: switch the source off instead of unticking the last one.
                    .disabled(effective == [service.id])
            }
        } label: {
            Text(summary).font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Where scrobbles from \(row.name) go")
    }
}
