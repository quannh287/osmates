import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// A machine's snapshot pushed from one library and pulled into another, as the office's Mac and the home's would,
// through the real client and each library's fakes (ADR-0260).
@Suite(.timeLimit(.minutes(1))) struct SnapshotImagesTests {
    static let mebibyte: UInt64 = MachineImagesTests.mebibyte
    static let diskSize: UInt64 = MachineImagesTests.diskSize

    struct Mac {
        let store = FakeMachineStore()
        let files: FakeMachineImageFiles

        init() {
            files = FakeMachineImageFiles(store: store)
        }
    }

    let office = Mac()
    let home = Mac()
    let fake = FakeOCIRegistry()
    let registries = OCIRegistries(configuration: FakeOCIRegistry.configuration, backoff: .zero)
    let machine = MachineImagesTests.machine("office-pc", template: false)

    func images(on mac: Mac, edition: Entitlement = .beta) -> MachineImages {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: mac.store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            editions: Editions(
                source: FakeEditionSource(edition), build: EditionBuild(version: "1.0.0", channel: nil, released: nil)))
        return MachineImages(
            supervisor: supervisor, files: mac.files, registries: registries, chunkSize: Self.mebibyte)
    }

    // The home Mac's disk as the last pull left it: its first unit, a unit the office since emptied, its 5 GiB unit.
    static let before: [String: FakeMachineImageFiles.File] = [
        "disk.img": FakeMachineImageFiles.File(
            size: diskSize,
            ranges: [
                0: Data(repeating: 0x11, count: Int(mebibyte)), 2 * mebibyte: Data(repeating: 0x33, count: 4096),
                5 << 30: Data(repeating: 0x22, count: Int(mebibyte)),
            ]),
        "nvram.bin": FakeMachineImageFiles.File(size: 3 * mebibyte, ranges: [mebibyte: Data([1, 2, 3])]),
    ]

    // The office's snapshot: the same first unit, the third unit emptied, the 5 GiB unit and the variable store
    // changed.
    static let after: [String: FakeMachineImageFiles.File] = [
        "disk.img": FakeMachineImageFiles.File(
            size: diskSize,
            ranges: [
                0: Data(repeating: 0x11, count: Int(mebibyte)),
                5 << 30: Data(repeating: 0x44, count: Int(mebibyte)),
            ]),
        "nvram.bin": FakeMachineImageFiles.File(size: 3 * mebibyte, ranges: [mebibyte: Data([4, 5, 6])]),
    ]

    let snapshot: SnapshotRecord

    init() {
        snapshot = SnapshotRecord(
            name: "Signed in", createdAt: Date(timeIntervalSince1970: 1_800_000_000), includesMemory: false,
            hardware: machine.hardware)
    }

    func officeHasTheSnapshot(_ machine: MachineConfiguration? = nil) async throws {
        let machine = machine ?? self.machine
        try await office.store.update(machine)
        try await office.store.commitSnapshot(snapshot, screen: nil, of: machine.id)
        await office.files.setFiles(Self.after, ofSnapshot: snapshot.id)
    }

    func homeHasTheMachine() async throws {
        try await home.store.update(machine)
        await home.files.setFiles(Self.before, of: machine.id)
    }

    var reference: RegistryReference { fake.reference("acme/office-pc", tag: "1") }

    func push(edition: Entitlement = .beta) async throws -> ImagePushResult {
        try await images(on: office, edition: edition).pushSnapshot(
            SnapshotPushRequest(machine: machine.name, snapshot: snapshot.name, reference: reference), job: JobID()
        ) { _ in }
    }

    func pull(name: String? = nil, edition: Entitlement = .beta) async throws -> SnapshotPullResult {
        try await images(on: home, edition: edition).pullSnapshot(ImagePullRequest(reference: reference, name: name)) {
            _ in
        }
    }

    @Test func aSnapshotComesBackAsASnapshotOfTheSameMachineWithOnlyWhatDiffers() async throws {
        try await officeHasTheSnapshot()
        try await homeHasTheMachine()
        let pushed = try await push()
        #expect(pushed.snapshot == "Signed in" && pushed.template == "office-pc" && pushed.chunks == 3)

        let pulled = try await pull()
        #expect(pulled.digest == pushed.digest && pulled.machine.id == machine.id)
        #expect(pulled.downloadedChunks == 2, "the 5 GiB unit and the variable store; the first unit stays")
        #expect(await home.files.punches == 1, "the unit the office emptied")
        let record = try #require(pulled.snapshot)
        #expect(record.name == "Signed in" && record.createdAt == snapshot.createdAt && !record.includesMemory)
        #expect(record.origin == .pulled(reference: reference.description, digest: pushed.digest))
        #expect(await home.store.snapshotRecords[machine.id]?.map(\.id) == [record.id])
        #expect(await home.store.configurations[machine.id] == machine, "nothing of the machine changes")
        let received = try #require(await home.files.snapshots[record.id])
        for (path, file) in Self.after {
            for offset in [0, 2 * Self.mebibyte, 5 << 30] where offset < file.size {
                #expect(
                    received[path]?.bytes(at: offset, length: Self.mebibyte)
                        == file.bytes(at: offset, length: Self.mebibyte), "\(path) at \(offset)")
            }
        }
    }

    @Test func aSecondPullOfTheSameImageReceivesNothing() async throws {
        try await officeHasTheSnapshot()
        try await homeHasTheMachine()
        _ = try await push()
        let first = try await pull()
        let second = try await pull()
        #expect(second.downloadedChunks == 0 && second.snapshot?.id == first.snapshot?.id)
        #expect(await home.store.snapshotRecords[machine.id]?.count == 1)
    }

    @Test func aPullThatStoppedGoesOnFromItsStagedFiles() async throws {
        try await officeHasTheSnapshot()
        try await homeHasTheMachine()
        _ = try await push()
        await home.files.fillVolume(after: 1)
        await #expect(throws: ServiceError.self) { _ = try await pull() }
        #expect(await home.store.snapshotRecords[machine.id] == nil, "nothing joins before it's whole")

        await home.files.fillVolume(after: nil)
        #expect(try await pull().downloadedChunks == 1)
    }

    @Test func aLibraryWithoutTheMachineGetsItWithItsIdentity() async throws {
        try await officeHasTheSnapshot()
        _ = try await push()
        let pulled = try await pull()
        #expect(pulled.snapshot == nil && pulled.downloadedChunks == 3)
        let made = try #require(await home.store.configurations[machine.id])
        #expect(made.name == "office-pc" && !made.isTemplate && made.pulledFrom == nil)
        #expect(made.network?.macAddress == machine.network?.macAddress)
        #expect(await home.files.committed[machine.id] != nil)
    }

    @Test func aTemplateWithTheIdentifierRefusesThePull() async throws {
        try await officeHasTheSnapshot()
        _ = try await push()
        var template = machine
        template.templateSince = .now
        try await home.store.update(template)
        await #expect(
            throws: ServiceError.imageTransfer(
                .identifierInUse(reference: reference.description, machine: machine.name))
        ) { _ = try await pull() }
    }

    @Test func aTemplatesImageIsNotASnapshotsImage() async throws {
        let template = MachineImagesTests.machine("base")
        try await office.store.update(template)
        await office.files.setFiles(MachineImagesTests.contents, of: template.id)
        _ = try await images(on: office).push(ImagePushRequest(template: "base", reference: reference), job: JobID()) {
            _ in
        }
        await #expect(throws: ServiceError.imageTransfer(.notASnapshotImage(reference: reference.description))) {
            _ = try await pull()
        }
    }

    @Test func aMacOSMachinesSnapshotStaysOnItsMac() async throws {
        var mac = machine
        mac.operatingSystem = .macOS
        try await officeHasTheSnapshot(mac)
        await #expect(throws: ServiceError.snapshotNotPushed(machine: machine.name, system: .macOS)) {
            _ = try await push()
        }
        #expect(fake.requests.isEmpty)
    }

    @Test func pushingNeedsProAndPullingDoesNot() async throws {
        try await officeHasTheSnapshot()
        let free = Entitlement.free(.builtFromSource)
        await #expect(throws: ServiceError.editionRequired(.templatePush, free)) { _ = try await push(edition: free) }
        _ = try await push()
        _ = try await pull(edition: free)
        #expect(await home.store.configurations[machine.id] != nil)
    }
}
