import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP

struct SnapshotCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "snapshot",
        abstract: "Take, list, revert to, edit and delete snapshots of library machines.",
        subcommands: [
            Create.self, List.self, Revert.self, Delete.self, Edit.self, Automatic.self, Push.self, Pull.self,
        ]
    )

    struct Create: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Snapshot a machine's disk, and its memory with --memory.",
            discussion: """
                A running machine pauses for the snapshot and then keeps running: for a fraction of a second, longer \
                for a disk image in many pieces, which `vm info` reports and `vm compact` fixes, and about half a \
                second more per GiB of memory in use with --memory.
                """
        )

        @Argument(help: MachineArgument.help)
        var machine: String

        @Option(help: "A name for the snapshot. Default: the time.")
        var name: String?

        @Flag(
            help: """
                Also save the machine's memory, so that reverting resumes it where it was. It must be running or \
                suspended.
                """)
        var memory = false

        @Flag(help: Snapshots.forceHelp)
        var force = false

        @OptionGroup var output: OutputOptions<SnapshotRecord>

        func run() async throws {
            let snapshot = try await makeService().createSnapshot(
                of: machine, named: name, includingMemory: memory, force: force)
            if output.json {
                try output.printJSON(snapshot)
                return
            }
            print(
                "Took snapshot \"\(snapshot.name)\" of \(machine)\(snapshot.includesMemory ? " with its memory" : "")."
                    + (snapshot.caveat.map { " \($0)" } ?? ""))
        }
    }

    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List a machine's snapshots, oldest first.",
            discussion: """
                Each line gives the snapshot's identifier, its name, what it holds, when and why it was taken, its \
                disk's size, what its files take on the Mac, blocks they share with the machine's disk included, what \
                deleting it frees at least, whether it is kept from automatic deletion, and whether it keeps the screen.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @OptionGroup var output: OutputOptions<[SnapshotDetails]>

        func run() async throws {
            let snapshots = try await makeService().snapshots(of: machine, includingReclaimableBytes: true)
            if output.json {
                try output.printJSON(snapshots)
                return
            }
            for details in snapshots {
                print(VirtualMachineToolbox.describe(details) + (details.hasScreen ? "" : ", no screen"))
            }
        }
    }

    struct Revert: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Return a machine to a snapshot.",
            discussion: """
                The machine as it is now is saved first, unless its policy says not to (`snapshot auto`). Then a \
                running machine is turned off without its guest shutting down, one shutting down is waited for, and \
                a suspended one's saved memory is discarded. A snapshot with memory resumes the machine where it \
                was, with the processors, memory and display it had; one without boots it again if it was running. \
                A machine the revert turned off starts again with its run's window and network choice. \
                What the machine wrote since the snapshot is lost, with writes to its shares the guest still held.
                """
        )

        @Argument(help: MachineArgument.help)
        var machine: String

        @Argument(help: "The snapshot's name or identifier.")
        var snapshot: String

        func run() async throws {
            let service = makeService()
            let target = try? await service.snapshots(of: machine, includingReclaimableBytes: false).map(\.record)
                .find(snapshot)
            let result = try await service.revert(machine, to: snapshot)
            print("Reverted \(result.status.name) to \"\(snapshot)\"; it is \(result.status.state.rawValue).")
            // A save before a macOS update: Software Update still offers it (ADR-0133).
            if let afterRevert = target?.origin.macOSUpdate?.afterRevert {
                print(afterRevert)
            }
            if let saved = result.savedBefore {
                print("The machine as it was is snapshot \"\(saved.name)\" (\(saved.id)).")
                if let reason = result.notSavedBecause {
                    print(reason)
                }
            } else if let reason = result.notSavedBecause {
                print("Nothing was saved first: \(reason)")
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a snapshot.")

        @Argument(help: MachineArgument.help)
        var machine: String

        @Argument(help: "The snapshot's name or identifier.")
        var snapshot: String

        @Flag(help: Snapshots.forceHelp)
        var force = false

        func run() async throws {
            try await makeService().deleteSnapshot(snapshot, of: machine, force: force)
            print("Deleted snapshot \"\(snapshot)\" of \(machine).")
        }
    }

    struct Edit: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Rename a snapshot, or keep it from automatic deletion.",
            discussion: "Automatic snapshots beyond the machine's policy go oldest first; a kept one never does.")

        @Argument(help: MachineArgument.help)
        var machine: String

        @Argument(help: "The snapshot's name or identifier.")
        var snapshot: String

        @Option(help: "A new name, which no other snapshot of the machine has.")
        var name: String?

        @Flag(inversion: .prefixedNo, help: "Keep the snapshot from automatic deletion.")
        var keep: Bool?

        @OptionGroup var output: OutputOptions<SnapshotRecord>

        func validate() throws {
            guard name != nil || keep != nil else { throw ValidationError("Give --name, --keep or --no-keep.") }
        }

        func run() async throws {
            let edited = try await makeService().editSnapshot(
                snapshot, of: machine, SnapshotEdit(name: name, isKept: keep))
            if output.json {
                try output.printJSON(edited)
                return
            }
            print(
                "Snapshot \"\(edited.name)\" of \(machine)\(edited.isKept ? " is kept" : " may be deleted automatically")."
            )
        }
    }

    struct Automatic: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "auto",
            abstract: "Show or change when a machine is snapshotted by itself.",
            discussion: """
                By default OSMates snapshots a machine's disk before a revert and keeps 5; --every takes snapshots \
                while the machine runs, and keeps as many. Lowering --keep deletes the oldest beyond it at once. The \
                snapshot an agent's session begins with is always taken, and the last 3 are kept. A machine's first \
                start on a new version of OSMates also snapshots its disk first, and before it installs new Windows \
                drivers in a Windows machine, and keeps as many of each.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Flag(inversion: .prefixedNo, help: "Snapshot the machine before each revert.")
        var beforeReverting: Bool?

        @Option(help: "never, hourly or daily.")
        var every: ScheduleArgument?

        @Flag(inversion: .prefixedNo, help: "Save memory too while the machine runs.")
        var memory: Bool?

        @Option(help: "Automatic snapshots kept of each kind, 1 to 50.")
        var keep: Int?

        @OptionGroup var output: OutputOptions<SnapshotPolicy>

        // Only the flags given go, so a field changed elsewhere meanwhile stays.
        func run() async throws {
            let service = makeService()
            guard var policy = try await service.info(of: machine).configuration?.snapshotPolicy else {
                throw ValidationError("\(machine) is not a machine of the library.")
            }
            let edit = SnapshotPolicyEdit(
                beforeReverting: beforeReverting, schedule: every?.schedule, includesMemory: memory, keep: keep)
            if edit.applied(to: policy) != policy {
                guard let changed = try await service.change(.snapshotPolicy(edit), of: machine).configuration
                else { return }
                policy = changed.snapshotPolicy
            }
            if output.json {
                try output.printJSON(policy)
                return
            }
            print("\(machine): \(policy).")
        }
    }
}

struct ScheduleArgument: ExpressibleByArgument {
    var schedule: SnapshotSchedule

    init?(argument: String) {
        guard let schedule = SnapshotSchedule(rawValue: argument) else { return nil }
        self.schedule = schedule
    }

    static var allValueStrings: [String] { SnapshotSchedule.allCases.map(\.rawValue) }
}

enum Snapshots {
    static let forceHelp = ArgumentHelp(
        "Go ahead while Windows runs on a disk image in many pieces.",
        discussion: """
            Without it, a running Windows machine whose disk image `osmates vm info` says may stall it is refused: the \
            hold can last past Windows' 40 seconds, after which it reports read errors. Shutting it down and running \
            `osmates vm compact` first avoids that.
            """)

}

extension SnapshotCommand {
    // The same machine on another Mac, through an OCI registry (ADR-0260).
    struct Push: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Push a Windows or Linux machine's snapshot to an OCI registry.",
            discussion: """
                The snapshot goes as `template push` sends a template, with the machine's identifier, which Windows \
                reads as its system UUID, its MAC address and the snapshot's name and date; never its memory. \
                `snapshot pull` on another Mac makes it a snapshot of the same machine, or the machine itself. The \
                guest's accounts, keys and files go with it: use a private repository. Shut the machine down on \
                one Mac before you start it on the other, since on one network both copies share a MAC address and \
                a host name. A macOS machine's snapshots stay on its Mac. The login is Docker's, as for \
                `template push`. Pushing needs OSMates Pro.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Argument(help: "The snapshot's name or identifier.")
        var snapshot: String

        @Argument(help: "Where it goes: registry/repository:tag, as ghcr.io/acme/office-pc:1; latest without a tag.")
        var reference: String

        @Option(help: "The registry's user name; the password or token comes from standard input.")
        var username: String?

        @OptionGroup var output: OutputOptions<ImagePushResult>

        func validate() throws {
            guard try RegistryLogin.reference(reference).digest == nil else {
                throw ValidationError("A push gives a tag, not a digest.")
            }
        }

        func run() async throws {
            let reference = try RegistryLogin.reference(reference)
            let credential = try await RegistryLogin.credential(for: reference, username: username)
            let service = makeService()
            let interrupt = JobInterrupt(service)
            defer { interrupt.end() }
            let request = SnapshotPushRequest(
                machine: machine, snapshot: snapshot, reference: reference, credential: credential)
            let job = try await service.startJob(.pushSnapshot(request))
            let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
            guard case .pushed(let result) = try result(of: status) else { return }
            if output.json {
                try output.printJSON(result)
                return
            }
            print(result.line)
        }
    }

    struct Pull: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Pull a pushed snapshot as a snapshot of the same machine, or as that machine.",
            discussion: """
                When the library has the machine the image was pushed from, the image becomes one of its snapshots, \
                named and dated as it was pushed; the machine may run meanwhile, and nothing of it changes until \
                you revert to the snapshot, which saves the machine first. Only the ranges its disks lack come: the \
                rest is compared on this Mac first, at the disk's speed. When the library has no such machine, the \
                image becomes it, shut down, with its identifier and MAC address. Shut the machine down on the other \
                Mac before you start it here. A pull that stopped goes on when run again. Pulling works in every \
                edition.
                """)

        @Argument(help: "The image: registry/repository:tag or registry/repository@sha256:<digest>.")
        var reference: String

        @Argument(help: "The machine's name when the pull makes it. Default: the name it was pushed with.")
        var name: String?

        @Option(help: "The registry's user name; the password or token comes from standard input.")
        var username: String?

        @OptionGroup var output: OutputOptions<SnapshotPullResult>

        func validate() throws {
            _ = try RegistryLogin.reference(reference)
            if let name {
                try MachineNameArguments.check(name: name, hostName: nil)
            }
        }

        func run() async throws {
            let reference = try RegistryLogin.reference(reference)
            let credential = try await RegistryLogin.credential(for: reference, username: username)
            let service = makeService()
            let interrupt = JobInterrupt(service)
            defer { interrupt.end() }
            let request = ImagePullRequest(reference: reference, name: name, credential: credential)
            let job = try await service.startJob(.pullSnapshot(request))
            let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
            guard case .pulledSnapshot(let result) = try result(of: status) else { return }
            if output.json {
                try output.printJSON(result)
                return
            }
            print(result.line)
            if let snapshot = result.snapshot {
                print("Go on with it: `osmates snapshot revert \(result.machine.hostName) \(snapshot.id.uuidString)`.")
            }
        }
    }
}
