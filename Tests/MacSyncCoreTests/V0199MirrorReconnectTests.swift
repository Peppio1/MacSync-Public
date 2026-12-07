import Foundation
import XCTest
@testable import MacSyncCore

/// Regression probes for v0.19.9. No production authorization
/// is altered; synthetic serialized stamps are used only inside disposable tests.
final class V0199MirrorReconnectTests: XCTestCase {
    private let fm = FileManager.default

    private func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func prepare(_ source: URL, _ target: URL, _ db: String) throws -> (ChangeJournal, MountedFolderMapping, MirrorAuthorization) {
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        for name in ["old.jpg", "keep.jpg"] {
            let bytes = Data(name.utf8)
            try bytes.write(to: source.appendingPathComponent(name))
            try bytes.write(to: target.appendingPathComponent(name))
        }
        let inventory = try LocalInventory(path: db)
        let journal = try ChangeJournal(path: db)
        _ = try inventory.reconcile(rootID: "photos", root: source)
        for job in try journal.pendingUploads(limit: 1000) { try journal.markCompleted(id: job.id) }
        let map = try MountedFolderMapping(rootID: "photos", source: source, target: target)
        try journal.verifyDirectoryBindings([map], allowNewTarget: true)
        let auth = try MirrorAuthorization.capture(journal: journal, mappings: [map])
        return (journal, map, auth)
    }

    private func queueChanges(_ source: URL, _ db: String) throws {
        try fm.removeItem(at: source.appendingPathComponent("old.jpg"))
        try Data("new image".utf8).write(to: source.appendingPathComponent("new.jpg"))
        _ = try LocalInventory(path: db).reconcile(rootID: "photos", root: source)
    }

    private func worker(_ db: String, _ map: MountedFolderMapping, _ auth: MirrorAuthorization) throws -> MirrorDeletionWorker {
        try MirrorDeletionWorker(journal: ChangeJournal(path: db), manifest: RecoveryManifest(path: db),
            log: SyncActivityLog(path: db), mappings: [map],
            policy: MirrorDeletionPolicy(enabled: true, recoveryEnabled: false, retentionDays: nil),
            authorization: auth)
    }

    func testSyntheticStaleTargetDeviceReproducesReportCodeAndPreservesMixedQueue() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("macsync-v0199-" + UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let source = base.appendingPathComponent("source"), target = base.appendingPathComponent("target")
        let db = base.appendingPathComponent("state.sqlite").path
        let (journal, map, auth) = try prepare(source, target, db)
        try queueChanges(source, db)
        let pending = try journal.pending()
        XCTAssertTrue(pending.contains { $0.kind == .upsert })
        XCTAssertTrue(pending.contains { $0.kind == .delete })
        try journal.verifyDirectoryBindings([map])
        try worker(db, map, auth).verifyBeforeSynchronization()

        // Model a stale per-consent target device stamp without replacing any
        // directory or changing the durable logical binding.
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(auth)) as? [String: Any])
        var roots = try XCTUnwrap(payload["roots"] as? [String: Any])
        var root = try XCTUnwrap(roots["photos"] as? [String: Any])
        var identity = try XCTUnwrap(root["identity"] as? [String: Any])
        let device = try XCTUnwrap(identity["targetDevice"] as? NSNumber).uint64Value
        identity["targetDevice"] = NSNumber(value: device ^ 1)
        root["identity"] = identity
        roots["photos"] = root
        payload["roots"] = roots
        let stale = try JSONDecoder().decode(MirrorAuthorization.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertThrowsError(try worker(db, map, stale)) { error in
            guard let failure = error as? MirrorDeletionFailure, case .sourceChanged = failure else {
                XCTFail("Unexpected error: " + SyncDiagnostic.describe(error)); return
            }
            XCTAssertEqual((error as NSError).code, 4)
            XCTAssertTrue(SyncDiagnostic.describe(error).contains("La sorgente non corrisponde più all'inventario"))
            print("V0199_NATIVE_STALE_DEVICE remains_blocked=true diagnostic=true")
        }
        XCTAssertEqual(try journal.pending(), pending)
        XCTAssertFalse(fm.fileExists(atPath: target.appendingPathComponent("new.jpg").path))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("old.jpg")), Data("old.jpg".utf8))
    }

    func testReplacementDirectoryStillRejectedByDurableBindingAndConsent() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("macsync-v0199-" + UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let source = base.appendingPathComponent("source"), target = base.appendingPathComponent("target")
        let db = base.appendingPathComponent("state.sqlite").path
        let (journal, _, auth) = try prepare(source, target, db)
        try queueChanges(source, db)
        let pending = try journal.pending()
        try fm.moveItem(at: target, to: base.appendingPathComponent("original"))
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("unrelated".utf8).write(to: target.appendingPathComponent("old.jpg"))
        let replacement = try MountedFolderMapping(rootID: "photos", source: source, target: target)
        XCTAssertThrowsError(try journal.verifyDirectoryBindings([replacement]))
        XCTAssertThrowsError(try worker(db, replacement, auth))
        XCTAssertEqual(try journal.pending(), pending)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("old.jpg")), Data("unrelated".utf8))
        print("V0199_REPLACEMENT durable_binding=blocked mirror=blocked")
    }

    func testCopyOnlyForStaleCutoffNeverPermitsDeletionOrIgnoresSafetyLocks() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("macsync-v0199-" + UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let source = base.appendingPathComponent("source"), target = base.appendingPathComponent("target")
        let db = base.appendingPathComponent("state.sqlite").path
        let (journal, map, auth) = try prepare(source, target, db)
        try queueChanges(source, db)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(auth)) as? [String: Any])
        payload["cutoff"] = NSNumber(value: try journal.queueSequence() + 100)
        let stale = try JSONDecoder().decode(MirrorAuthorization.self, from: JSONSerialization.data(withJSONObject: payload))
        do {
            _ = try worker(db, map, stale)
            XCTFail("Stale deletion cutoff must reject mirror initialization")
        } catch {
            let permitsCopies = try stale.permitsCopyOnlyAfterPreflightFailure(error, journal:journal, mappings:[map])
            XCTAssertTrue(permitsCopies)
        }
        XCTAssertFalse(try stale.permitsCopyOnlyAfterPreflightFailure(MirrorDeletionFailure.sourceChanged, journal:journal,mappings:[map]))
        try journal.latchMirrorBlock("test safety lock")
        XCTAssertFalse(try stale.permitsCopyOnlyAfterPreflightFailure(MirrorDeletionFailure.noBaseline, journal:journal,mappings:[map]))
        try journal.clearMirrorBlock()
        let foreign = try ChangeJournal(path:base.appendingPathComponent("foreign.sqlite").path)
        XCTAssertFalse(try stale.permitsCopyOnlyAfterPreflightFailure(MirrorDeletionFailure.noBaseline, journal:foreign,mappings:[map]))
        let copy = try MountedFolderCopyWorker(journal:journal,log:SyncActivityLog(path:db),
                                               mappings:[map],minimumStableAge:0)
        let result = try copy.runCycle(enabled:true)
        XCTAssertEqual(result.failed,0)
        XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("new.jpg")),Data("new image".utf8))
        XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("old.jpg")),Data("old.jpg".utf8))
        XCTAssertTrue(try journal.pending().contains{$0.kind == .delete && $0.relativePath == "old.jpg"})
        XCTAssertThrowsError(try worker(db,map,stale))
        try fm.moveItem(at:target,to:base.appendingPathComponent("previous"))
        try fm.createDirectory(at:target,withIntermediateDirectories:false)
        let replacement=try MountedFolderMapping(rootID:"photos",source:source,target:target)
        XCTAssertThrowsError(try stale.permitsCopyOnlyAfterPreflightFailure(MirrorDeletionFailure.noBaseline,journal:journal,mappings:[replacement]))
        print("V0199_COPY_ONLY stale_cutoff=true original_preserved=true latch_and_replacement_blocked=true")
    }

    func testActualSMBRemountWithPersistentMirrorAndMixedQueue() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MACSYNC_V0199_REMOUNT"] == "1" else { throw XCTSkip("Disposable SMB remount opt-in") }
        guard env["MACSYNC_TEST_SMB_HOST"] == "127.0.0.1", env["MACSYNC_TEST_SMB_SHARE"] == "MacSyncCI" else {
            XCTFail("Unexpected SMB fixture"); return
        }
        let mount = URL(fileURLWithPath: try XCTUnwrap(env["MACSYNC_TEST_SMB_MOUNT"]))
        let fixture = URL(fileURLWithPath: try XCTUnwrap(env["MACSYNC_TEST_SMB_ROOT"]))
        guard mount.path == fixture.appendingPathComponent("mounted").path,
              fixture.lastPathComponent == "macsync-smb-fixture",
              fixture.path.hasPrefix(try XCTUnwrap(env["RUNNER_TEMP"]) + "/") else {
            XCTFail("Unexpected fixture mount"); return
        }
        let rawPath = try String(contentsOf: fixture.appendingPathComponent("share-path"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawPath.hasPrefix("/private/tmp/macsync-ci-share.") else { XCTFail("Unexpected disposable root"); return }
        let name = "macsync-v0199-" + UUID().uuidString
        let base = fm.temporaryDirectory.appendingPathComponent(name).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let source = base.appendingPathComponent("source"), target = mount.appendingPathComponent(name)
        let raw = URL(fileURLWithPath: rawPath).appendingPathComponent(name)
        let db = base.appendingPathComponent("state.sqlite").path
        let (journal, map, auth) = try prepare(source, target, db)
        XCTAssertEqual(map.targetVolume.fileSystem.lowercased(), "smbfs")
        let encoded = try JSONEncoder().encode(auth)
        let previous = try DirectoryBinding.read(target)
        try worker(db, map, auth).verifyBeforeSynchronization()
        XCTAssertEqual(try run("/sbin/umount", [mount.path]), 0)
        XCTAssertThrowsError(try map.verify())
        try queueChanges(source, db)
        let pending = try journal.pending()
        XCTAssertTrue(pending.contains { $0.kind == .upsert })
        XCTAssertTrue(pending.contains { $0.kind == .delete })
        let authText = try String(contentsOf: fixture.appendingPathComponent("smbclient-auth"), encoding: .utf8)
        let fields = authText.split(separator: "\n").map(String.init)
        let user = try XCTUnwrap(fields.first { $0.hasPrefix("username = ") }).dropFirst("username = ".count)
        let password = try XCTUnwrap(fields.first { $0.hasPrefix("password = ") }).dropFirst("password = ".count)
        let first = try run("/sbin/mount_smbfs", ["-f", "0666", "-d", "0777", "-N", "//\(user)@127.0.0.1/MacSyncCI", mount.path])
        if first != 0 {
            XCTAssertEqual(try run("/sbin/mount_smbfs", ["-f", "0666", "-d", "0777", "//\(user):\(password)@127.0.0.1/MacSyncCI", mount.path]), 0)
        }
        let reopened = try MountedFolderMapping(rootID: "photos", source: source, target: target)
        let current = try DirectoryBinding.read(target)
        let sameRemote = current.isSameObjectAfterSMBRemount(as: previous)
        let exactBinding = current == previous
        let persisted = try JSONDecoder().decode(MirrorAuthorization.self, from: encoded)
        var bindingError = "none", mirrorError = "none"
        do { try journal.verifyDirectoryBindings([reopened]) }
        catch { bindingError = SyncDiagnostic.describe(error) }
        // This read-only mirror preflight is probed separately to identify
        // whether it also fails even when the ordinary binding is valid.
        do { try worker(db, reopened, persisted).verifyBeforeSynchronization() }
        catch { mirrorError = SyncDiagnostic.describe(error) }
        print("V0199_REAL_REMOUNT same_remote=\(sameRemote) exact_binding=\(exactBinding) binding=\(bindingError) mirror=\(mirrorError)")
        XCTAssertEqual(try journal.pending(), pending)
        XCTAssertFalse(fm.fileExists(atPath: raw.appendingPathComponent("new.jpg").path))
        XCTAssertEqual(try Data(contentsOf: raw.appendingPathComponent("old.jpg")), Data("old.jpg".utf8))
        XCTAssertTrue(exactBinding, "Same-path fixture must preserve the durable identity")
        XCTAssertEqual(bindingError, "none")
        XCTAssertEqual(mirrorError, "none")
        // Deterministic stale-device test even when the runner reuses st_dev.
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var roots = try XCTUnwrap(payload["roots"] as? [String: Any])
        var root = try XCTUnwrap(roots["photos"] as? [String: Any])
        var identity = try XCTUnwrap(root["identity"] as? [String: Any])
        let device = try XCTUnwrap(identity["targetDevice"] as? NSNumber).uint64Value
        identity["targetDevice"] = NSNumber(value: device ^ 0x40000000)
        root["identity"] = identity
        roots["photos"] = root
        payload["roots"] = roots
        let stale = try JSONDecoder().decode(MirrorAuthorization.self, from: JSONSerialization.data(withJSONObject: payload))
        let resumed = try worker(db, reopened, stale)
        try resumed.verifyBeforeSynchronization()
        XCTAssertEqual(stale.queuePreviewCutoff, auth.queuePreviewCutoff)
        // A stale target inode must never be treated like a mount device change.
        let inode = try XCTUnwrap(identity["targetInode"] as? NSNumber).uint64Value
        identity["targetInode"] = NSNumber(value: inode ^ 1)
        root["identity"] = identity
        roots["photos"] = root
        payload["roots"] = roots
        let wrongInode = try JSONDecoder().decode(MirrorAuthorization.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertThrowsError(try worker(db, reopened, wrongInode))
        XCTAssertEqual(try journal.pending(), pending)
        let helper = URL(fileURLWithPath: try XCTUnwrap(env["MACSYNC_TEST_RCLONE"]))
        let copy = try MountedFolderCopyWorker(journal: journal, log: SyncActivityLog(path: db),
            mappings: [reopened], minimumStableAge: 0, stageEngine: .rcloneDirect(helper))
        let uploaded = try copy.runCycle(enabled: true)
        XCTAssertEqual(uploaded.failed, 0)
        XCTAssertEqual(try Data(contentsOf: raw.appendingPathComponent("new.jpg")), Data("new image".utf8))
        let deleted = try resumed.runCycle()
        XCTAssertEqual(deleted.removed, 1)
        XCTAssertFalse(fm.fileExists(atPath: raw.appendingPathComponent("old.jpg").path))
        XCTAssertEqual(try Data(contentsOf: raw.appendingPathComponent("keep.jpg")), Data("keep.jpg".utf8))
        XCTAssertTrue(try journal.pending().isEmpty)
        print("V0199_FIXED_REMOUNT mixed_queue_drained=true wrong_inode_blocked=true cutoff_preserved=true")
    }
}
