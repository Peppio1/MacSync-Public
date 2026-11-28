import Foundation
import SQLite3
import XCTest
@testable import MacSyncCore

final class SelectiveNameExceptionRemountTests:XCTestCase {
    private func scalar(_ path:String,_ sql:String)throws->Int64 {
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path,&handle,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
        let db=try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        var q:OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db,sql,-1,&q,nil),SQLITE_OK)
        let statement=try XCTUnwrap(q)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement),SQLITE_ROW)
        return sqlite3_column_int64(statement,0)
    }
    private func run(_ executable:String,_ arguments:[String])throws->Int32 {
        let p=Process()
        p.executableURL=URL(fileURLWithPath:executable)
        p.arguments=arguments
        // CI fixture credentials are ephemeral; never print args or output.
        p.standardOutput=FileHandle.nullDevice
        p.standardError=FileHandle.nullDevice
        try p.run();p.waitUntilExit()
        return p.terminationStatus
    }
    func testActualSMBUnmountRemountPreservesOldCopyAndRequiresOrdinaryVerification()throws {
        let env=ProcessInfo.processInfo.environment
        guard env["MACSYNC_SELECTIVE_REMOUNT"]=="1" else { throw XCTSkip("Disposable SMB remount opt-in") }
        guard env["MACSYNC_TEST_SMB_HOST"]=="127.0.0.1",env["MACSYNC_TEST_SMB_SHARE"]=="MacSyncCI" else {
            XCTFail("Unexpected SMB fixture");return
        }
        let mount=URL(fileURLWithPath:try XCTUnwrap(env["MACSYNC_TEST_SMB_MOUNT"]))
        let fixture=URL(fileURLWithPath:try XCTUnwrap(env["MACSYNC_TEST_SMB_ROOT"]))
        guard mount.path==fixture.appendingPathComponent("mounted").path,
              fixture.lastPathComponent=="macsync-smb-fixture",
              fixture.path.hasPrefix(try XCTUnwrap(env["RUNNER_TEMP"])+"/") else {
            XCTFail("Unexpected fixture mount");return
        }
        let rawPath=try String(contentsOf:fixture.appendingPathComponent("share-path"),encoding:.utf8)
            .trimmingCharacters(in:.whitespacesAndNewlines)
        guard rawPath.hasPrefix("/private/tmp/macsync-ci-share.") else { XCTFail("Unexpected disposable root");return }
        let helper=URL(fileURLWithPath:try XCTUnwrap(env["MACSYNC_TEST_RCLONE"]))
        let fm=FileManager.default
        let name="macsync-ci-remount-"+UUID().uuidString
        let target=mount.appendingPathComponent(name),raw=URL(fileURLWithPath:rawPath).appendingPathComponent(name)
        let base=fm.temporaryDirectory.appendingPathComponent(name).resolvingSymlinksInPath()
        defer {try? fm.removeItem(at:base)}
        let source=base.appendingPathComponent("source")
        try fm.createDirectory(at:source,withIntermediateDirectories:true)
        try fm.createDirectory(at:target,withIntermediateDirectories:false)
        let path=base.appendingPathComponent("state.sqlite").path
        let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
        inventory.experimentalSourceNameLineage=false
        inventory.experimentalLineageQueueProtection=false
        inventory.experimentalSelectiveNameExceptions=true
        journal.experimentalSourceNameLineage=false
        _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
        let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
        XCTAssertEqual(map.targetVolume.fileSystem.lowercased(),"smbfs")
        try journal.verifyDirectoryBindings([map],allowNewTarget:true)
        let folder=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let bytes=Data(repeating:0x42,count:8192)
        try bytes.write(to:folder.appendingPathComponent("child.jpg"))
        try Data("keep".utf8).write(to:source.appendingPathComponent("keep.jpg"))
        let oldDate=Date(timeIntervalSinceNow:-1000)
        for file in [folder.appendingPathComponent("child.jpg"),source.appendingPathComponent("keep.jpg")] {
            try fm.setAttributes([.modificationDate:oldDate],ofItemAtPath:file.path)
        }
        _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
        let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0,stageEngine:.rcloneDirect(helper))
        XCTAssertEqual(try worker.runCycle(enabled:true).copied,3)
        _=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
        try fm.moveItem(at:folder,to:bad)
        _=try inventory.reconcile(rootID:"photos",root:source,subtree:folder,eventID:2)
        _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:3)
        let held=try journal.pending().filter{$0.kind == .delete}
        XCTAssertEqual(held.count,2)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_restore_proof;"),2)
        for job in held { XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
        let previous=try DirectoryBinding.read(target)
        XCTAssertEqual(try run("/sbin/umount",[mount.path]),0)
        XCTAssertThrowsError(try map.verify())
        let before=try journal.pending()
        XCTAssertThrowsError(try journal.verifyDirectoryBindings([map]))
        XCTAssertEqual(try journal.pending(),before)
        XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("phone/child.jpg")),bytes)
        // The local monitor keeps operating while the destination is absent.
        try fm.moveItem(at:bad,to:folder)
        _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:4)
        _=try inventory.reconcile(rootID:"photos",root:source,subtree:folder,eventID:5)
        let pending=try journal.pending()
        XCTAssertEqual(pending.count,2)
        let alternate=fixture.appendingPathComponent("remounted")
        try fm.createDirectory(at:alternate,withIntermediateDirectories:false)
        let auth=try String(contentsOf:fixture.appendingPathComponent("smbclient-auth"),encoding:.utf8)
        let fields=auth.split(separator:"\n").map(String.init)
        let user=try XCTUnwrap(fields.first{$0.hasPrefix("username = ")}).dropFirst("username = ".count)
        let password=try XCTUnwrap(fields.first{$0.hasPrefix("password = ")}).dropFirst("password = ".count)
        let first=try run("/sbin/mount_smbfs",["-f","0666","-d","0777","-N","//\(user)@127.0.0.1/MacSyncCI",alternate.path])
        if first != 0 {
            XCTAssertEqual(try run("/sbin/mount_smbfs",["-f","0666","-d","0777","//\(user):\(password)@127.0.0.1/MacSyncCI",alternate.path]),0)
        }
        let remounted=alternate.appendingPathComponent(name)
        let rebound=try MountedFolderMapping(rootID:"photos",source:source,target:remounted)
        XCTAssertEqual(rebound.targetVolume.fileSystem.lowercased(),"smbfs")
        let current=try DirectoryBinding.read(remounted)
        guard current.isSameObjectAfterSMBRemount(as:previous) else {
            // Different directory identity must NEVER trigger automatic
            // rebinding. A fixture without stable IDs cannot prove resume.
            XCTAssertThrowsError(try journal.rebindVerifiedSMBMount([rebound],oldVolume:map.targetVolume))
            XCTAssertEqual(try journal.pending(),pending)
            XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("phone/child.jpg")),bytes)
            XCTFail("Mounted fixture does not preserve the required remote directory identity across remount")
            return
        }
        let reopened=try ChangeJournal(path:path)
        XCTAssertThrowsError(try reopened.verifyDirectoryBindings([rebound]))
        try reopened.rebindVerifiedSMBMount([rebound],oldVolume:map.targetVolume)
        XCTAssertEqual(try reopened.pending(),pending)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_remount_hold;"),1)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_restore_proof;"),2)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_clean_baseline;"),0)
        for job in pending {
            XCTAssertFalse(try reopened.selectiveRestoredCandidate(job,mapping:rebound))
        }
        let recovery=try MountedFolderCopyWorker(journal:reopened,log:log,mappings:[rebound],minimumStableAge:0,stageEngine:.rcloneDirect(helper))
        let result=try recovery.runCycle(enabled:true)
        XCTAssertEqual(result.failed,0)
        XCTAssertTrue(try reopened.pending().isEmpty)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM sync_activity WHERE action='selective_restore_avoided';"),0)
        let report=try ArchiveAudit(journal:reopened,mappings:[rebound]).run(mode:.quick,repair:true)
        XCTAssertEqual(report.bytesRead,0)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_remount_hold;"),0)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_smb_quarantine WHERE path='phone.';"),1)
        XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("phone/child.jpg")),bytes)
        XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("keep.jpg")),Data("keep".utf8))
        print("SELECTIVE_REAL_REMOUNT verified_same_object=true ordinary_verification=true protected_copy_preserved=true pending=0")
    }
}
