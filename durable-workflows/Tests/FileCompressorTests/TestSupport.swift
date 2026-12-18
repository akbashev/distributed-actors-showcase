import DistributedCluster
import DurableWorkflows
import EventSourcing
import FileCompressor
import Foundation
import Synchronization
import VirtualActors

/// Journal store for tests: keeps events in memory, each with its tags at the next offset, and
/// rejects every repeated `(id, sequenceNumber)` write as `EventStore` requires. Mirrors the parent
/// package's test harness.
final class InMemoryEventStore: EventStore, Sendable {
  struct Conflict: Error {}

  /// An event as kept: its offset is its place in the journal, counting from 1.
  private struct Kept: Sendable {
    let id: String
    let sequenceNumber: Int64
    let tags: Set<EventTag>
    let data: Data
  }

  private let journal = Mutex<[Kept]>([])

  func persistEvent<Event: Codable & Sendable>(
    _ event: Event,
    id: String,
    sequenceNumber: Int64,
    tags: Set<EventTag>
  ) async throws {
    let data = try JSONEncoder().encode(event)
    try self.journal.withLock { journal in
      if journal.contains(where: { $0.id == id && $0.sequenceNumber == sequenceNumber }) {
        throw Conflict()
      }
      journal.append(Kept(id: id, sequenceNumber: sequenceNumber, tags: tags, data: data))
    }
  }

  func eventStream<Event: Codable & Sendable>(
    id: String,
    fromSequenceNumber: Int64
  ) async throws -> EventStream<Event> {
    try self.envelopes { kept, _ in kept.id == id && kept.sequenceNumber >= fromSequenceNumber }
  }

  func currentEventsByTag<Event: Codable & Sendable>(
    _ tag: EventTag,
    after offset: Offset
  ) async throws -> EventStream<Event> {
    try self.envelopes { kept, keptAt in kept.tags.contains(tag) && keptAt > offset }
  }

  /// The events kept so far that `included` takes, each at its offset, in sequence order for each
  /// entity.
  private func envelopes<Event: Codable & Sendable>(
    _ included: (Kept, Offset) -> Bool
  ) throws -> EventStream<Event> {
    let journal = self.journal.withLock { $0 }
    let envelopes = try journal.enumerated().compactMap { index, kept -> EventEnvelope<Event>? in
      let offset = Offset(Int64(index + 1))
      guard included(kept, offset) else { return nil }
      return EventEnvelope(
        persistenceID: kept.id,
        sequenceNumber: kept.sequenceNumber,
        offset: offset,
        event: try JSONDecoder().decode(Event.self, from: kept.data)
      )
    }
    .sorted { ($0.persistenceID, $0.sequenceNumber) < ($1.persistenceID, $1.sequenceNumber) }
    return AsyncThrowingStream { continuation in
      for envelope in envelopes {
        continuation.yield(envelope)
      }
      continuation.finish()
    }
  }
}

/// Boots a single-node cluster with the full plugin stack and a
/// `FileCompressorWorkflow` worker. The returned node and worker must stay
/// bound for the system's lifetime — nothing else retains them.
func makeCompressorWorkflowSystem(
  name: String,
  port: Int,
  store: InMemoryEventStore
) async throws -> (ClusterSystem, VirtualNode, DurableActivityDispatchWorker<FileCompressorWorkflow>) {
  let system = await ClusterSystem(name) {
    $0.bindPort = port
    // For singleton plugin to work we need to choose a leader by having 1 member
    $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
    $0.plugins.install(plugin: ClusterSingletonPlugin())
    let virtualActors = ClusterVirtualActorsPlugin.configuring(&$0, replicationFactor: 10)
    $0.plugins.install(plugin: virtualActors)
    $0.plugins.install(plugin: ClusterJournalPlugin { _ in store })
    $0.plugins.install(plugin: DurableWorkflowsPlugin())
  }
  let node = await VirtualNode(actorSystem: system)
  let worker = await DurableActivityDispatchWorker<FileCompressorWorkflow>(
    actorSystem: system,
    activities: FileCompressorActivities()
  )
  system.cluster.join(endpoint: system.cluster.endpoint)
  try await system.cluster.joined(within: .seconds(5))
  return (system, node, worker)
}

/// Polls until `condition` holds or the attempts run out.
func eventually(
  attempts: Int = 100,
  interval: Duration = .milliseconds(50),
  _ condition: () async throws -> Bool
) async throws {
  for _ in 0..<attempts {
    if try await condition() { return }
    try await Task.sleep(for: interval)
  }
  struct Timeout: Error {}
  throw Timeout()
}

/// Where `FileCompressorActivities` stores downloads and the archive for a
/// given workflow ID.
func compressorStorageDir(workflowID: WorkflowID) throws -> URL {
  try FileCompressorActivities.applicationSupportDir()
    .appendingPathComponent("durable-workflows-demo/compressor/\(workflowID.rawValue)")
}
