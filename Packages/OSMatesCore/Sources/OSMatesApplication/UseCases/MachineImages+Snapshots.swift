import Foundation
import OSMatesDomain

// A snapshot through an OCI registry: a push sends its files as a template's go, with the machine's identity and the
// snapshot's record in the config; a pull makes it a snapshot of the library's machine with that identifier, receiving
// only the ranges its staged files lack, or makes the machine when the library has none (ADR-0260).
extension MachineImages {
    public func pushSnapshot(_ request: SnapshotPushRequest, job: JobID, progress: @escaping FileTransfers.Progress)
        async throws -> ImagePushResult
    {
        try await supervisor.editions.require(.templatePush, .add)
        let files = files
        let (machine, snapshot, opened) = try await supervisor.openSnapshot(
            named: request.snapshot, of: request.machine
        ) { machine, snapshot in
            try await files.openSnapshot(snapshot.id, of: machine.id, job: job)
        }
        let firmwareInSnapshot = opened.files.contains { $0.path == "firmware.fd" } && snapshot.firmware != nil
        let identity = ImageIdentity(id: machine.id, macAddress: machine.network?.macAddress)
        // The snapshot's own date, so that pushing it again gives the same manifest.
        var result = try await send(
            opened, of: machine.name, to: request.reference, credential: request.credential, publisher: nil,
            created: snapshot.createdAt, progress: progress
        ) {
            MachineImageConfig(
                machine: machine.forImage(of: snapshot, firmwareInSnapshot: firmwareInSnapshot), files: $0,
                chunkSize: $1, identity: identity, snapshot: PushedSnapshot(snapshot))
        }
        result.snapshot = snapshot.name
        return result
    }

    public func pullSnapshot(_ request: ImagePullRequest, progress: @escaping FileTransfers.Progress)
        async throws -> SnapshotPullResult
    {
        let clock = ContinuousClock()
        let started = clock.now
        let fetched = try await fetch(request, progress: progress)
        guard let identity = fetched.layout.config.identity, let pushed = fetched.layout.config.snapshot else {
            throw ServiceError.imageTransfer(.notASnapshotImage(reference: fetched.shown))
        }
        let library = supervisor.library
        let image = fetched.layout.config.machine
        let received: (machine: MachineConfiguration, snapshot: SnapshotRecord?, chunks: Int, bytes: UInt64)
        if try await supervisor.holderOfPulled(identity.id, named: image.name, reference: fetched.shown) != nil {
            let snapshot = pushed.pulled(into: identity.id, reference: fetched.shown, digest: fetched.digest)
            let (machine, chunks, bytes) = try await receive(fetched, as: snapshot, of: identity.id, progress: progress)
            received = (machine, snapshot, chunks, bytes)
        } else {
            defer { Task { await library.releaseIdentifier(identity.id) } }
            // Held until the image is in, so that no machine takes either name meanwhile (ADR-0235).
            let names = try await library.reserveNames(request.name ?? image.name, system: image.operatingSystem)
            do {
                let machine = image.pulledMachine(named: names, identity: identity, at: now())
                try await checked(machine)
                let result = try await receive(
                    fetched.layout, as: machine, digest: fetched.digest, reference: fetched.shown,
                    from: fetched.registry, progress: progress)
                await library.releaseNames(names)
                received = (machine, nil, result.chunks, result.bytes)
            } catch {
                await library.releaseNames(names)
                throw error
            }
        }
        return SnapshotPullResult(
            machine: MachineDetails(received.machine), snapshot: received.snapshot, reference: fetched.shown,
            digest: fetched.digest.description, chunks: fetched.layout.chunks.count,
            downloadedChunks: received.chunks, downloadedBytes: received.bytes,
            elapsed: Milliseconds(clock.now - started))
    }

    // Staged from the machine's current files, each range hashed on the Mac first: one whose digest is the image's
    // stays, one the image has no layer for is punched, and only the rest comes. A second pull of the same manifest
    // finds the snapshot and receives nothing.
    private func receive(
        _ fetched: Fetched, as snapshot: SnapshotRecord, of id: VirtualMachineID,
        progress: @escaping FileTransfers.Progress
    ) async throws -> (machine: MachineConfiguration, chunks: Int, bytes: UInt64) {
        let layout = fetched.layout
        let files = files
        let (machine, pull) = try await supervisor.stagePulledSnapshot(of: id) {
            machine -> StagedSnapshotPull? in
            if try await self.supervisor.library.snapshots(of: machine).contains(where: { $0.id == snapshot.id }) {
                return nil
            }
            return try await files.beginSnapshotPull(
                fetched.digest, files: layout.config.files, as: snapshot.id, into: machine.id)
        }
        guard let pull else { return (machine, 0, 0) }
        let layers = Dictionary(layout.chunks.map { ("\($0.path)@\($0.offset)", $0) }) { first, _ in first }
        let total = layout.config.files.reduce(UInt64(0)) { $0 + $1.size }
        var compared: UInt64 = 0
        var missing: [MachineImageChunk] = []
        await progress(JobProgress(fraction: 0, message: SnapshotPullResult.comparing(0, of: total)))
        for file in layout.config.files {
            for range in MachineImageFormat.ranges(ofSize: file.size, chunkSize: layout.config.chunkSize) {
                try Task.checkCancellation()
                if let chunk = layers["\(file.path)@\(range.offset)"] {
                    if try await !files.holds(chunk, in: pull) {
                        missing.append(chunk)
                    }
                } else {
                    try await files.punch(file.path, at: range.offset, length: range.length, in: pull)
                }
                compared += range.length
                await progress(
                    JobProgress(
                        fraction: total == 0 ? 1 : Double(compared) / Double(total),
                        message: SnapshotPullResult.comparing(compared, of: total)))
            }
        }
        let needed = missing.reduce(UInt64(0)) { $0 + $1.length }
        try await supervisor.library.checkRoom(.snapshot, for: machine, needing: needed)
        var done: UInt64 = 0
        await progress(JobProgress(fraction: 0, message: ImagePullResult.progress(0, of: needed)))
        for chunk in missing {
            try Task.checkCancellation()
            let data = try await fetched.registry.blob(chunk.digest, size: chunk.length)
            guard OCIDigest.of(data) == chunk.digest else {
                throw ServiceError.imageTransfer(
                    .digestMismatch(reference: fetched.shown, digest: chunk.digest.description))
            }
            do {
                try await files.write(data, as: chunk, in: pull)
            } catch let filled as VolumeFilled {
                throw ServiceError.volumeFilled(volume: filled.volume, purpose: .snapshot, creation: nil, file: nil)
            }
            done += chunk.length
            await progress(
                JobProgress(
                    fraction: needed == 0 ? 1 : Double(done) / Double(needed),
                    message: ImagePullResult.progress(done, of: needed)))
        }
        try await files.finishSnapshotPull(pull)
        let joined = try await supervisor.joinPulledSnapshot(snapshot, of: id)
        return (joined, missing.count, needed)
    }
}

extension VirtualMachineSupervisor {
    // In the machine's settings turn, as an export opens its disk: a committed snapshot nothing writes, which a delete
    // meanwhile takes nothing from once it is opened (ADR-0147 point 8).
    func openSnapshot<Opened: Sendable>(
        named snapshotName: String, of name: String,
        _ open: @Sendable (MachineConfiguration, SnapshotRecord) async throws -> Opened
    ) async throws -> (machine: MachineConfiguration, snapshot: SnapshotRecord, opened: Opened) {
        let found = try await library.machine(named: name)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        let machine = try await library.machine(named: name)
        guard !machine.isTemplate else { throw ServiceError.machineIsTemplate(machine.name) }
        // Apple ties a macOS machine's iCloud identity to the Mac it runs on (ADR-0132).
        guard machine.operatingSystem != .macOS else {
            throw ServiceError.snapshotNotPushed(machine: machine.name, system: machine.operatingSystem)
        }
        try await refuseHeldElsewhere(machine)
        let snapshot = try await library.snapshot(named: snapshotName, of: machine)
        return (machine, snapshot, try await open(machine, snapshot))
    }

    // The library machine with a pulled image's identifier; nil reserves the identifier for the machine the pull makes,
    // which `releaseIdentifier` ends. A template, a creation, a machine being deleted or on a volume not attached, or
    // another pull or import, has it: refused.
    func holderOfPulled(_ id: VirtualMachineID, named name: String, reference: String) async throws
        -> MachineConfiguration?
    {
        if deleting.contains(id), let machine = await library.machine(id: id) {
            throw ServiceError.imageTransfer(.identifierInUse(reference: reference, machine: machine.name))
        }
        return try await library.holderOfPulled(id, named: name, reference: reference)
    }

    // The machine may run: the clones are only where the comparison starts, and each range is hashed after.
    func stagePulledSnapshot<Staged: Sendable>(
        of id: VirtualMachineID, _ stage: @Sendable (MachineConfiguration) async throws -> Staged
    ) async throws -> (machine: MachineConfiguration, staged: Staged) {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        try refuseWhileBusy(machine.id, name: machine.name)
        return (machine, try await stage(machine))
    }

    // In the machine's manifests turn, as an edit of its snapshots is; Keep counts pulled snapshots as their own kind.
    func joinPulledSnapshot(_ snapshot: SnapshotRecord, of id: VirtualMachineID) async throws -> MachineConfiguration {
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        do {
            let turn = Turn(machine: id, kind: .manifests)
            await waitForTurn(turn)
            defer { endTurn(turn) }
            try await library.commitSnapshot(snapshot, of: machine)
        }
        append(.snapshotsChanged, for: machine.id, name: machine.name)
        await prune(machine, kinds: [.pulled])
        return machine
    }
}

extension MachineLibrary {
    func holderOfPulled(_ id: VirtualMachineID, named name: String, reference: String) async throws
        -> MachineConfiguration?
    {
        func refused(_ holder: String) -> ServiceError {
            .imageTransfer(.identifierInUse(reference: reference, machine: holder))
        }
        if let machine = try await machines().first(where: { $0.id == id }) {
            guard !machine.isTemplate else { throw refused(machine.name) }
            return machine
        }
        if let creation = try await creations().first(where: { $0.id == id }) { throw refused(creation.request.name) }
        if let offline = await offlineMachines().first(where: { $0.configuration.id == id }) {
            throw refused(offline.configuration.name)
        }
        // After the awaits, so that two pulls of one machine's image never both make it (ADR-0117).
        if let other = reservedIdentifiers[id] { throw refused(other) }
        reservedIdentifiers[id] = name
        return nil
    }

    func releaseIdentifier(_ id: VirtualMachineID) {
        reservedIdentifiers[id] = nil
    }
}
