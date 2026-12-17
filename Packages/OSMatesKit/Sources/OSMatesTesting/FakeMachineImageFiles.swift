import Foundation
import OSMatesApplication
import OSMatesDomain

// A library's templates' files and pulls in memory: a file is its size and the ranges that hold data, zeros elsewhere.
// A commit adds the template to the fake store (ADR-0186). A machine's snapshots' files and their staged pulls too: the
// store commits a finished pull's snapshot (ADR-0260).
public actor FakeMachineImageFiles: MachineImageFiles {
    public struct File: Sendable, Hashable {
        public var size: UInt64
        public var ranges: [UInt64: Data]

        public init(size: UInt64, ranges: [UInt64: Data] = [:]) {
            self.size = size
            self.ranges = ranges
        }

        // The bytes of `offset..<offset + length`, zeros where no range is.
        public func bytes(at offset: UInt64, length: UInt64) -> Data {
            var data = Data(count: Int(length))
            for (start, range) in ranges {
                let end = start + UInt64(range.count)
                let from = max(start, offset)
                let to = min(end, offset + length)
                guard from < to else { continue }
                data.replaceSubrange(
                    Int(from - offset)..<Int(to - offset),
                    with: range[range.startIndex + Int(from - start)..<range.startIndex + Int(to - start)])
            }
            return data
        }
    }

    private let store: FakeMachineStore
    public private(set) var templates: [VirtualMachineID: [String: File]] = [:]
    public private(set) var pulls: [OCIDigest: [String: File]] = [:]
    private var written: [OCIDigest: Set<MachineImageChunk>] = [:]
    public private(set) var committed: [VirtualMachineID: [String: File]] = [:]
    public private(set) var writes = 0
    // The write after this many fails as a full volume would.
    private var writesBeforeFull: Int?
    public private(set) var snapshots: [UUID: [String: File]] = [:]
    public private(set) var stagedPulls: [UUID: (digest: OCIDigest, files: [String: File])] = [:]
    public private(set) var punches = 0

    public init(store: FakeMachineStore) {
        self.store = store
    }

    public func setFiles(_ files: [String: File], of machine: VirtualMachineID) {
        templates[machine] = files
    }

    public func setFiles(_ files: [String: File], ofSnapshot snapshot: UUID) {
        snapshots[snapshot] = files
    }

    public func fillVolume(after writes: Int?) {
        writesBeforeFull = writes
    }

    // A range of a pull's file changed behind its record, as a crash before the write reached the disk leaves it.
    public func damage(_ chunk: MachineImageChunk, in digest: OCIDigest) {
        pulls[digest]?[chunk.path]?.ranges[chunk.offset] = Data(repeating: 0xA5, count: Int(chunk.length))
    }

    struct Opened: OpenedTemplateFiles {
        let contents: [String: File]
        let files: [MachineImageFile]

        func read(_ path: String, at offset: UInt64, length: UInt64) async throws -> Data? {
            guard let file = contents[path] else { throw FakeImageFilesError("\(path) is not opened") }
            let touched = file.ranges.contains { start, range in
                start < offset + length && offset < start + UInt64(range.count)
            }
            guard touched else { return nil }
            let data = file.bytes(at: offset, length: length)
            return data.contains { $0 != 0 } ? data : nil
        }
    }

    public func open(_ machine: VirtualMachineID, job: JobID) async throws -> any OpenedTemplateFiles {
        guard let contents = templates[machine] else { throw FakeImageFilesError("\(machine) has no files") }
        return Self.opened(contents)
    }

    private static func opened(_ contents: [String: File]) -> Opened {
        let files = contents.keys.sorted { lhs, rhs in
            lhs == "disk.img" || (rhs != "disk.img" && lhs < rhs)
        }.compactMap { path in contents[path].map { MachineImageFile(path: path, size: $0.size) } }
        return Opened(contents: contents, files: files)
    }

    public func openSnapshot(_ snapshot: UUID, of machine: VirtualMachineID, job: JobID) async throws
        -> any OpenedTemplateFiles
    {
        guard let contents = snapshots[snapshot] else { throw FakeImageFilesError("\(snapshot) has no files") }
        return Self.opened(contents)
    }

    // The machine's current files are `setFiles(_:of:)`'s.
    public func beginSnapshotPull(
        _ digest: OCIDigest, files: [MachineImageFile], as snapshot: UUID, into machine: VirtualMachineID
    ) async throws -> StagedSnapshotPull {
        for (other, pull) in stagedPulls where other != snapshot || pull.digest != digest {
            stagedPulls[other] = nil
        }
        let current = templates[machine] ?? [:]
        var staged = stagedPulls[snapshot]?.files ?? [:]
        for file in files where staged[file.path] == nil {
            var copy = current[file.path] ?? File(size: file.size)
            copy.size = file.size
            staged[file.path] = copy
        }
        stagedPulls[snapshot] = (digest, staged)
        return StagedSnapshotPull(machine: machine, snapshot: snapshot, digest: digest)
    }

    public func holds(_ chunk: MachineImageChunk, in pull: StagedSnapshotPull) async throws -> Bool {
        guard let file = stagedPulls[pull.snapshot]?.files[chunk.path] else { return false }
        return OCIDigest.of(file.bytes(at: chunk.offset, length: chunk.length)) == chunk.digest
    }

    public func punch(_ path: String, at offset: UInt64, length: UInt64, in pull: StagedSnapshotPull) async throws {
        guard var file = stagedPulls[pull.snapshot]?.files[path] else {
            throw FakeImageFilesError("\(path) is not in the pull")
        }
        // ponytail: drops ranges that start inside the hole, which the fixtures' range-aligned data always does.
        if file.ranges.keys.contains(where: { $0 >= offset && $0 < offset + length }) {
            punches += 1
        }
        file.ranges = file.ranges.filter { $0.key < offset || $0.key >= offset + length }
        stagedPulls[pull.snapshot]?.files[path] = file
    }

    public func write(_ data: Data, as chunk: MachineImageChunk, in pull: StagedSnapshotPull) async throws {
        if let writesBeforeFull, writes >= writesBeforeFull {
            throw VolumeFilled(volume: "Macintosh HD")
        }
        guard stagedPulls[pull.snapshot]?.files[chunk.path] != nil else {
            throw FakeImageFilesError("\(chunk.path) is not in the pull")
        }
        stagedPulls[pull.snapshot]?.files[chunk.path]?.ranges[chunk.offset] = data
        writes += 1
    }

    public func finishSnapshotPull(_ pull: StagedSnapshotPull) async throws {
        guard let staged = stagedPulls.removeValue(forKey: pull.snapshot) else {
            throw FakeImageFilesError("no pull of \(pull.snapshot)")
        }
        snapshots[pull.snapshot] = staged.files
    }

    public func beginPull(_ digest: OCIDigest, files: [MachineImageFile]) async throws -> PartialPull {
        for other in pulls.keys where other != digest {
            pulls[other] = nil
            written[other] = nil
        }
        let sizes = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.size) })
        if let kept = pulls[digest], kept.mapValues(\.size) == sizes {
            return PartialPull(digest: digest, written: written[digest] ?? [])
        }
        pulls[digest] = sizes.mapValues { File(size: $0) }
        written[digest] = []
        return PartialPull(digest: digest)
    }

    public func holds(_ chunk: MachineImageChunk, in pull: PartialPull) async throws -> Bool {
        guard let file = pulls[pull.digest]?[chunk.path] else { return false }
        return OCIDigest.of(file.bytes(at: chunk.offset, length: chunk.length)) == chunk.digest
    }

    public func write(_ data: Data, as chunk: MachineImageChunk, in pull: PartialPull) async throws {
        if let writesBeforeFull, writes >= writesBeforeFull {
            throw VolumeFilled(volume: "Macintosh HD")
        }
        guard pulls[pull.digest]?[chunk.path] != nil else {
            throw FakeImageFilesError("\(chunk.path) is not in the pull")
        }
        pulls[pull.digest]?[chunk.path]?.ranges[chunk.offset] = data
        written[pull.digest, default: []].insert(chunk)
        writes += 1
    }

    public func commit(_ pull: PartialPull, as template: MachineConfiguration) async throws {
        guard let files = pulls[pull.digest] else { throw FakeImageFilesError("no pull of \(pull.digest)") }
        try await store.update(template)
        committed[template.id] = files
        pulls[pull.digest] = nil
        written[pull.digest] = nil
    }
}

public struct FakeImageFilesError: Error, Hashable, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }
}
