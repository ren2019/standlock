import Foundation

public struct WorkInterval: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let start: Date
    public let knownThrough: Date
    public let isOpen: Bool

    public init(id: UUID = UUID(), start: Date, knownThrough: Date, isOpen: Bool) {
        self.id = id
        self.start = start
        self.knownThrough = knownThrough
        self.isOpen = isOpen
    }
}
