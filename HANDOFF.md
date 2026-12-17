# Handoff

> Generated: 2026-12-17
> Project: osmates (branch `feat/snapshots-through-registries`)
> Session summary: Implemented the core of ADR-0260 (`osmates snapshot push|pull` through OCI registries). The app UI and docs are still to do, and the feature still needs a real two-Mac test.

## Goal

Implement `docs/adr/0260-snapshots-through-oci-registries.md`. A person with two Macs should be able to keep using the *same* Windows/Linux machine on either Mac:

- **Push.** `osmates snapshot push <machine> <snapshot> <ref>` sends a snapshot as an ADR-0186 image. The image config carries `identity` (id + MAC) and `snapshot` (the record).
- **Pull, machine present.** If the library has the machine, `osmates snapshot pull <ref>` adds a `pulled` snapshot to it and downloads only the ranges that differ.
- **Pull, machine absent.** Otherwise the pull creates the machine with the same id and MAC.

**End state:**
- CLI, app UI (ADR points 10–12) and docs are done.
- The ADR moves from `proposed` to `accepted` once the user has measured these on two real Macs: Windows activation, Hello PIN and BitLocker all survive.

The full approved plan, in Vietnamese, is at `~/.claude/plans/mossy-prancing-lobster.md`. That path is on the original Mac only; its sections 6b/6c/6d are summarised under Next Steps below.

## Current State

**Working (committed on this branch):**
- `7bf30eaa` refactor: share the upload and manifest reading of template images
- `a905fe05` feat: push a snapshot to a registry and pull it back as the same machine
- `97882f97` docs: propose ADR-0260
- `a5f2986e` fix: register snapshot push and pull under the snapshot command and sync their strings
- **Checks that pass:**
  - `swift build --package-path Packages/OSMatesKit --build-tests`
  - SnapshotImagesTests (8/8) and FileMachineImageFilesTests (7/7)
  - MachineImages, OrganizationImages, JobStatusOutput, SnapshotWords, SnapshotPolicy, AgentOperation, MachineImageLayout, DaemonRequestAudit, SnapshotsModel, MachineCreatorImage and ExplanationText tests
  - swift-format lint
  - `make build`
- **Not run:** full `make test`.

**Not done:**
- App UI: Push/Pull sheets, menus, New Machine handling of snapshot images.
- `make docs-reference` and the `docs/releases/0.8.0.md` entry.
- The two-Mac measurement.

**Known environment problem (not a code bug):**
- **Symptom:** on a Mac that has the official OSMates (team D7HJ5TFYCU) installed, a debug build signed with another team cannot register `osmatesd`. The app shows "Background Service Didn't Start … Operation not permitted".
- **Cause:** macOS BTM pins bundle id `com.osmates.OSMates` to the official team. The log shows `validateRequirement … subject.OU = D7HJ5TFYCU status=-67050`.
- **Workaround:** test on a Mac that never had the official app, or after `sudo sfltool resetbtm` (this resets every app's login items).

## Files in Play

| File | Why It Matters |
|------|---------------|
| `Packages/OSMatesCore/Sources/OSMatesDomain/MachineImage.swift` | `ImageIdentity`, `PushedSnapshot`, `SnapshotPushRequest`, `SnapshotPullResult`, `forImage(of:)`, `pulledMachine`, new `ImageTransferProblem` cases |
| `Packages/OSMatesCore/Sources/OSMatesDomain/Snapshot.swift` | `SnapshotOrigin.pulled(reference:digest:)`, hand-written Codable |
| `Packages/OSMatesCore/Sources/OSMatesDomain/Job.swift` | `.pushSnapshot` / `.pullSnapshot` / `.pulledSnapshot` |
| `Packages/OSMatesCore/Sources/OSMatesApplication/UseCases/MachineImages.swift` | shared `send` / `fetch` / `receive` |
| `Packages/OSMatesCore/Sources/OSMatesApplication/UseCases/MachineImages+Snapshots.swift` | push/pull use case, supervisor turns, identifier reservation |
| `Packages/OSMatesCore/Sources/OSMatesStorage/FileMachineImageFiles.swift` | `openSnapshot`, staged snapshot pull (`pull.json` mark, clone, punch) |
| `Packages/OSMatesCore/Sources/OSMatesApplication/Ports/ImageRegistry.swift` | `MachineImageFiles` protocol additions |
| `OSMatesCLI/SnapshotCommand.swift` | `Push` / `Pull` live in `extension SnapshotCommand`, **not** inside `enum Snapshots` |
| `Packages/OSMatesKit/Sources/OSMatesTesting/FakeMachineImageFiles.swift` | fake for the new protocol methods |
| `Packages/OSMatesKit/Tests/OSMatesImagesTests/SnapshotImagesTests.swift` | two-fake-Mac scenario tests; model new tests on it |
| `docs/adr/0260-snapshots-through-oci-registries.md` | spec; points 10–13 are the app part |

## What Has Been Tried (and Why It Failed)

### Swapping the daemon to the debug build on a Mac that has the official app
- **What:** unregister the official daemon, run `lsregister -f` on the debug app, then `--register-daemon`. Also tried `lsregister -u` on the official app.
- **Why it failed:** the BTM team pin described above, which LaunchServices commands do not clear. The official daemon was restored afterwards and works.

### CLI `Push`/`Pull` defined inside `enum Snapshots`
- **Why it failed:** they were out of scope for `subcommands` ("Cannot find 'Push' in scope"). `swift build` of the packages does **not** compile the CLI, so only `make build` catches errors there.

### Xcode GUI signing errors ("No Account for Team")
- **Cause:** Xcode → Accounts was missing the Apple ID. Use `make build` in Terminal, or sign in to Xcode.

## Current Best Theory

The core flow is correct according to the tests. The remaining risk is whether Windows keeps its activation, PIN and BitLocker when it gets the same SMBIOS UUID + MAC + TPM state on another Mac. Only the real test answers that. The app UI should follow the approved plan, reusing existing patterns.

## Next Steps

1. **Set up the new Mac.**
   - Check out this branch.
   - Create `Configs/Local.xcconfig` with `DEVELOPMENT_TEAM = 46QAU3MNBB` and `OSMATES_WORKER_ENTITLEMENTS = OSMatesWorker/OSMatesWorkerWithoutUSB.entitlements`.
   - Run `make build`, then `.build/xcode/Build/Products/Debug/OSMates.app/Contents/MacOS/OSMates --register-daemon`.
   - Push needs Pro: set `TestEdition` as described in `docs/development/building.md` (Editions).
   - Use a private ghcr.io repository and run `docker login ghcr.io`.
2. **Two-Mac test.**
   - **On A:** prepare a Windows machine with a Microsoft account, PIN and BitLocker, and record `slmgr /xpr`, `manage-bde -status C:` and the UUID. Then `snapshot create win --name s1` and `snapshot push win s1 ghcr.io/<user>/win:1`.
   - **On B:** `snapshot pull ghcr.io/<user>/win:1`. This should create the machine with the same id/MAC. Boot it and check activation, PIN and BitLocker.
   - **On B:** make changes, then `snapshot create … --name s2` and `snapshot push … :2`.
   - **On A:** `snapshot pull …:2`. Only the changed chunks should download, and the result is a `pulled` snapshot. Revert to it, boot, and check again.
   - **Never run the machine on both Macs at once.** Record the chunk counts from each pull.
3. **App UI, push (ADR point 10).**
   - Add `OSMatesPresentation/PushSnapshotModel.swift`, modelled on `UpdateMacOSModel`. It uses `jobs.startJob(.pushSnapshot)` and the `MachineCreatorModel.Logins` closure.
   - Add `OSMatesInterface/Snapshots/PushSnapshotSheet.swift`, modelled on `UpdateMacOSSheet`. Gate it with `EditionRequirementView` on `.templatePush`.
   - Add a "Push to Registry…" item to the context menu in `SnapshotsTable.swift`. It is disabled for macOS, with the reason as tooltip; this needs a new `help` field on `ListingTable.MenuItem`.
   - Add "Push Snapshot to Registry…" to the Machine menu in `LibraryCommands.swift`, through a `selectedSnapshot` focused value.
   - Remember the last reference per machine in a new `LastPushedReferences`, modelled on `MachineSettingsMemory`.
4. **App UI, pull (ADR point 11).**
   - Add `PullImageModel` and `OSMatesInterface/Library/PullImageSheet.swift`, with a File menu item "Pull from Registry…".
   - **Snapshot result:** select the snapshot and offer Revert….
   - **Machine result:** select the new machine with `LibraryModel.madeFromTemplate(details, starts: false)`.
5. **New Machine (ADR point 12).**
   - Add `OrganizationImage.snapshotOf` with `isPullable == false`.
   - `OrganizationImages.swift` reads `layout.config.identity`.
   - `CreatorWords` shows "A snapshot of <machine>" or "A machine from another Mac".
6. **Tests.** Presentation tests (`PushSnapshotModelTests`, `PullImageModelTests`), `OrganizationImagesTests`, and UI tests `OSMatesUITests/SnapshotRegistryUITests.swift` (no real registry).
7. **Docs.** Run `make docs-reference`, add an Added entry to `docs/releases/0.8.0.md`, and run `make test`.
8. **Commits.** Use `feat: push and pull snapshots from the app` and `docs: regenerate the reference and note snapshot push and pull in 0.8.0`.

## Key Constraints

- **Commits:**
  - Conventional Commits in English, no agent attribution of any kind.
  - Separate commits per concern.
  - Commit or push only when the user asks.
- **Comments:** one line, why-only.
- **Language:** plans and explanations to the user are in Vietnamese; code and identifiers are in English.
- **Identity:** comes from the image, and login is Docker's (`docker login`). The user explicitly asked about account-based identity, and the ADR settles it: no account.
- **Do not commit these build/Xcode side effects:**
  - `OSMates.xcodeproj/project.pbxproj`
  - `Package.resolved`
  - `OSMates/AppShortcuts.xcstrings`, `OSMates/Localizable.xcstrings`
  - the `*.entitlements` changes (an Xcode-added `checked-allocations.enforce-checked-pointer-arithmetic-overflow` key)
- **ADR status:** stays `proposed` until the two-Mac results are in.
- **`HANDOFF.md`:** committed on purpose so it travels to the other Mac. Delete it in a follow-up commit before opening the PR.

## Memory Pointers

- Searches worth re-running: `ADR-0260 snapshot push pull`, `BTM osmatesd Operation not permitted`
