import Foundation
import XCTest
@testable import MacSyncCore

/// Additional checklist scenarios. All paths are isolated disposable fixtures.
/// A Samba runner is not a Windows Server 2016 or VPN performance validation.
final class ChecklistCompletionTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let source: URL
        let target: URL
        let raw: URL
        let path: String
        let map: MountedFolderMapping
        let engine: StageTransferEngine
    }
    private func withFixture(smb: Bool = false, _ body: (Fixture, LocalInventory, ChangeJournal) throws -> Void) throws {
        let fm = FileManager.default
        let name = "macsync-ci-checklist-" + UUID().uuidString
        let base = fm.temporaryDirectory.appendingPathComponent(name).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let source = base.appendingPathComponent("source")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let target: URL, raw: URL, engine: StageTransferEngine
        if smb {
            let env = ProcessInfo.processInfo.environment
            guard env["MACSYNC_V0192_REQUIRE_SMB"] == "1" else { throw XCTSkip("Disposable SMB fixture opt-in") }
            guard env["MACSYNC_TEST_SMB_HOST"] == "127.0.0.1", env["MACSYNC_TEST_SMB_SHARE"] == "MacSyncCI" else {
                XCTFail("Unexpected SMB fixture"); return
            }
            let mount = URL(fileURLWithPath: try XCTUnwrap(env["MACSYNC_TEST_SMB_MOUNT"]))
            let binding = try DirectoryBinding.read(mount)
            guard binding.volume.fileSystem.lowercased() == "smbfs", binding.volume.isStrongIdentity else {
                XCTFail("Genuine SMB mount required"); return
            }
            let fixture = URL(fileURLWithPath: try XCTUnwrap(env["MACSYNC_TEST_SMB_ROOT"]))
            let rawPath = try String(contentsOf: fixture.appendingPathComponent("share-path"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawPath.hasPrefix("/private/tmp/macsync-ci-share.") else { XCTFail("Unexpected disposable root"); return }
            target = mount.appendingPathComponent(name)
            raw = URL(fileURLWithPath: rawPath).appendingPathComponent(name)
            let helper = URL(fileURLWithPath: try XCTUnwrap(env["MACSYNC_TEST_RCLONE"]))
            XCTAssertTrue(fm.isExecutableFile(atPath: helper.path))
            engine = .rcloneDirect(helper)
        } else {
            target = base.appendingPathComponent("target")
            raw = target
            engine = .native
        }
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        defer { if smb { try? fm.removeItem(at: raw) } }
        let path = base.appendingPathComponent("state.sqlite").path
        let inventory = try LocalInventory(path: path), journal = try ChangeJournal(path: path)
        inventory.experimentalSourceNameLineage = false
        inventory.experimentalLineageQueueProtection = false
        inventory.experimentalSelectiveNameExceptions = true
        journal.experimentalSourceNameLineage = false
        _ = try inventory.reconcile(rootID: "photos", root: source, origin: .initialInventory)
        let map = try MountedFolderMapping(rootID: "photos", source: source, target: target)
        try journal.verifyDirectoryBindings([map], allowNewTarget: true)
        try body(Fixture(base: base, source: source, target: target, raw: raw, path: path, map: map, engine: engine), inventory, journal)
    }
    private func put(_ url: URL, _ bytes: Data, version: Int = 0) throws {
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(version * 10))], ofItemAtPath: url.path)
    }
    private func worker(_ f: Fixture, _ j: ChangeJournal) throws -> MountedFolderCopyWorker {
        try MountedFolderCopyWorker(journal: j, log: SyncActivityLog(path: f.path), mappings: [f.map],
                                    minimumStableAge: 0, stageEngine: f.engine)
    }
    private func mirror(_ f: Fixture, _ j: ChangeJournal, _ consent: MirrorAuthorization) throws -> MirrorDeletionWorker {
        try MirrorDeletionWorker(journal: j, manifest: RecoveryManifest(path: f.path), log: SyncActivityLog(path: f.path),
            mappings: [f.map], policy: MirrorDeletionPolicy(enabled: true, recoveryEnabled: false, retentionDays: nil),
            authorization: consent, transferEngine: f.engine)
    }
    private func cleanAudit(_ f: Fixture, _ j: ChangeJournal) throws {
        let report = try ArchiveAudit(journal: j, mappings: [f.map]).run(mode: .quick, repair: true)
        XCTAssertEqual(report.bytesRead, 0)
        XCTAssertTrue(report.findings.allSatisfy { $0.kind == .matching })
        XCTAssertTrue(try j.pending().isEmpty)
    }

    // Checklist 2, 6, 7, 14, 59: exact bytes after expansion and truncation.
    func testEmptyDirectoryAndGrowingShrinkingOverwrite() throws {
        try withFixture { f, inv, j in
            let fm = FileManager.default
            try fm.createDirectory(at: f.source.appendingPathComponent("empty"), withIntermediateDirectories: false)
            let src = f.source.appendingPathComponent("photo.psd"), dst = f.target.appendingPathComponent("photo.psd")
            let copy = try worker(f, j)
            for (n, size) in [1024, 3 * 1024 * 1024, 127].enumerated() {
                let payload = Data(repeating: UInt8(n + 11), count: size)
                try put(src, payload, version: n)
                _ = try inv.reconcile(rootID: "photos", root: f.source)
                let result = try copy.runCycle(enabled: true)
                XCTAssertEqual(result.failed, 0)
                XCTAssertEqual(result.deferred, 0)
                XCTAssertEqual(try Data(contentsOf: dst), payload)
                try cleanAudit(f, j)
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.target.appendingPathComponent("empty").path), [])
            XCTAssertEqual(try copy.runCycle(enabled: true).copied, 0)
        }
    }

    // Checklist 16: case-only spelling, not mere case-insensitive lookup.
    // If unsupported, report failure rather than accepting an alias.
    private func caseOnly(smb: Bool, requireExactSpelling: Bool = true) throws {
        try withFixture(smb: smb) { f, inv, j in
            let fm = FileManager.default
            let original = f.source.appendingPathComponent("Photo.jpg")
            let temporary = f.source.appendingPathComponent("intermediate.jpg")
            let corrected = f.source.appendingPathComponent("photo.jpg")
            let payload = Data([13, 42, 91])
            try put(original, payload)
            _ = try inv.reconcile(rootID: "photos", root: f.source)
            let copy = try worker(f, j)
            XCTAssertEqual(try copy.runCycle(enabled: true).failed, 0)
            try cleanAudit(f, j)
            let consent = try MirrorAuthorization.capture(journal: j, mappings: [f.map])
            try fm.moveItem(at: original, to: temporary)
            try fm.moveItem(at: temporary, to: corrected)
            _ = try inv.reconcile(rootID: "photos", root: f.source, eventID: 1)
            _ = try copy.runCycle(enabled: true)
            _ = try ArchiveAudit(journal: j, mappings: [f.map]).run(mode: .quick, repair: true)
            _ = try mirror(f, j, consent).runCycle()
            let names = try fm.contentsOfDirectory(atPath: f.raw.path).filter { !$0.hasPrefix(".macsync-") }
            // Exact spelling is a deferred feature, data safety is not.
            // Inspect the actual backing directory, never just an alias.
            XCTAssertFalse(names.isEmpty, "A case-only rename must retain the server data")
            XCTAssertEqual(try Data(contentsOf: corrected), payload)
            for name in names {
                XCTAssertTrue(name == "Photo.jpg" || name == "photo.jpg", name)
                XCTAssertEqual(try Data(contentsOf: f.raw.appendingPathComponent(name)), payload)
            }
            if requireExactSpelling {
                XCTAssertEqual(names, ["photo.jpg"], "Case-only rename must preserve exact spelling")
                try cleanAudit(f, j)
            } else {
                // A later mirror cycle and reopening the journal must
                // also retain the only copy when an alias is unresolved.
                let reopened=try ChangeJournal(path:f.path)
                _=try worker(f,reopened).runCycle(enabled:true)
                _=try mirror(f,reopened,consent).runCycle()
                let remaining=try fm.contentsOfDirectory(atPath:f.raw.path).filter{ !$0.hasPrefix(".macsync-") }
                XCTAssertFalse(remaining.isEmpty)
                for name in remaining {
                    XCTAssertTrue(name=="Photo.jpg" || name=="photo.jpg")
                    XCTAssertEqual(try Data(contentsOf:f.raw.appendingPathComponent(name)),payload)
                }
                XCTAssertEqual(try Data(contentsOf:corrected),payload)
            }
        }
    }
    func testCaseOnlyRenameLocal() throws { try caseOnly(smb: false) }
    func testCaseOnlyRenameSMB() throws { try caseOnly(smb: true) }
    func testCaseOnlyDataSafetyLocal() throws { try caseOnly(smb: false, requireExactSpelling: false) }
    func testCaseOnlyDataSafetySMB() throws { try caseOnly(smb: true, requireExactSpelling: false) }

    // Checklist 65: rename parent at a real stage checkpoint while overwriting.
    func testRenameDuringTransferPreservesOldCopyUntilNewCopy() throws {
        try withFixture { f, inv, j in
            let fm = FileManager.default
            let original = f.source.appendingPathComponent("original")
            let moved = f.source.appendingPathComponent("moved")
            try fm.createDirectory(at: original, withIntermediateDirectories: false)
            let src = original.appendingPathComponent("child.psd")
            let old = Data([1, 2, 3]), new = Data(repeating: 9, count: 65536)
            try put(src, old)
            _ = try inv.reconcile(rootID: "photos", root: f.source)
            let copy = try worker(f, j)
            XCTAssertEqual(try copy.runCycle(enabled: true).failed, 0)
            try cleanAudit(f, j)
            let consent = try MirrorAuthorization.capture(journal: j, mappings: [f.map])
            try put(src, new, version: 1)
            _ = try inv.reconcile(rootID: "photos", root: f.source, eventID: 1)
            var renamed = false
            copy.checkpoint = { phase, _ in
                if phase == .afterStageCopy && !renamed {
                    renamed = true
                    try fm.moveItem(at: original, to: moved)
                    _ = try inv.reconcile(rootID: "photos", root: f.source, eventID: 2)
                }
            }
            _ = try copy.runCycle(enabled: true)
            XCTAssertTrue(renamed)
            _ = try mirror(f, j, consent).runCycle()
            XCTAssertEqual(try Data(contentsOf: f.target.appendingPathComponent("original/child.psd")), old)
            let resumed = try worker(f, ChangeJournal(path: f.path))
            _ = try resumed.runCycle(enabled: true)
            XCTAssertEqual(try Data(contentsOf: f.target.appendingPathComponent("moved/child.psd")), new)
            _ = try ArchiveAudit(journal: j, mappings: [f.map]).run(mode: .quick, repair: true)
            _ = try mirror(f, j, consent).runCycle()
            XCTAssertEqual(try Data(contentsOf: f.target.appendingPathComponent("moved/child.psd")), new)
            XCTAssertFalse(fm.fileExists(atPath: f.target.appendingPathComponent("original").path))
            try cleanAudit(f, j)
        }
    }

    // Checklist 81–83: real byte sizes and Rclone over an actual SMB mount.
    // These are synthetic bytes, not real image formats or a VPN throughput test.
    func testRepresentativeSizeTransfersSMB() throws {
        try withFixture(smb: true) { f, inv, j in
            let fm = FileManager.default
            let sizes = [("a.jpg", 2_000_000), ("b.png", 3_000_000), ("c.jpg", 2_500_000), ("d.png", 3_000_000)]
                + (0..<4).map { ("raw-\($0).dng", 25_000_000) } + [("edited.psd", 50_000_000)]
            var expected: Int64 = 0
            for folder in 0..<2 {
                let dir = f.source.appendingPathComponent("album-\(folder)")
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                for (i, spec) in sizes.enumerated() {
                    let bytes = Data(repeating: UInt8(folder * 20 + i + 1), count: spec.1)
                    try put(dir.appendingPathComponent(spec.0), bytes)
                    expected += Int64(spec.1)
                }
            }
            _ = try inv.reconcile(rootID: "photos", root: f.source)
            let result = try worker(f, j).runCycle(enabled: true)
            XCTAssertEqual(result.failed, 0)
            XCTAssertEqual(result.deferred, 0)
            XCTAssertEqual(result.bytes, expected)
            for folder in 0..<2 {
                for (name, _) in sizes {
                    let path = "album-\(folder)/\(name)"
                    XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent(path)),
                                   try Data(contentsOf: f.raw.appendingPathComponent(path)), path)
                }
            }
            try cleanAudit(f, j)
            print("CHECKLIST_SMB_SIZES folders=2 files=18 bytes=\(expected)")
        }
    }

    // Checklist 78: deny writes in a disposable Samba backing directory,
    // verify old destination data and pending queue, restore and retry.
    func testSMBReadOnlyDirectoryPreservesOldFileAndRetries() throws {
        try withFixture(smb: true) { f, inv, j in
            let fm = FileManager.default
            let src = f.source.appendingPathComponent("photo.psd")
            let dst = f.raw.appendingPathComponent("photo.psd")
            let old = Data([7, 8, 9]), new = Data(repeating: 21, count: 131072)
            try put(src, old)
            _ = try inv.reconcile(rootID: "photos", root: f.source)
            let copy = try worker(f, j)
            XCTAssertEqual(try copy.runCycle(enabled: true).failed, 0)
            try cleanAudit(f, j)
            try put(src, new, version: 1)
            _ = try inv.reconcile(rootID: "photos", root: f.source)
            let permissions = try fm.attributesOfItem(atPath: f.raw.path)[.posixPermissions]
            let previous = try XCTUnwrap(permissions as? NSNumber)
            defer { try? fm.setAttributes([.posixPermissions: previous], ofItemAtPath: f.raw.path) }
            try fm.setAttributes([.posixPermissions: 0o550], ofItemAtPath: f.raw.path)
            let blocked = try copy.runCycle(enabled: true)
            XCTAssertEqual(blocked.copied, 0)
            XCTAssertEqual(try Data(contentsOf: dst), old)
            XCTAssertFalse(try j.pending().isEmpty)
            try fm.setAttributes([.posixPermissions: previous], ofItemAtPath: f.raw.path)
            try j.clearUploadRetries()
            let retried = try worker(f, ChangeJournal(path: f.path)).runCycle(enabled: true)
            XCTAssertEqual(retried.failed, 0)
            XCTAssertEqual(try Data(contentsOf: dst), new)
            try cleanAudit(f, j)
        }
    }
}
