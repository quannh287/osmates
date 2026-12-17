import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// A template's files as a push reads them, and a pull's folder until it joins the library (ADR-0186); a snapshot's
// files, and a snapshot pull staged in its machine's bundle (ADR-0260).
@Suite(.timeLimit(.minutes(1))) final class FileMachineImageFilesTests {
    static let mebibyte: UInt64 = 1 << 20
    let root: URL
    let library: URL
    let store: FileMachineStore
    let files: FileMachineImageFiles

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-image-files-\(UUID().uuidString)", directoryHint: .isDirectory)
        library = root.appending(path: "Machines", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = FileMachineStore(library: library, sshConfiguration: root.appending(path: "SSH/config"))
        files = FileMachineImageFiles(store: store)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func configuration(_ name: String = "base") -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "me"),
            templateSince: Date(timeIntervalSince1970: 1_790_000_000))
    }

    static func write(_ data: Data, to url: URL, at offset: UInt64) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: data)
    }

    // A template whose disk has data in its first unit, zeros written in its second and a hole after.
    func template() async throws -> MachineConfiguration {
        let machine = configuration()
        _ = try await store.stage(machine)
        try await store.commitStaged(machine.id)
        let bundle = store.bundle(for: machine.id)
        try Self.write(Data(repeating: 0x11, count: 4096), to: bundle.rootDisk, at: 0)
        try Self.write(Data(count: Int(Self.mebibyte)), to: bundle.rootDisk, at: Self.mebibyte)
        try Data([1, 2, 3]).write(to: bundle.variableStore)
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try Data("permanent".utf8).write(to: bundle.tpmState.appending(path: "tpm2-00.permall"))
        try FileManager.default.createDirectory(at: bundle.sshFolder, withIntermediateDirectories: true)
        try Data("private key".utf8).write(to: bundle.sshIdentity)
        return machine
    }

    @Test func aPushReadsClonesOfTheFilesAnImageCarries() async throws {
        let machine = try await template()
        let opened = try await files.open(machine.id, job: JobID())

        #expect(opened.files.map(\.path) == ["disk.img", "nvram.bin", "tpm/tpm2-00.permall"], "never its SSH key")
        #expect(opened.files.first?.size == 8 << 30)
        let first = try #require(try await opened.read("disk.img", at: 0, length: Self.mebibyte))
        #expect(first.prefix(4096) == Data(repeating: 0x11, count: 4096) && first.count == Int(Self.mebibyte))
        #expect(try await opened.read("disk.img", at: Self.mebibyte, length: Self.mebibyte) == nil, "zeros")
        #expect(try await opened.read("disk.img", at: 5 << 30, length: Self.mebibyte) == nil, "a hole")
        #expect(try await opened.read("nvram.bin", at: 0, length: 3) == Data([1, 2, 3]))

        let bundle = store.bundle(for: machine.id)
        let entries = try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)
        #expect(!entries.contains { $0.hasPrefix(".export-") }, "the clones are unlinked once open")
        // A write to the template after the open never reaches what the push reads.
        try Self.write(Data(repeating: 0x99, count: 4096), to: bundle.rootDisk, at: 0)
        #expect(try await opened.read("disk.img", at: 0, length: 4096) == Data(repeating: 0x11, count: 4096))
    }

    static let pulled = [
        MachineImageFile(path: "disk.img", size: 8 << 30), MachineImageFile(path: "tpm/tpm2-00.permall", size: 9),
    ]

    func chunk(_ data: Data, path: String = "disk.img", at offset: UInt64 = 0) -> MachineImageChunk {
        MachineImageChunk(path: path, offset: offset, length: UInt64(data.count), digest: OCIDigest.of(data))
    }

    @Test func aPullGoesOnFromWhatItWroteAndJoinsTheLibraryWhole() async throws {
        let digest = OCIDigest.of(Data("manifest".utf8))
        let data = Data(repeating: 0x42, count: Int(Self.mebibyte))
        var pull = try await files.beginPull(digest, files: Self.pulled)
        #expect(pull.written.isEmpty)
        try await files.write(data, as: chunk(data, at: 2 << 30), in: pull)

        pull = try await files.beginPull(digest, files: Self.pulled)
        #expect(pull.written == [chunk(data, at: 2 << 30)])
        #expect(try await files.holds(chunk(data, at: 2 << 30), in: pull))
        #expect(try await !files.holds(chunk(data, at: 0), in: pull))

        let permall = Data("permanent".utf8)
        try await files.write(permall, as: chunk(permall, path: "tpm/tpm2-00.permall"), in: pull)
        let template = configuration("copy")
        try await files.commit(pull, as: template)

        let machines = try await store.machines()
        #expect(machines.map(\.name) == ["copy"])
        let bundle = store.bundle(for: template.id)
        let disk = try FileHandle(forReadingFrom: bundle.rootDisk)
        defer { try? disk.close() }
        #expect(try disk.seekToEnd() == 8 << 30)
        try disk.seek(toOffset: 2 << 30)
        #expect(try disk.read(upToCount: data.count) == data)
        #expect(try Data(contentsOf: bundle.tpmState.appending(path: "tpm2-00.permall")) == permall)
        let entries = try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)
        #expect(!entries.contains("files.json") && !entries.contains("chunks.jsonl"))
        var status = stat()
        #expect(stat(bundle.rootDisk.path, &status) == 0 && UInt64(status.st_blocks) * 512 < 64 << 20, "sparse")
    }

    @Test func anotherImagesPullSendsTheEarlierToTheTrash() async throws {
        let first = OCIDigest.of(Data("first".utf8))
        let data = Data(repeating: 0x42, count: 4096)
        let pull = try await files.beginPull(first, files: Self.pulled)
        try await files.write(data, as: chunk(data), in: pull)

        _ = try await files.beginPull(OCIDigest.of(Data("second".utf8)), files: Self.pulled)
        let pulls = try FileManager.default.contentsOfDirectory(atPath: library.appending(path: ".pulls").path)
        #expect(pulls == [OCIDigest.of(Data("second".utf8)).hex])
        #expect(try await files.beginPull(first, files: Self.pulled).written.isEmpty)
    }

    @Test func otherFilesStartThePullAgain() async throws {
        let digest = OCIDigest.of(Data("manifest".utf8))
        let data = Data(repeating: 0x42, count: 4096)
        let pull = try await files.beginPull(digest, files: Self.pulled)
        try await files.write(data, as: chunk(data), in: pull)
        let other = [MachineImageFile(path: "disk.img", size: 4 << 30)]
        #expect(try await files.beginPull(digest, files: other).written.isEmpty)
    }

    // A snapshot whose folder holds a disk, a variable store, memory and a screen, but no firmware of its own.
    func snapshot(of machine: MachineConfiguration) throws -> SnapshotFiles {
        let bundle = store.bundle(for: machine.id)
        let folder = bundle.snapshot(UUID())
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundle.rootDisk, to: folder.rootDisk)
        try Data([4, 5, 6]).write(to: folder.variableStore)
        try Data("memory".utf8).write(to: folder.savedState.memory)
        try Data("png".utf8).write(to: folder.screen)
        try Data("{}".utf8).write(to: folder.manifest)
        try Data("bundle firmware".utf8).write(to: bundle.firmwareCode)
        return folder
    }

    @Test func aSnapshotPushReadsItsFilesAndTheBundlesFirmwareNeverItsMemory() async throws {
        let machine = try await template()
        let folder = try snapshot(of: machine)
        let id = try #require(UUID(uuidString: folder.url.lastPathComponent))
        let opened = try await files.openSnapshot(id, of: machine.id, job: JobID())

        #expect(opened.files.map(\.path) == ["disk.img", "nvram.bin", "firmware.fd"])
        #expect(try await opened.read("nvram.bin", at: 0, length: 3) == Data([4, 5, 6]))
        #expect(try await opened.read("firmware.fd", at: 0, length: 15) == Data("bundle firmware".utf8))
    }

    @Test func aSnapshotPullStagesClonesOfTheMachinesFilesAndPunchesWhatTheImageLacks() async throws {
        let machine = try await template()
        let bundle = store.bundle(for: machine.id)
        try Self.write(Data(repeating: 0x55, count: Int(Self.mebibyte)), to: bundle.rootDisk, at: 2 << 30)
        let digest = OCIDigest.of(Data("manifest".utf8))
        let image = [MachineImageFile(path: "disk.img", size: 4 << 30), MachineImageFile(path: "clock", size: 8)]
        let snapshot = UUID()
        let pull = try await files.beginSnapshotPull(digest, files: image, as: snapshot, into: machine.id)

        let kept = Data(repeating: 0x11, count: 4096) + Data(count: Int(Self.mebibyte) - 4096)
        #expect(try await files.holds(chunk(kept), in: pull), "the machine's first unit, cloned")
        try await files.punch("disk.img", at: 2 << 30, length: Self.mebibyte, in: pull)
        #expect(try await !files.holds(chunk(Data(repeating: 0x55, count: Int(Self.mebibyte)), at: 2 << 30), in: pull))
        #expect(try await files.holds(chunk(Data(count: Int(Self.mebibyte)), at: 2 << 30), in: pull))
        let time = Data("12345678".utf8)
        try await files.write(time, as: chunk(time, path: "clock"), in: pull)

        // A second pull of the same manifest finds what the first left.
        let again = try await files.beginSnapshotPull(digest, files: image, as: snapshot, into: machine.id)
        #expect(try await files.holds(chunk(time, path: "clock"), in: again))
        try await files.finishSnapshotPull(again)

        let staged = bundle.stagedSnapshot(snapshot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staged.url.path).sorted() == ["clock", "disk.img"])
        #expect(try FileManager.default.attributesOfItem(atPath: staged.rootDisk.path)[.size] as? UInt64 == 4 << 30)
        let disk = try FileHandle(forReadingFrom: bundle.rootDisk)
        defer { try? disk.close() }
        try disk.seek(toOffset: 2 << 30)
        #expect(try disk.read(upToCount: 4) == Data(repeating: 0x55, count: 4), "the machine's own disk stays")
    }

    @Test func anotherSnapshotPullOfTheMachineSendsTheEarlierToTheTrash() async throws {
        let machine = try await template()
        let image = [MachineImageFile(path: "disk.img", size: 8 << 30)]
        _ = try await files.beginSnapshotPull(
            OCIDigest.of(Data("first".utf8)), files: image, as: UUID(), into: machine.id)
        let second = UUID()
        _ = try await files.beginSnapshotPull(OCIDigest.of(Data("second".utf8)), files: image, as: second, into: machine.id)
        let snapshots = store.bundle(for: machine.id).snapshots
        #expect(try FileManager.default.contentsOfDirectory(atPath: snapshots.path) == [".\(second.uuidString).creating"])
    }
}
