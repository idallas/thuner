/// Where each source's scrobbles go: a set of service ids ("lastfm", or a ListenBrainz-style service's UUID), by
/// the source's name as `SourceSwitches` has it. A source without a choice goes to every service. Whether a
/// source scrobbles at all stays with `SourceSwitches` (the Scrobble button, Settings' switches); this only
/// says where.
///
/// AirPlay senders follow the AirPlay group's choice until given their own, and choosing for the group resets
/// them, as with the switches.
public struct SourceRoutes: Equatable, Sendable {
    /// Source → the services it goes to. Absent: every service.
    public var routes: [String: Set<String>]

    public init(routes: [String: Set<String>] = [:]) {
        self.routes = routes
    }

    /// The services a source goes to, or nil for every service.
    public func services(for source: String) -> Set<String>? {
        if let own = routes[source] { return own }
        if let group = SourceSwitches.group(of: source) { return routes[group] }
        return nil
    }

    /// Whether a sender has its own choice rather than following its group.
    public func overrides(_ source: String) -> Bool {
        SourceSwitches.group(of: source) != nil && routes[source] != nil
    }

    /// Sets where a source goes; nil sends it everywhere (or back to following its group).
    public mutating func set(_ source: String, to services: Set<String>?) {
        if SourceSwitches.isGroup(source) {
            routes = routes.filter { SourceSwitches.group(of: $0.key) != source }
        }
        routes[source] = services
        // A sender choosing what its group already gives it just follows the group.
        if let group = SourceSwitches.group(of: source), let services, routes[group] ?? nil == services {
            routes[source] = nil
        }
    }

    /// Of these services (by id, in order), the ones a source goes to.
    public func filter<S>(_ services: [S], for source: String?, id: (S) -> String) -> [S] {
        guard let source, let chosen = self.services(for: source) else { return services }
        return services.filter { chosen.contains(id($0)) }
    }

    /// Stored in UserDefaults as source → [service id].
    public var plist: [String: [String]] { routes.mapValues { $0.sorted() } }

    public init(plist: [String: [String]]) {
        routes = plist.mapValues(Set.init)
    }
}
