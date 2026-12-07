import Foundation

/// 与 profiles.json 中的环境一起提交。删除记录时保留 next，已发放的编号不会再次使用。
public struct ProfileNumbers: Codable, Equatable, Sendable {
    private var byID: [String: Int] = [:]
    public private(set) var next = 0

    public init() {}

    init(existing: [Profile]) throws {
        let ordered = existing.enumerated().sorted { lhs, rhs in
            if lhs.element.createdAt == rhs.element.createdAt { return lhs.offset < rhs.offset }
            return lhs.element.createdAt < rhs.element.createdAt
        }
        try assign(to: ordered.map(\.element))
    }

    public subscript(id: UUID) -> Int? { byID[id.uuidString] }

    mutating func assign(to profiles: [Profile]) throws {
        var assigned: [String: Int] = [:]
        for profile in profiles {
            let id = profile.id.uuidString
            if let number = byID[id] {
                assigned[id] = number
            } else {
                guard next < Int.max else { throw CocoaError(.fileWriteOutOfSpace) }
                assigned[id] = next
                next += 1
            }
        }
        byID = assigned
    }

    func matches(_ profiles: [Profile]) -> Bool {
        next >= 0 && byID.count == profiles.count && Set(byID.values).count == byID.count
            && byID.values.allSatisfy { $0 >= 0 && $0 < next }
            && Set(profiles.map { $0.id.uuidString }) == Set(byID.keys)
    }
}
