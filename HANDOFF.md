# Handoff

> Generated: 2026-12-17
> Project: osmates (branch `feat/snapshots-through-registries`)
> Session summary: Implemented the core of ADR-0260 (`osmates snapshot push|pull` through OCI registries). The app UI and docs are still to do, and the feature still needs a real two-Mac test.

## ⚠️ Update 2026-12-17: the maintainer changed direction (read this first)

Maintainer `datlechin` replied on https://github.com/osmates/osmates/issues/623. Re-read it with:

```sh
gh api repos/osmates/osmates/issues/623/comments --jq '.[] | "\(.user.login) \(.created_at)\n\(.body)\n---"'
```

- **Registry transport dropped.** The 11:48 comment says even a "refuse a push when the tag moved" guard races, because the OCI distribution-spec has no conditional manifest PUT (opencontainers/distribution-spec#250).
- **The maintainer writes the new ADR.** It covers:
  - an exclusive move through a lease (the other Mac can't start the machine until it is released or taken over);
  - the lease and chunks in a user-owned S3-compatible bucket (`If-Match` / `If-None-Match`);
  - everything encrypted on the Mac (TPM state included), with keys wrapped to each Mac's Secure Enclave plus a recovery key;
  - smaller compressed chunks, and the receiver keeps the last checkpoint's index instead of hashing its disk.
  - Registries stay for templates only.
- **So this branch will not merge as is.**
  - **Stop:** do not build the app UI (Next Steps 3–8 below are on hold) and do not open a PR.
  - **Keep:** use the branch as a working tool to *measure*.
  - **Reusable in the new design:** `SnapshotOrigin.pulled`, `pulledMachine` (keeps id + MAC), and the staging and punch logic.
  - **Gap to fix if this code is reused:** `openSnapshot` must also send `machine-identifier.bin` (`Snapshot.swift:393`). Without it, a Linux VZ machine gets a new identifier on the other Mac.
- **Earlier review points (10:34)**, in case they still apply:
  - warn loudly when the pushed manifest can be read without credentials;
  - a new machine has no Keychain password, so remove any leftover item under that identifier first (ADR-0117 point 9) and require `vm password` before `vm sign-in`.

### What the maintainer asked the user to measure (the real work now)

1. **Two Macs with different chip generations.** Identical Macs prove little: ID_AA64 registers and caches follow the Mac (ADR-0096 point 5).
   - Check that these survive: Windows activation, Hello PIN, Microsoft account, and BitLocker unlocking without its recovery key.
   - Also record the bytes each round sends.
   - Use this branch's `snapshot push|pull` (scenario in Next Steps 2).
2. **Daily disk churn** (comment of 12:07). Run the maintainer's `disk_churn.py` after each working day for about 3 weeks, through Patch Tuesday on 2027-01-12. At the end, post the lines of `state/summaries.jsonl` to #623.
   - **Get the script.** Copy it verbatim from the `<details>` block of that comment into its own folder, e.g. `~/disk-churn/disk_churn.py`.
     - It was reviewed as safe: it opens the disk read-only, refuses anything that isn't a regular file, uses `F_NOCACHE` and the standard library only, and writes only to `state/` beside the script.
   - **Run it each evening**, with Windows shut down first:
     ```sh
     O=/Applications/OSMates.app/Contents/Helpers/osmates   # osmates is not on PATH on the work Mac
     BUNDLE=$("$O" vm info "Windows 11" --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["bundle"])')
     python3 -I ~/disk-churn/disk_churn.py "$BUNDLE/disk.img" --compress [--note "Windows Update"]
     ```
     - Verified on the work Mac: `vm info --json` has a `bundle` key, the bundle ends in `.osmate` (which the script's regex expects), and the machine is named `Windows 11` (64 GiB disk).
     - To keep the machine running, take a snapshot, run the script on `$BUNDLE/snapshots/<id>/disk.img`, then delete the snapshot.
   - **Add `--note`** on days with Windows Update, Optimize Drives or a big install.
   - **Report once:** the Windows build, whether Fast Startup and System Restore are on, and the sizes of `hiberfil.sys` and `pagefile.sys`.
   - **Never post the `.idx` files** in `state/`: they hold a hash of every 64 KiB block.
   - **Use one Mac for this.** `state/` lives on whichever Mac runs the script, so the work Mac with `Windows 11` makes sense.
3. **Offered but not done:**
   - a `~/disk-churn/run.sh` wrapper with the CLI path and machine name pre-filled;
   - a reply on #623 accepting the measurements. Draft it, and post it only after the user approves.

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
