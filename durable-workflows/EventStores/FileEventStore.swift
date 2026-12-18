import EventSourcing
import Foundation

/// A journal kept in one file, an event a line: a line's place in it is its event's offset,
/// counting from 1, and every line says whose event it is, its sequence number and its tags.
public actor FileEventStore: EventStore {
  private struct DuplicateEvent: Error {}

  /// An event as kept: whose it is, where in their events, its tags, and the event itself.
  private struct Kept: Codable {
    let id: String
    let sequenceNumber: Int64
    let tags: Set<EventTag>
    let event: Data
  }

  private let journal: URL
  private let encoder = JSONEncoder()
  private let decoder = JSONDecoder()

  public init(directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    self.journal = directory.appendingPathComponent("journal.jsonl")
  }

  public func persistEvent<Event: Codable & Sendable>(
    _ event: Event,
    id: String,
    sequenceNumber: Int64,
    tags: Set<EventTag>
  ) async throws {
    if try self.kept().contains(where: { $0.id == id && $0.sequenceNumber == sequenceNumber }) {
      throw DuplicateEvent()
    }
    var line = try encoder.encode(
      Kept(id: id, sequenceNumber: sequenceNumber, tags: tags, event: try encoder.encode(event))
    )
    line.append(UInt8(ascii: "\n"))
    // The first event starts the journal; each after it goes at its end.
    guard FileManager.default.fileExists(atPath: journal.path) else {
      try line.write(to: journal)
      return
    }
    let handle = try FileHandle(forWritingTo: journal)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: line)
  }

  public func eventStream<Event: Codable & Sendable>(
    id: String,
    fromSequenceNumber: Int64 = 1
  ) async throws -> EventStream<Event> {
    try self.envelopes { kept, _ in kept.id == id && kept.sequenceNumber >= fromSequenceNumber }
  }

  public func currentEventsByTag<Event: Codable & Sendable>(
    _ tag: EventTag,
    after offset: Offset
  ) async throws -> EventStream<Event> {
    try self.envelopes { kept, keptAt in kept.tags.contains(tag) && keptAt > offset }
  }

  /// The events kept that are `included`, in the journal's order, each at its offset.
  private func envelopes<Event: Codable & Sendable>(
    _ included: (Kept, Offset) -> Bool
  ) throws -> EventStream<Event> {
    let envelopes = try self.kept().enumerated().compactMap { index, kept -> EventEnvelope<Event>? in
      let offset = Offset(Int64(index + 1))
      guard included(kept, offset) else { return nil }
      return EventEnvelope(
        persistenceID: kept.id,
        sequenceNumber: kept.sequenceNumber,
        offset: offset,
        event: try decoder.decode(Event.self, from: kept.event)
      )
    }
    return AsyncThrowingStream { continuation in
      for envelope in envelopes {
        continuation.yield(envelope)
      }
      continuation.finish()
    }
  }

  /// Every event kept, in the journal's order: none before the first is.
  private func kept() throws -> [Kept] {
    guard let data = FileManager.default.contents(atPath: journal.path) else { return [] }
    return try data.split(separator: UInt8(ascii: "\n")).map { try decoder.decode(Kept.self, from: Data($0)) }
  }
}
