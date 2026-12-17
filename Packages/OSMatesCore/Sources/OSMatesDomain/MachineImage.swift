import CryptoKit
import Foundation

// The OCI artifact a template travels through a registry as: an image manifest whose `artifactType` and config name an
// OSMates machine, its config the template's settings and its files' sizes, and one layer for each range of a file
// that holds data. A range of zeros has no layer, and a pull leaves a hole there (ADR-0186).
public enum MachineImageFormat {
    public static let artifactType = "application/vnd.osmates.machine.v1"
    public static let configMediaType = "application/vnd.osmates.machine.config.v1+json"
    public static let chunkMediaType = "application/vnd.osmates.machine.chunk.v1"
    // The file a layer is a range of, by the Image Spec's pre-defined annotation, and where the range starts.
    public static let titleAnnotation = "org.opencontainers.image.title"
    public static let offsetAnnotation = "com.osmates.chunk.offset"
    public static let createdAnnotation = "org.opencontainers.image.created"
    // Who pushed it, as the person gave it (ADR-0197).
    public static let authorsAnnotation = "org.opencontainers.image.authors"
    static let longestPublisher = 256
    public static let chunkSize: UInt64 = 32 << 20
    public static let chunkSizes: ClosedRange<UInt64> = (1 << 20)...(256 << 20)
    // The distribution spec's size a registry should take at least.
    public static let largestManifest = 4 << 20
    public static let largestConfig = 1 << 20
    public static let mostFiles = 64
    public static let rootDisk = "disk.img"
    static let tpmFolder = "tpm/"

    // The bundle's files a template carries, as a clone takes them, and the largest each may be: never the machine
    // identifier, snapshots, logs, seed, user-data, SSH key, workspace or a disc.
    public static func largestSize(of path: String) -> UInt64? {
        switch path {
        case rootDisk: return MachineConfiguration.maximumDiskSize
        case "nvram.bin", "firmware.fd": return 128 << 20
        case "auxiliary-storage.bin": return 256 << 20
        case "hardware-model.bin": return 64 << 10
        case "clock": return 4 << 10
        default:
            if dataDiskNumber(of: path) != nil { return MachineConfiguration.maximumDiskSize }
            if path.hasPrefix(tpmFolder), isTPMFile(path.dropFirst(tpmFolder.count)) { return 1 << 20 }
            return nil
        }
    }

    static func dataDiskNumber(of path: String) -> Int? {
        (2...(1 + DataDisk.most)).first { MachineBundle.dataDiskName($0) == path }
    }

    // libtpms's files: tpm2-00.permall and the like.
    static func isTPMFile(_ name: Substring) -> Bool {
        let bytes = Array(name.utf8)
        guard let first = bytes.first, (1...64).contains(bytes.count), first != UInt8(ascii: ".") else { return false }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"):
                true
            default: false
            }
        }
    }

    // The ranges a file of `size` goes up in.
    public static func ranges(ofSize size: UInt64, chunkSize: UInt64 = chunkSize) -> [(offset: UInt64, length: UInt64)]
    {
        stride(from: UInt64(0), to: size, by: Int(chunkSize)).map { ($0, min(chunkSize, size - $0)) }
    }
}

public struct MachineImageFile: Codable, Hashable, Sendable {
    // The file's path in the bundle, as `disk.img` or `tpm/tpm2-00.permall`.
    public var path: String
    public var size: UInt64

    public init(path: String, size: UInt64) {
        self.path = path
        self.size = size
    }
}

// A range of one of the files, which is one layer.
public struct MachineImageChunk: Codable, Hashable, Sendable {
    public var path: String
    public var offset: UInt64
    public var length: UInt64
    public var digest: OCIDigest

    public init(path: String, offset: UInt64, length: UInt64, digest: OCIDigest) {
        self.path = path
        self.offset = offset
        self.length = length
        self.digest = digest
    }

    public var descriptor: OCIDescriptor {
        OCIDescriptor(
            mediaType: MachineImageFormat.chunkMediaType, digest: digest, size: length,
            annotations: [
                MachineImageFormat.titleAnnotation: path, MachineImageFormat.offsetAnnotation: String(offset),
            ])
    }
}

// The config blob: the template's settings as an image carries them, and every file with its size. A snapshot's image
// also carries the machine's identity and the snapshot's record, which an older OSMates ignores (ADR-0260).
public struct MachineImageConfig: Codable, Hashable, Sendable {
    public var machine: MachineConfiguration
    public var files: [MachineImageFile]
    public var chunkSize: UInt64
    public var identity: ImageIdentity?
    public var snapshot: PushedSnapshot?

    public init(
        machine: MachineConfiguration, files: [MachineImageFile], chunkSize: UInt64 = MachineImageFormat.chunkSize,
        identity: ImageIdentity? = nil, snapshot: PushedSnapshot? = nil
    ) {
        self.machine = machine
        self.files = files
        self.chunkSize = chunkSize
        self.identity = identity
        self.snapshot = snapshot
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder.sorted()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    // An image pushed by an earlier version holds a configuration of that version (ADR-0235).
    public static func decode(_ data: Data) throws -> MachineImageConfig {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return try decoder.decode(MachineImageConfig.self, from: data)
        }
        try MachineConfigurationMigration.migrate(machinesIn: &object, key: "machine")
        return try decoder.decode(MachineImageConfig.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

// What a registry's manifest and config give, checked whole before anything is written: a registry is untrusted, so
// every path, size, range and setting is checked here and each range's bytes against its digest as they come.
public struct MachineImageLayout: Hashable, Sendable {
    public var config: MachineImageConfig
    // In the files' order, each file's from its start.
    public var chunks: [MachineImageChunk]

    public var bytes: UInt64 { chunks.reduce(0) { $0 + $1.length } }

    public init(manifest: OCIManifest, config data: Data, reference: String) throws(ImageTransferProblem) {
        func refused(_ reason: String) -> ImageTransferProblem {
            .notAMachineImage(reference: reference, reason: reason)
        }
        guard manifest.schemaVersion == 2 else { throw refused("its manifest's schema version is not 2") }
        guard manifest.mediaType == nil || manifest.mediaType == OCIMediaType.imageManifest else {
            throw refused("its manifest is not an OCI image manifest")
        }
        guard manifest.config.mediaType == MachineImageFormat.configMediaType,
            manifest.artifactType == nil || manifest.artifactType == MachineImageFormat.artifactType
        else { throw refused("it is not an OSMates machine") }
        guard data.count <= MachineImageFormat.largestConfig, manifest.config.size == UInt64(data.count) else {
            throw refused("its config is not the size its manifest gives")
        }
        guard OCIDigest.of(data) == manifest.config.digest else {
            throw .digestMismatch(reference: reference, digest: manifest.config.digest.description)
        }
        let config: MachineImageConfig
        do {
            config = try MachineImageConfig.decode(data)
        } catch {
            throw refused("its config cannot be read: \(error)")
        }
        try Self.check(config, refused: refused)
        self.config = config
        chunks = try Self.chunks(of: manifest.layers, in: config, refused: refused)
    }

    // The bytes of the image a push sends: its config's size and every chunk's.
    public init(config: MachineImageConfig, chunks: [MachineImageChunk]) {
        self.config = config
        self.chunks = chunks
    }

    public func manifest(config descriptor: OCIDescriptor, created: Date, publisher: String? = nil) -> OCIManifest {
        var annotations = [MachineImageFormat.createdAnnotation: created.formatted(.iso8601)]
        annotations[MachineImageFormat.authorsAnnotation] = publisher
        return OCIManifest(
            artifactType: MachineImageFormat.artifactType, config: descriptor, layers: chunks.map(\.descriptor),
            annotations: annotations)
    }

    private static func check(_ config: MachineImageConfig, refused: (String) -> ImageTransferProblem)
        throws(ImageTransferProblem)
    {
        guard MachineImageFormat.chunkSizes.contains(config.chunkSize), config.chunkSize % 4096 == 0 else {
            throw refused("its ranges are \(config.chunkSize) bytes")
        }
        guard (1...MachineImageFormat.mostFiles).contains(config.files.count) else {
            throw refused("it has \(config.files.count) files")
        }
        var sizes: [String: UInt64] = [:]
        for file in config.files {
            guard let largest = MachineImageFormat.largestSize(of: file.path) else {
                throw refused("\(file.path) is not a file a machine carries")
            }
            guard file.size <= largest else { throw refused("\(file.path) is larger than \(largest) bytes") }
            guard sizes.updateValue(file.size, forKey: file.path) == nil else {
                throw refused("it lists \(file.path) twice")
            }
        }
        let machine = config.machine
        do {
            try machine.validate()
        } catch {
            throw refused("its settings are not a machine's: \(error)")
        }
        guard sizes[MachineImageFormat.rootDisk] == machine.diskSize else {
            throw refused("its disk is not the size its settings give")
        }
        let dataDisks = machine.dataDisks ?? []
        for disk in dataDisks where sizes[disk.file] != disk.size {
            throw refused("\(disk.file) is not the size its settings give")
        }
        let listed = Set(dataDisks.map(\.file))
        for path in sizes.keys where MachineImageFormat.dataDiskNumber(of: path) != nil && !listed.contains(path) {
            throw refused("\(path) is not one of its disks")
        }
        let needed: [String] =
            switch machine.operatingSystem {
            case .macOS: ["hardware-model.bin", "auxiliary-storage.bin"]
            case .windows, .freeBSD: ["firmware.fd", "nvram.bin"]
            case .linux: []
            }
        for path in needed where sizes[path] == nil {
            throw refused("it has no \(path), which a \(machine.operatingSystem.rawValue) machine starts from")
        }
        if config.identity != nil, machine.operatingSystem == .macOS {
            throw refused("it carries a macOS machine's identity, which stays on its Mac")
        }
    }

    private static func chunks(
        of layers: [OCIDescriptor], in config: MachineImageConfig, refused: (String) -> ImageTransferProblem
    ) throws(ImageTransferProblem) -> [MachineImageChunk] {
        let order = Dictionary(uniqueKeysWithValues: config.files.enumerated().map { ($1.path, ($0, $1.size)) })
        var seen: Set<String> = []
        var chunks: [MachineImageChunk] = []
        for layer in layers {
            guard layer.mediaType == MachineImageFormat.chunkMediaType else {
                throw refused("a layer is \(layer.mediaType)")
            }
            guard let path = layer.annotations?[MachineImageFormat.titleAnnotation], let size = order[path]?.1,
                let text = layer.annotations?[MachineImageFormat.offsetAnnotation], text.isASCIIDigits(),
                let offset = UInt64(text)
            else { throw refused("a layer names no file of it, or no offset") }
            guard offset % config.chunkSize == 0, offset < size, layer.size == min(config.chunkSize, size - offset)
            else { throw refused("a layer of \(path) is not one of its ranges") }
            guard seen.insert("\(path)@\(offset)").inserted else { throw refused("a range of \(path) comes twice") }
            chunks.append(MachineImageChunk(path: path, offset: offset, length: layer.size, digest: layer.digest))
        }
        return chunks.sorted { lhs, rhs in
            let (left, right) = (order[lhs.path]?.0 ?? 0, order[rhs.path]?.0 ?? 0)
            return left == right ? lhs.offset < rhs.offset : left < right
        }
    }
}

// The machine a snapshot's image is of: the identifier Windows reads as its system UUID, and its MAC address.
public struct ImageIdentity: Codable, Hashable, Sendable {
    public var id: VirtualMachineID
    public var macAddress: MACAddress?

    public init(id: VirtualMachineID, macAddress: MACAddress?) {
        self.id = id
        self.macAddress = macAddress
    }
}

// What a snapshot's image keeps of its record: never its origin, whether it is kept, or anything of its memory.
public struct PushedSnapshot: Codable, Hashable, Sendable {
    public var name: String
    public var createdAt: Date
    public var hardware: MachineHardware
    public var isCrashConsistent: Bool
    public var partitionGrowth: PartitionGrowth?
    public var windowsDrivers: WindowsDriverRecord?
    public var firmware: FirmwareRecord?

    public init(_ record: SnapshotRecord) {
        name = record.name
        createdAt = record.createdAt
        hardware = record.hardware
        isCrashConsistent = record.isCrashConsistent
        partitionGrowth = record.partitionGrowth
        windowsDrivers = record.windowsDrivers
        firmware = record.firmware
    }

    // The pulled snapshot of the image `digest`, whose identifier the same manifest always gives, so that a pull that
    // stopped finds its staged folder again and a second pull of it finds the snapshot.
    public func pulled(into machine: VirtualMachineID, reference: String, digest: OCIDigest) -> SnapshotRecord {
        var record = SnapshotRecord(
            id: Self.pulledID(of: machine, digest: digest), name: name, createdAt: createdAt, includesMemory: false,
            isCrashConsistent: isCrashConsistent, origin: .pulled(reference: reference, digest: digest.description),
            hardware: hardware, partitionGrowth: partitionGrowth, windowsDrivers: windowsDrivers)
        record.firmware = firmware
        return record
    }

    static func pulledID(of machine: VirtualMachineID, digest: OCIDigest) -> UUID {
        var bytes = Array(SHA256.hash(data: Data((machine.description + digest.description).utf8)).prefix(16))
        // RFC 9562's version 8, a name of our own, and its variant.
        bytes[6] = bytes[6] & 0x0f | 0x80
        bytes[8] = bytes[8] & 0x3f | 0x80
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9],
                bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            ))
    }
}

// Where a pulled template came from.
public struct PulledImage: Codable, Hashable, Sendable {
    public var reference: String
    public var digest: String
    public var pulledAt: Date
    // The ID of the organization's key whose signature the pull verified (ADR-0197).
    public var signedBy: String?
    // Who the image says pushed it.
    public var publisher: String?

    public init(
        reference: String, digest: String, pulledAt: Date, signedBy: String? = nil, publisher: String? = nil
    ) {
        self.reference = reference
        self.digest = digest
        self.pulledAt = MachineConfiguration.wholeSeconds(pulledAt)
        self.signedBy = signedBy
        self.publisher = publisher
    }
}

extension MachineConfiguration {
    // What an image carries of a template: its system, hardware and the guest's settings. What is the person's or this
    // Mac's stays behind, as a clone leaves it: shares, grants, forwards, the workspace, the owner, login and keep-awake
    // settings, the disc, the recording, the camera, the security key, the network this Mac names and where it came
    // from.
    public func forImage() -> MachineConfiguration {
        var image = self
        image.network = network.map { .nat(macAddress: $0.macAddress) }
        image.camera = nil
        image.securityKey = nil
        image.shares = []
        image.credentials = nil
        image.forwards = nil
        image.workspace = nil
        image.owner = nil
        image.ownedByRun = nil
        image.isEphemeral = false
        image.startsAtLogin = nil
        image.keepsMacAwake = nil
        image.watchdog = nil
        image.disc = nil
        image.recording = nil
        image.creator = nil
        image.preset = nil
        image.guestNotice = nil
        image.origin = nil
        image.generation = nil
        image.pulledFrom = nil
        return image
    }

    // A snapshot's image as a machine pushed it: the snapshot's hardware, disk size, growth, drivers and firmware, as a
    // revert to it takes them (ADR-0260).
    public func forImage(of snapshot: SnapshotRecord, firmwareInSnapshot: Bool) -> MachineConfiguration {
        var image = forImage()
        image.hardware = snapshot.hardware
        image.partitionGrowth = snapshot.partitionGrowth
        image.windowsDrivers = snapshot.windowsDrivers
        image.windowsDriversUndone = nil
        if firmwareInSnapshot {
            image.firmware = snapshot.firmware
        }
        return image
    }

    // A snapshot's image as a machine of a library that had none with its identifier: the identifier and MAC address
    // the image carries, shut down, the microphone off (ADR-0260).
    public func pulledMachine(named names: MachineNames, identity: ImageIdentity, at date: Date) -> MachineConfiguration
    {
        var machine = forImage()
        machine.id = identity.id
        machine.name = names.name
        machine.hostName = names.hostName
        machine.guestHostName = nil
        machine.network = network.map { .nat(macAddress: identity.macAddress ?? $0.macAddress) }
        machine.sound = sound.map { SoundSettings(muted: $0.muted, microphone: false) }
        machine.createdAt = Self.wholeSeconds(date)
        machine.templateSince = nil
        return machine
    }

    // A pulled image as a template of this library: a new identifier and MAC address, the microphone off, and the
    // image it came from.
    public func pulledTemplate(
        named names: MachineNames, from reference: RegistryReference, digest: OCIDigest, at date: Date,
        signedBy: ImageSigningKey? = nil, publisher: String? = nil
    ) -> MachineConfiguration {
        var template = forImage()
        template.id = VirtualMachineID()
        template.name = names.name
        template.hostName = names.hostName
        template.guestHostName = nil
        template.network = network.map { _ in .nat(macAddress: MACAddress.randomLocallyAdministered()) }
        template.sound = sound.map { SoundSettings(muted: $0.muted, microphone: false) }
        template.createdAt = Self.wholeSeconds(date)
        template.templateSince = Self.wholeSeconds(date)
        template.pulledFrom = PulledImage(
            reference: reference.description, digest: digest.description, pulledAt: date, signedBy: signedBy?.id,
            publisher: publisher)
        return template
    }
}

// A registry's user and secret, from the person's Docker credential helpers or given to the command. Only the transfer
// that sends it to its registry reads the secret; no text, log or record holds it.
public struct RegistryCredential: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    // The user Docker's helpers give with an identity token, which the token server takes as a refresh token.
    public static let identityTokenUser = "<token>"

    public var username: String
    public var secret: String

    public init(username: String, secret: String) {
        self.username = username
        self.secret = secret
    }

    public var isIdentityToken: Bool { username == Self.identityTokenUser }

    public var description: String { isIdentityToken ? "an identity token" : "\(username) with a secret" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct ImagePushRequest: Codable, Hashable, Sendable {
    public var template: String
    public var reference: RegistryReference
    public var credential: RegistryCredential?
    // Who the image says pushed it, which a listing shows; nil leaves it out (ADR-0197).
    public var publisher: String?

    public init(
        template: String, reference: RegistryReference, credential: RegistryCredential? = nil,
        publisher: String? = nil
    ) {
        self.template = template
        self.reference = reference
        self.credential = credential
        self.publisher = publisher
    }

    // One line of at most 256 characters, without control characters.
    public static func checkedPublisher(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= MachineImageFormat.longestPublisher,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return trimmed
    }
}

// A machine's snapshot to push, by the machine's name and the snapshot's name or identifier (ADR-0260).
public struct SnapshotPushRequest: Codable, Hashable, Sendable {
    public var machine: String
    public var snapshot: String
    public var reference: RegistryReference
    public var credential: RegistryCredential?

    public init(machine: String, snapshot: String, reference: RegistryReference, credential: RegistryCredential? = nil) {
        self.machine = machine
        self.snapshot = snapshot
        self.reference = reference
        self.credential = credential
    }
}

public struct ImagePullRequest: Codable, Hashable, Sendable {
    public var reference: RegistryReference
    // Nil takes the repository's last part.
    public var name: String?
    public var credential: RegistryCredential?

    public init(reference: RegistryReference, name: String? = nil, credential: RegistryCredential? = nil) {
        self.reference = reference
        self.name = name
        self.credential = credential
    }
}

public struct ImagePushResult: Codable, Hashable, Sendable {
    // The template's name, or the machine's whose snapshot went.
    public var template: String
    public var snapshot: String?
    // The name pushed, with its tag.
    public var reference: String
    // The manifest's, by which `template pull` takes this push and no later one.
    public var digest: String
    public var chunks: Int
    // The registry had the others already, from an earlier push of the same bytes.
    public var uploadedChunks: Int
    public var uploadedBytes: UInt64
    // Every chunk's bytes: what a pull downloads.
    public var size: UInt64
    public var elapsed: Milliseconds

    public init(
        template: String, reference: String, digest: String, chunks: Int, uploadedChunks: Int, uploadedBytes: UInt64,
        size: UInt64, elapsed: Milliseconds, snapshot: String? = nil
    ) {
        self.template = template
        self.snapshot = snapshot
        self.reference = reference
        self.digest = digest
        self.chunks = chunks
        self.uploadedChunks = uploadedChunks
        self.uploadedBytes = uploadedBytes
        self.size = size
        self.elapsed = elapsed
    }

    public var line: String {
        let pushed = snapshot.map { "\(template)'s snapshot \($0)" } ?? template
        return "Pushed \(pushed) to \(reference) (\(digest)): \(uploadedChunks) of \(chunks) chunks uploaded, "
            + "\(size.formatted(.byteCount(style: .file))) in all."
    }

    public static func progress(_ done: UInt64, of total: UInt64) -> HostText {
        "Pushed \(host: done.formatted(.byteCount(style: .file))) of \(host: total.formatted(.byteCount(style: .file)))"
    }
}

public struct ImagePullResult: Codable, Hashable, Sendable {
    public var template: MachineDetails
    public var reference: String
    public var digest: String
    public var chunks: Int
    // A pull that went on from an earlier one kept the rest.
    public var downloadedChunks: Int
    public var downloadedBytes: UInt64
    public var elapsed: Milliseconds

    public init(
        template: MachineDetails, reference: String, digest: String, chunks: Int, downloadedChunks: Int,
        downloadedBytes: UInt64, elapsed: Milliseconds
    ) {
        self.template = template
        self.reference = reference
        self.digest = digest
        self.chunks = chunks
        self.downloadedChunks = downloadedChunks
        self.downloadedBytes = downloadedBytes
        self.elapsed = elapsed
    }

    public var line: String {
        "Pulled \(reference) (\(digest)) as the template \(template.name): \(downloadedChunks) of \(chunks) chunks "
            + "downloaded."
    }

    public static func progress(_ done: UInt64, of total: UInt64) -> HostText {
        "Pulled \(host: done.formatted(.byteCount(style: .file))) of \(host: total.formatted(.byteCount(style: .file)))"
    }
}

// A snapshot's pull: a snapshot of the library's machine with the image's identifier, or that machine when the library
// had none (ADR-0260).
public struct SnapshotPullResult: Codable, Hashable, Sendable {
    public var machine: MachineDetails
    // Nil when the pull made the machine.
    public var snapshot: SnapshotRecord?
    public var reference: String
    public var digest: String
    public var chunks: Int
    public var downloadedChunks: Int
    public var downloadedBytes: UInt64
    public var elapsed: Milliseconds

    public init(
        machine: MachineDetails, snapshot: SnapshotRecord?, reference: String, digest: String, chunks: Int,
        downloadedChunks: Int, downloadedBytes: UInt64, elapsed: Milliseconds
    ) {
        self.machine = machine
        self.snapshot = snapshot
        self.reference = reference
        self.digest = digest
        self.chunks = chunks
        self.downloadedChunks = downloadedChunks
        self.downloadedBytes = downloadedBytes
        self.elapsed = elapsed
    }

    public static func comparing(_ done: UInt64, of total: UInt64) -> HostText {
        let (done, total) = (done.formatted(.byteCount(style: .file)), total.formatted(.byteCount(style: .file)))
        return "Compared \(host: done) of \(host: total) with the machine's disks"
    }

    public var line: String {
        let made = snapshot.map { "as a snapshot of \(machine.name), \($0.name)" } ?? "as the machine \(machine.name)"
        return "Pulled \(reference) (\(digest)) \(made): \(downloadedChunks) of \(chunks) chunks downloaded."
    }
}

// Why a push or a pull did not go through: the registry's answers, then the image's (ADR-0186).
public enum ImageTransferProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    // The registry refused the credential, or asked for one and none was found.
    case unauthorized(registry: String, hadCredential: Bool)
    case denied(registry: String, reference: String)
    case notFound(reference: String)
    case blobMissing(reference: String, digest: String)
    case tooManyRequests(registry: String)
    // `message` is the registry's own words.
    case registryFailed(registry: String, status: Int, message: String)
    case unreachable(registry: String, reason: String)
    // A token server or a redirect over plain HTTP away from this Mac, which would carry the credential in the clear.
    case insecure(registry: String, url: String)
    case notAMachineImage(reference: String, reason: String)
    // Bytes that are not the ones their digest names.
    case digestMismatch(reference: String, digest: String)
    // More ranges than one manifest takes; `bytes` is the size of the template's files.
    case tooLarge(template: String, bytes: UInt64)
    // The organization names signing keys, and no cosign signature is attached to the image (ADR-0197).
    case unsigned(reference: String)
    // Signatures are attached, and none is of this image by a key the organization names.
    case badSignature(reference: String, reason: String)
    // A template's image, which carries no machine's identity (ADR-0260).
    case notASnapshotImage(reference: String)
    // A template, a creation or a machine being deleted or on a volume not mounted has the image's identifier.
    case identifierInUse(reference: String, machine: String)

    public var explanation: Explanation {
        switch self {
        case .unauthorized(let registry, true):
            Explanation(
                problem: "\(registry) refused the user name and password it was given.",
                suggestion: "Sign in again with docker login \(registry), or give a user name and password that may "
                    + "use the repository.",
                kind: .wrongInput)
        case .unauthorized(let registry, false):
            Explanation(
                problem: "\(registry) asks for a user name and password, and Docker's credential helpers have none "
                    + "for it.",
                suggestion: "Sign in with docker login \(registry), or give a user name and password.",
                kind: .wrongInput)
        case .denied(let registry, let reference):
            Explanation(
                problem: "\(registry) doesn't let this account use \(reference).",
                suggestion: "Use an account that may, or a repository of your own.", kind: .wrongInput)
        case .notFound(let reference):
            Explanation(
                problem: "\(reference) isn't in its registry.", suggestion: "Check the name and the tag.",
                kind: .wrongInput)
        case .blobMissing(let reference, let digest):
            Explanation(
                problem: "\(reference)'s registry lacks \(digest), which its manifest lists.",
                suggestion: "Push the template again, then pull it.", kind: .failed)
        case .tooManyRequests(let registry):
            Explanation(
                problem: "\(registry) asks for fewer requests now.",
                suggestion: "Wait a few minutes, then try again: what was sent or received stays.", kind: .temporary)
        case .registryFailed(let registry, let status, let message):
            Explanation(
                problem: Self.answer(of: registry, status: status, message: message),
                suggestion: status >= 500 ? "Try again later: what was sent or received stays." : nil,
                kind: status >= 500 ? .temporary : .failed)
        case .unreachable(let registry, let reason):
            Explanation(
                problem: "\(registry) can't be reached: \(reason).",
                suggestion: "Check the Mac's connection, then try again: what was sent or received stays.",
                kind: .temporary)
        case .insecure(let registry, let url):
            Explanation(
                problem: "\(registry) sends the sign-in to \(url) without TLS.",
                suggestion: "Use a registry that signs in over HTTPS.", kind: .wrongInput)
        case .notAMachineImage(let reference, let reason):
            Explanation(
                problem: "\(reference) isn't an OSMates machine image: \(reason).",
                suggestion: "Pull an image that a template was pushed as.", kind: .wrongInput)
        case .digestMismatch(let reference, let digest):
            Explanation(
                problem: "\(reference)'s registry sent bytes that are not \(digest).",
                suggestion: "Try again; if it fails again, the registry's copy is damaged.", kind: .failed)
        case .tooLarge(let template, let bytes):
            Explanation(
                problem: "\(template)'s files, \(bytes.formatted(.byteCount(style: .file))) in all, hold more "
                    + "chunks than one image's manifest can list.",
                suggestion: "Push a template with less data on its disks.", kind: .wrongInput)
        case .unsigned(let reference):
            Explanation(
                problem: "\(reference) has no signature, and your organization allows only images signed with its "
                    + "keys (managed key ImageSigningKeys).",
                suggestion: "Ask whoever publishes it to sign it with your organization's key.", kind: .wrongInput)
        case .badSignature(let reference, let reason):
            Explanation(
                problem: "\(reference)'s signature doesn't hold: \(reason). Your organization allows only images "
                    + "signed with its keys (managed key ImageSigningKeys).",
                suggestion: "Ask whoever publishes it to sign it with your organization's key.", kind: .wrongInput)
        case .notASnapshotImage(let reference):
            Explanation(
                problem: "\(reference) is a template's image, not a snapshot's.",
                suggestion: "Pull it as a template instead, from New Machine.", kind: .wrongInput)
        case .identifierInUse(let reference, let machine):
            Explanation(
                problem: "\(reference) is a snapshot of the machine whose identifier \(machine) has.",
                suggestion: "Wait until \(machine) is made, deleted or its volume is back, or delete it, then pull "
                    + "again.", kind: .wrongInput)
        }
    }

    public var description: String {
        explanation.description
    }

    // The registry's words are its own, which each surface marks as it marks a guest's.
    private static func answer(of registry: String, status: Int, message: String) -> HostText {
        message.isEmpty
            ? "\(host: registry) answered HTTP \(status)."
            : "\(host: registry) answered HTTP \(status): \(guest: message)"
    }
}
