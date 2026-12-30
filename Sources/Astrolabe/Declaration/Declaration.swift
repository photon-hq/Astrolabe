struct Declaration {
    private(set) var items: [ResourceID: AnyResource] = [:]
    private(set) var conflicts: [ResourceID: AnyResource] = [:]

    init(_ resources: [AnyResource]) {
        for resource in resources {
            let id = resource.id
            guard conflicts[id] == nil else { continue }
            if let current = items[id], current != resource {
                freeze(resource)
            } else if resource.interval <= .zero || resource.timeout <= .zero || id.rawValue.isEmpty {
                freeze(resource)
            } else {
                items[id] = resource
            }
        }
    }

    mutating func freeze(_ resource: AnyResource) {
        conflicts[resource.id] = items.removeValue(forKey: resource.id) ?? resource
    }
}
