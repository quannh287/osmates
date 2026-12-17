---
status: proposed
date: 2026-12-17
---

# ADR-0260: A snapshot goes to another Mac through a registry and comes back as a snapshot of the same machine

## Context

A person with two Macs, one at the office and one at home, sets up one Windows machine and signs in to its accounts
once, and wants to go on with it on the other Mac.

What exists:

- [ADR-0186](0186-templates-through-oci-registries.md) pushes a template to an OCI registry in ranges of 32 MiB named
  by their SHA-256, and pulls it as a new template. It leaves snapshots out. A pull gives a new identifier and MAC
  address (`MachineConfiguration.pulledTemplate`).
- The way round today is four steps: clone the snapshot, `template make`, `template push`, and on the other Mac
  `template pull` and a clone. Each round ends in another machine.
- A Windows machine's system UUID is its identifier ([ADR-0039](0039-hypervisor-smbios.md) point 3), and its serial
  numbers derive from it. Microsoft does not document what activation hashes; a changed system UUID is commonly
  reported to cost it ([ADR-0117](0117-imported-windows-machines-keep-system-uuid.md)). So the machine the way round
  makes is new hardware to Windows, whatever its disk holds.
- A pull writes every range of the image. It goes on only from an earlier pull of the same manifest
  (`MachineImages.receive`), never from a machine the library already has. A Windows disk of 64 GiB comes whole each
  time.
- A snapshot's folder holds the disks, the variable store, the TPM's state, the clock and, after a firmware update, the
  firmware ([ADR-0079](0079-snapshots-and-machine-settings.md) point 1,
  [ADR-0172](0172-firmware-updates-between-bitlocker-suspend-and-resume.md)). Nothing writes it once it is committed.
  A clone of a snapshot already reads these files (`FileMachineStore.clone(_:from:files:seed:outOfBackups:)`).
- A revert saves the machine first and takes the snapshot's disk size, driver record and firmware (ADR-0079 point 2).
- Saved memory stays on its Mac: Virtualization.framework's does not load elsewhere, and
  [ADR-0147](0147-importing-machines-and-exporting-disks.md) exports no running system.
- ADR-0147 refused "exporting a snapshot directly", since a clone of it exports the same disk. That holds for a disk
  file; it does not for a machine that must stay the same machine.
- The app pushes nothing. It pulls in one place: New Machine lists the images of the organization's or the person's
  repositories, a Team feature, and pulls the chosen one as a template, then clones it
  ([ADR-0197](0197-organization-images-and-their-signatures.md) point 7). It reads Docker's logins through their
  credential helpers and has no login form of its own.

## Decision

1. **Scope.** Windows and Linux machines. A macOS machine is refused with `snapshotNotPushed` and `macOS`: Apple ties
   its iCloud identity to the Mac it runs on ([ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md)),
   so the same machine on another Mac is not the same machine there.
2. **Push.** `osmates snapshot push <machine> <snapshot> <registry/repository[:tag]> [--username <user>] [--json]`.
   - The source is a snapshot only. A machine as it is now is pushed by taking a snapshot first, which is a clone
     of its files and a moment's work.
   - It sends the snapshot's files as a clone of it takes them: `disk.img`, `disk-2.img` and on, `nvram.bin`,
     `clock`, `tpm/`'s files, and the snapshot's `firmware.fd`, else the bundle's. Never `memory.bin`,
     `machine.plist`, `state.vzvmsave` or `screen.png`: a snapshot with memory sends its disks, which were flushed
     before the save (ADR-0079 point 13).
   - The files are opened as an export's are (ADR-0147 point 8), in the machine's settings turn, so deleting the
     snapshot meanwhile takes nothing from the push.
   - The ranges, the digests, the upload of what the registry lacks, the manifest's limit and the going on after a
     stop are ADR-0186 point 3's. `created` is the snapshot's date, so the same snapshot gives the same manifest.
3. **The image.** ADR-0186's artifact and media types. Its config gains two optional members:
   - `identity`: the machine's identifier and its MAC address;
   - `snapshot`: the record's name, date, hardware, `isCrashConsistent`, `partitionGrowth`, `windowsDrivers` and
     `firmware`. Not its origin, `isKept` or anything of its memory.

   `machine` is the machine's configuration through `forImage()`, with the snapshot's hardware. An image without
   `identity` is a template's; `snapshot pull` refuses it with `notASnapshotImage`. An older OSMates reads a snapshot's
   image as a template's and pulls it with a new identity.
4. **Pull.** `osmates snapshot pull <reference> [<name>] [--username <user>] [--json]`. The manifest, the config, the
   organization's keys and signature, and `MachineImageLayout`'s checks are ADR-0186 point 4's. Then, by the image's
   identifier:
   - A library machine has it: the image becomes a snapshot of that machine, with origin `pulled(reference:digest:)`
     and the pushed snapshot's name and date. The machine may run meanwhile. Nothing of the machine changes until the
     person reverts to it, which saves the machine first, as every revert does.
   - No machine has it: the image becomes a shut-down machine with the image's identifier, MAC address and settings,
     named by `<name>`, else the pushed machine's name. Its disks are the image's and it has no snapshot.
   - A template, a creation or a machine being deleted has it: refused with `identifierInUse`.

   A pulled snapshot may share its name with another, as automatic ones may. Keep counts `pulled` as a kind of its
   own, and never deletes the newest.
5. **Only what differs comes.** For a machine the library has, the pull stages the snapshot in the bundle
   (`snapshots/.<id>.creating`) with each file a clone of the machine's current one, set to the image's size.
   - First it reads and hashes every range of the staged files, on the Mac alone. A range whose digest is the image's
     stays. A range the image has no layer for is punched (`F_PUNCHHOLE`).
   - Then it checks the volume's room for the ranges still to come, and receives only those, each checked against its
     digest before it is written, as ADR-0186 says.
   - A pull that stopped leaves the staged folder, and the next pull of the same manifest hashes it again and goes on.
     Another pull, or a start of osmatesd without one, discards it as any staged snapshot.
6. **Editions.** A push needs `EditionFeature.templatePush`, through the one `editions.require`. A pull works in every
   edition.
7. **Two Macs, one machine.** OSMates on one Mac knows nothing of the other.
   - Both copies can run at once. On one network they share a MAC address and a host name; the command's help and the
     guide say to shut one down first.
   - Nothing merges. What each Mac wrote since the last pull stays in its own snapshots: the one a revert takes first
     holds the home Mac's work when the office's snapshot replaces it.
8. **Agents.** Neither is an agent's: `AgentOperation.classify` refuses both as the person's, and no MCP tool is
   added. `vm_snapshots` and `snapshot list` say `pulled from <reference>`.
9. **Trail and errors.** The trail names the reference, the user and the digest, never the secret, as ADR-0186 point 6.
   Failures are `ServiceError.imageTransfer`'s, with `notASnapshotImage` and `identifierInUse` added.
10. **Push in the app.** A snapshot's context menu in the Snapshots view gains Push to Registry… after Keep, and the
    Machine menu Push Snapshot to Registry… for the selected snapshot. Both are disabled for a macOS machine, with help
    that says why.
    - The sheet asks for `registry/repository:tag`, filled with the last reference this machine pushed to, kept per
      machine in the user's defaults and forgotten with the machine. Under it: "The machine's accounts, keys and files
      go with it. Use a private repository."
    - Without `templatePush`, `EditionRequirementView` shows and Push is disabled, as the Power pane does.
    - Push starts the job. The sheet shows its progress and Cancel, which stops it; the next push goes on. It ends with
      what was sent and the reference with its digest, which Copy takes.
    - The login is Docker's, read as New Machine reads it. An `unauthorized` failure says to run
      `docker login <registry>` in Terminal.
11. **Pull in the app.** The library's File menu gains Pull from Registry…, in every edition. It is `snapshot pull`:
    - The sheet asks for a reference by tag or digest, filled with the last one pulled. Progress and Cancel are New
      Machine's.
    - A snapshot of a library machine opens that machine's Snapshots view with the snapshot selected and offers
      Revert…, ADR-0079's alert, which says what is saved first. A new machine is selected in the library.
    - A template's image is refused with `notASnapshotImage`, which names New Machine.
    - The Snapshots view shows the origin as Pulled, and the inspector `Pulled from <reference>` with the digest's
      first 12 hex digits.
12. **New Machine.** The organization images' listing reads the config's `identity`. An image with it is shown as
    `A snapshot of <machine>`, or `A machine from another Mac` when no library machine has it, and can't be chosen;
    its note names File > Pull from Registry…. So New Machine never makes a template with a new identity from it.
13. **Models and tests.** `PushSnapshotModel` and `PullImageModel` live in `OSMatesPresentation` beside
    `SnapshotsModel`, with unit tests on the existing fakes (`FakeMachineImageFiles`); `OSMatesInterface` draws them.
    UI tests cover the menu items and both sheets.

## Consequences

- One Windows machine keeps its system UUID, serial numbers, MAC address and TPM state on both Macs, so its disk and
  what Windows measured stay together. Its apps' sign-ins are on the disk and come along.
- Not measured yet, and to measure on two Macs before this is accepted: whether Windows 11 stays activated, whether
  Windows Hello's PIN and the Microsoft account stay signed in, and whether BitLocker unlocks without its recovery key.
- A round between two Macs sends and receives the ranges that changed. The comparison reads the whole disk on the Mac,
  at the disk's speed.
- The guest's accounts, keys and files leave the Mac with the disk. A public repository gives them to everyone.
- New Machine shows a snapshot's image in its listing but never pulls it, so a Team organization's repository can hold
  both kinds.
- The app has no login form: a registry Docker has no login for fails until the person runs `docker login`.
- Two copies that run at once on one network disturb each other, and OSMates cannot tell.
- A person who forgets to push before leaving has, on the other Mac, the last snapshot pulled.

## Alternatives

- `template push --snapshot`, with the pull as it is: fewer changes, and each round is a new machine with a new system
  UUID and the whole disk received again.
- `template pull --keep-identity`: a template never starts, so its clone would have to keep the identity too, and a
  library would then hold two machines with one system UUID, which ADR-0117 refuses.
- Sending saved memory: it loads only on the Mac that saved it.
- A pull that reverts at once: a revert stops a running machine, and the person decides when.
- Pushing a shut-down machine without a snapshot: a second source for one more step saved.
- Keeping every range's digest beside the disk instead of hashing at each pull: every write to the disk would have to
  update it.
- Sending between paired Macs ([ADR-0151](0151-mac-pairing-and-remote-machine-control.md)): its listener reaches a Mac
  on the same network, and the office's and the home's are not.
- Both Macs' libraries in a folder a sync service keeps: a bundle two Macs write is the copy
  [ADR-0159](0159-machine-libraries-on-any-volume.md) keeps out.
- One archive file per snapshot: the whole disk each time, and nothing goes on after a stop.
- macOS machines with a new identity at each Mac: iCloud asks again there, which is the trouble this removes for
  Windows.
- Pulling only from the Snapshots view: on a Mac without the machine there is no view to pull from.
- Pulling only through New Machine's listing: the listing is Team's, and a pull is every edition's.
- A login form in the app: a second store of registry secrets beside Docker's, which the command line already reads.

## Amendments

- This decision changes point 2 of [ADR-0186](0186-templates-through-oci-registries.md): an image may carry a
  machine's identifier, MAC address and one snapshot's record; and its point 4: a pull of such an image makes a
  snapshot or a machine, not a template.
- This decision changes points 1 and 3 of [ADR-0079](0079-snapshots-and-machine-settings.md): a snapshot's origin may
  be `pulled`, which Keep counts as a kind of its own.
- This decision changes [ADR-0147](0147-importing-machines-and-exporting-disks.md): a snapshot leaves the Mac directly,
  as an image, though not as a disk file.
- This decision changes point 7 of [ADR-0197](0197-organization-images-and-their-signatures.md): New Machine lists a
  snapshot's image and can't choose it.
- This decision adds to point 4 of [ADR-0079](0079-snapshots-and-machine-settings.md): Push to Registry… in a
  snapshot's context menu, and Push Snapshot to Registry… in the Machine menu.
