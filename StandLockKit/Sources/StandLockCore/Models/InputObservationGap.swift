import Foundation

public struct InputObservationGap: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let start: Date
    public let end: Date?
    public let knownThrough: Date?

    public init(id: UUID = UUID(), start: Date, end: Date?, knownThrough: Date? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.knownThrough = knownThrough
    }
}
