import Foundation

public enum ProgressOrder {
    public static func compareEventsDesc(_ a: LightEvent, _ b: LightEvent) -> Bool {
        let ta = ISO8601Date.parse(a.timestamp)?.timeIntervalSince1970
        let tb = ISO8601Date.parse(b.timestamp)?.timeIntervalSince1970
        switch (ta, tb) {
        case let (va?, vb?):
            return va > vb
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return false
        }
    }

    public static func stableSortDesc(_ events: [LightEvent]) -> [LightEvent] {
        events.enumerated().sorted { lhs, rhs in
            let ta = ISO8601Date.parse(lhs.element.timestamp)?.timeIntervalSince1970
            let tb = ISO8601Date.parse(rhs.element.timestamp)?.timeIntervalSince1970
            switch (ta, tb) {
            case let (va?, vb?):
                if va != vb { return va > vb }
                return lhs.offset < rhs.offset
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    public static func selectVisibleProgressEvents(
        recent: [LightEvent],
        unread: [LightEvent] = [],
        inspected: LightEvent? = nil
    ) -> [LightEvent] {
        let ordered = stableSortDesc(recent.filter { $0.type != .approvalRequest })
        let latestStart = ordered.firstIndex { $0.type == .userPrompt }
        let latest = latestStart.map { Array(ordered.prefix($0 + 1)) } ?? ordered

        let ids = Set(latest.compactMap(\.approvalId))
        var pinned = unread.filter { event in
            guard let id = event.approvalId else { return true }
            return !ids.contains(id)
        }
        if let inspected {
            let inLatest = inspected.approvalId.map { ids.contains($0) } ?? false
            let inPinned = pinned.contains { $0.approvalId == inspected.approvalId && $0.approvalId != nil }
            if !inLatest && !inPinned {
                pinned.append(inspected)
            }
        }
        return stableSortDesc(latest + pinned)
    }
}
