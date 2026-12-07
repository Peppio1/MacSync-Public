import Foundation
import CoreServices
import SQLite3
import XCTest
@testable import MacSyncCore

final class SelectiveNameExceptionTests:XCTestCase {
    private func scalar(_ path:String,_ sql:String)throws->Int64 {
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path,&handle,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
        let db=try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        var statement:OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db,sql,-1,&statement,nil),SQLITE_OK)
        let q=try XCTUnwrap(statement)
        defer { sqlite3_finalize(q) }
        XCTAssertEqual(sqlite3_step(q),SQLITE_ROW)
        return sqlite3_column_int64(q,0)
    }
    private func lab(_ body:(URL,URL,String,LocalInventory,ChangeJournal)throws->Void)throws {
        let fm=FileManager.default
        let base=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at:base) }
        let source=base.appendingPathComponent("source"),target=base.appendingPathComponent("target")
        let path=base.appendingPathComponent("state.sqlite").path
        let fixed=Date(timeIntervalSince1970:1_700_000_000)
        for root in [source,target] {
            let sub=root.appendingPathComponent("phone/sub")
            try fm.createDirectory(at:sub,withIntermediateDirectories:true)
            for k in 0..<8 {
                let file=sub.appendingPathComponent("photo-\(k).jpg")
                try Data([UInt8(k)]).write(to:file)
                try fm.setAttributes([.modificationDate:fixed],ofItemAtPath:file.path)
            }
        }
        let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path)
        inventory.experimentalSourceNameLineage=false
        inventory.experimentalLineageQueueProtection=false
        inventory.experimentalSelectiveNameExceptions=true
        journal.experimentalSourceNameLineage=false
        _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
        let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
        try journal.verifyDirectoryBindings([map],allowNewTarget:true)
        let report=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
        XCTAssertEqual(report.bytesRead,0)
        XCTAssertTrue(try journal.pending().isEmpty)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM source_lineage_records;"),0)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
        try body(source,target,path,inventory,journal)
    }


    // Test both transaction ownership and an additive migration of a
    // populated pre-column schema. A rolled-back migration must leave the
    // old exception and queue intact; a committed one may not invent proof.
    func testObservationSequenceMigrationSharesOuterTransaction()throws {
        try lab { source,_,path,inventory,journal in
            let original=source.appendingPathComponent("phone")
            let invalid=source.appendingPathComponent("phone.")
            try FileManager.default.moveItem(at:original,to:invalid)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            let pending=try journal.pending()
            let count=try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;")
            XCTAssertGreaterThan(count,0)
            var handle:OpaquePointer?
            XCTAssertEqual(sqlite3_open(path,&handle),SQLITE_OK)
            let db=try XCTUnwrap(handle)
            defer { sqlite3_close(db) }
            func execute(_ sql:String)throws {
                guard sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK else {
                    throw JournalError.database(String(cString:sqlite3_errmsg(db)))
                }
            }
            try execute("ALTER TABLE selective_name_exception DROP COLUMN observed_sequence;")
            try execute("BEGIN IMMEDIATE;")
            try SelectiveNameExceptionStore.install(db)
            XCTAssertEqual(sqlite3_get_autocommit(db),0)
            try execute("ROLLBACK;")
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM pragma_table_info('selective_name_exception') WHERE name='observed_sequence';"),0)
            try execute("BEGIN IMMEDIATE;")
            try SelectiveNameExceptionStore.install(db)
            try SelectiveNameExceptionStore.install(db)
            XCTAssertEqual(sqlite3_get_autocommit(db),0)
            try execute("COMMIT;")
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),count)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE observed_sequence IS NULL;"),count)
            XCTAssertEqual(try journal.pending(),pending)
            XCTAssertTrue(try journal.selectiveNameExceptionsInstalled())
        }
    }

    // Exercise activation on an ordinary pre-candidate database, not just
    // a freshly created selective fixture. Use the genuine monitor startup.
    func testSelectiveRuntimeMigrationPreservesExistingQueue()throws {
        guard ProcessInfo.processInfo.environment["MACSYNC_INTERNAL_SELECTIVE_NAMES"]=="1" else {
            throw XCTSkip("Selective runtime migration opt-in")
        }
        let fm=FileManager.default
        let base=fm.temporaryDirectory.appendingPathComponent("MacSync-selective-migration-"+UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at:base) }
        let source=base.appendingPathComponent("source"),target=base.appendingPathComponent("target")
        let path=base.appendingPathComponent("state.sqlite").path
        let fixed=Date(timeIntervalSince1970:1_700_000_000)
        for root in [source,target] {
            try fm.createDirectory(at:root,withIntermediateDirectories:true)
            let file=root.appendingPathComponent("old.jpg")
            try Data([42]).write(to:file)
            try fm.setAttributes([.modificationDate:fixed],ofItemAtPath:file.path)
        }
        let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path)
        XCTAssertTrue(inventory.experimentalSelectiveNameExceptions)
        inventory.experimentalSelectiveNameExceptions=false
        inventory.experimentalSourceNameLineage=false
        inventory.experimentalLineageQueueProtection=false
        _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
        let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
        try journal.verifyDirectoryBindings([map],allowNewTarget:true)
        XCTAssertFalse(try journal.selectiveNameExceptionsInstalled())
        let added=source.appendingPathComponent("new.jpg")
        try Data([43,44]).write(to:added)
        try fm.setAttributes([.modificationDate:fixed],ofItemAtPath:added.path)
        _=try inventory.reconcile(rootID:"photos",root:source)
        let pending=try journal.pending()
        XCTAssertEqual(pending.count,1)
        XCTAssertEqual(pending.first?.relativePath,"new.jpg")
        let ready=expectation(description:"Migrated monitor ready")
        ready.assertForOverFulfill=false
        let monitor=LocalMonitorService { update in
            if update.monitoring { ready.fulfill() }
        }
        monitor.start(roots:[MonitorRoot(id:"photos",url:source)],databasePath:path)
        wait(for:[ready],timeout:20)
        XCTAssertTrue(monitor.safetyGate.isReady)
        monitor.stop()
        let stopped=expectation(description:"Migrated monitor stopped")
        monitor.afterStopped{stopped.fulfill()}
        wait(for:[stopped],timeout:12)
        XCTAssertTrue(try journal.selectiveNameExceptionsInstalled())
        XCTAssertEqual(try journal.pending(),pending)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM file_inventory WHERE lineage_observed_identity IS NOT NULL;"),2)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
        let worker=try MountedFolderCopyWorker(journal:journal,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0)
        _=try worker.runCycle(enabled:true)
        XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("new.jpg")),Data([43,44]))
        XCTAssertTrue(try journal.pending().isEmpty)
        let report=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
        XCTAssertEqual(report.bytesRead,0)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_clean_baseline;"),1)
        // Disabling the laboratory switch on a reopened instance cannot
        // discard protection that is already persisted in SQLite.
        let reopened=try LocalInventory(path:path)
        reopened.experimentalSelectiveNameExceptions=false
        XCTAssertTrue(try reopened.selectiveNameExceptionsActive())
        let old=source.appendingPathComponent("old.jpg")
        try fm.moveItem(at:old,to:source.appendingPathComponent("old.jpg."))
        _=try reopened.reconcile(rootID:"photos",root:source)
        let deletion=try XCTUnwrap(try journal.pending().first{$0.kind == .delete && $0.relativePath=="old.jpg"})
        XCTAssertFalse(try journal.deletionIsCurrent(id:deletion.id,rootID:deletion.rootID,relativePath:deletion.relativePath))
        XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("old.jpg")),Data([42]))
    }

    // Before initial migration, identity of an offline disappearance is
    // unknown. The candidate must not fabricate a publication or permit
    // removal of the still existing server copy.
    func testSelectiveMigrationUnknownOfflineRenameFailsClosed()throws {
        let fm=FileManager.default
        let base=fm.temporaryDirectory.appendingPathComponent("MacSync-selective-offline-"+UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at:base) }
        let source=base.appendingPathComponent("source"),target=base.appendingPathComponent("target")
        let path=base.appendingPathComponent("state.sqlite").path
        for root in [source,target] {
            try fm.createDirectory(at:root,withIntermediateDirectories:true)
            try Data([17]).write(to:root.appendingPathComponent("old.jpg"))
        }
        let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path)
        inventory.experimentalSourceNameLineage=false
        inventory.experimentalLineageQueueProtection=false
        inventory.experimentalSelectiveNameExceptions=false
        _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
        let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
        try journal.verifyDirectoryBindings([map],allowNewTarget:true)
        XCTAssertFalse(try journal.selectiveNameExceptionsInstalled())
        try fm.moveItem(at:source.appendingPathComponent("old.jpg"),to:source.appendingPathComponent("old.jpg."))
        inventory.experimentalSelectiveNameExceptions=true
        _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
        let old=try XCTUnwrap(try journal.pending().first{$0.kind == .delete && $0.relativePath=="old.jpg"})
        XCTAssertFalse(try journal.deletionIsCurrent(id:old.id,rootID:old.rootID,relativePath:old.relativePath))
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_restore_proof;"),0)
        XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='old.jpg' AND identity IS NULL;"),1)
        XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("old.jpg")),Data([17]))
    }

    func testOldFirstDirectoryExcursionPersistsOneRootAndProtectsDescendants()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_detached;"),10)
            let pending=try journal.pending(limit:100)
            XCTAssertEqual(pending.filter{$0.kind == .delete}.count,10)
            let reopenedJournal=try ChangeJournal(path:path)
            for job in pending where job.kind == .delete {
                XCTAssertFalse(try reopenedJournal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath))
                XCTAssertFalse(try reopenedJournal.acknowledgeDeletion(id:job.id,rootID:job.rootID,relativePath:job.relativePath))
            }
            let reopened=try LocalInventory(path:path)
            reopened.experimentalSourceNameLineage=false
            reopened.experimentalLineageQueueProtection=false
            // The persisted laboratory mode continues to observe after reopen.
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE state='incompatible' AND current_path='phone.';"),1)
            let next=source.appendingPathComponent("phone ")
            try fm.moveItem(at:bad,to:next)
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:next,eventID:3)
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:bad,eventID:4)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND current_path='phone ';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
            // Repeat late and duplicate old-path observations. They may not
            // fork a root exception or discard the most recent association.
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:bad,eventID:4)
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:original,eventID:4)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE current_path='phone ';"),1)
            // Content edits and ordinary queue semantics remain authoritative.
            try Data([88,99]).write(to:next.appendingPathComponent("sub/photo-0.jpg"))
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:next,eventID:5)
            try fm.moveItem(at:next,to:original)
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:next,eventID:6)
            _=try reopened.reconcile(rootID:"photos",root:source,subtree:original,eventID:7)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND state='returned';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
            XCTAssertFalse(try journal.pending(limit:100).contains{$0.relativePath=="phone" && $0.kind == .delete})
            var handle:OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(path,&handle,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
            let db=try XCTUnwrap(handle)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db,"BEGIN;",nil,nil,nil),SQLITE_OK)
            let summary=try XCTUnwrap(try SelectiveNameExceptionStore.restorationSummary(db,root:"photos",originalPath:"phone"))
            XCTAssertEqual(summary.capturedFiles,8)
            XCTAssertEqual(summary.unchangedMetadata,7)
            XCTAssertEqual(summary.changedOrReplaced,1)
            XCTAssertEqual(summary.absent,0)
            XCTAssertEqual(summary.newFiles,0)
            XCTAssertEqual(sqlite3_exec(db,"COMMIT;",nil,nil,nil),SQLITE_OK)
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.relativePath=="phone/sub/photo-0.jpg" && $0.kind == .upsert})
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
            // Capture/veto only: never retire a hold or discard jobs on a
            // metadata match, timeout, or mere same-directory identity.
            XCTAssertGreaterThan(try scalar(path,"SELECT COUNT(*) FROM selective_name_guard;"),0)
        }
    }

    func testNewFirstAndNameReuseDoNotAuthorizeOldDeletion()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let old=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone?")
            try fm.moveItem(at:old,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND current_path='phone?';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_detached;"),10)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:old,eventID:2)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
            for job in try journal.pending(limit:100) where job.kind == .delete {
                XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath))
            }
            try fm.createDirectory(at:old,withIntermediateDirectories:false)
            try Data([99]).write(to:old.appendingPathComponent("replacement.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:old,eventID:3)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND current_path='phone?';"),1)
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.relativePath=="phone/replacement.jpg" && $0.kind == .upsert})
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
        }
    }

    func testConsecutiveNewFirstMovesAndReusedIntermediateSpelling()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone")
            let one=source.appendingPathComponent("phone.")
            let two=source.appendingPathComponent("phone ")
            let three=source.appendingPathComponent("phone?")
            let moves=[(original,one),(one,two),(two,three)]
            for (index,move) in moves.enumerated() {
                try fm.moveItem(at:move.0,to:move.1)
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:move.1,eventID:UInt64(index*2+1))
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:move.0,eventID:UInt64(index*2+2))
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_detached;"),10)
                for job in try journal.pending(limit:100) where job.kind == .delete {
                    XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath))
                }
            }
            try fm.createDirectory(at:one,withIntermediateDirectories:false)
            try Data([99]).write(to:one.appendingPathComponent("other.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:one,eventID:7)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),2)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND current_path='phone?';"),1)
            try fm.moveItem(at:three,to:original)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:8)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:three,eventID:9)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND current_path='phone' AND state='returned';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone.' AND current_path='phone.';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),2)
            for k in 0..<8 {
                XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-\(k).jpg")),Data([UInt8(k)]))
            }
        }
    }

    func testRestorationComparisonPreservesChangedRemovedAndAddedFiles()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            let sub=bad.appendingPathComponent("sub")
            try Data([101,102]).write(to:sub.appendingPathComponent("photo-0.jpg"))
            try fm.removeItem(at:sub.appendingPathComponent("photo-1.jpg"))
            try Data([103]).write(to:sub.appendingPathComponent("new.jpg"))
            try Data([104]).write(to:sub.appendingPathComponent("photo-2.jpg"),options:.atomic)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:3)
            try fm.moveItem(at:bad,to:original)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:4)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:5)
            var handle:OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(path,&handle,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
            let db=try XCTUnwrap(handle)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db,"BEGIN;",nil,nil,nil),SQLITE_OK)
            let summary=try XCTUnwrap(try SelectiveNameExceptionStore.restorationSummary(db,root:"photos",originalPath:"phone"))
            XCTAssertEqual(summary.capturedFiles,8)
            XCTAssertEqual(summary.unchangedMetadata,5)
            XCTAssertEqual(summary.changedOrReplaced,2)
            XCTAssertEqual(summary.absent,1)
            XCTAssertEqual(summary.newFiles,1)
            XCTAssertEqual(sqlite3_exec(db,"COMMIT;",nil,nil,nil),SQLITE_OK)
            let jobs=try journal.pending(limit:100)
            for name in ["photo-0.jpg","photo-2.jpg","new.jpg"] {
                XCTAssertTrue(jobs.contains{$0.relativePath=="phone/sub/"+name && $0.kind == .upsert})
            }
            let deletion=try XCTUnwrap(jobs.first{$0.relativePath=="phone/sub/photo-1.jpg" && $0.kind == .delete})
            XCTAssertFalse(try journal.deletionIsCurrent(id:deletion.id,rootID:"photos",relativePath:deletion.relativePath))
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-1.jpg")),Data([1]))
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let worker=try MountedFolderCopyWorker(journal:journal,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0)
            let result=try worker.runCycle(enabled:true)
            XCTAssertEqual(result.failed,0)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([101,102]))
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/new.jpg")),Data([103]))
            // Atomic replacement is a different identity. Keep it pending,
            // not an authorization to overwrite a retained safety copy.
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-2.jpg")),Data([2]))
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.relativePath=="phone/sub/photo-2.jpg" && $0.kind == .upsert})
            XCTAssertFalse(try journal.deletionIsCurrent(id:deletion.id,rootID:deletion.rootID,relativePath:deletion.relativePath))
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-1.jpg")),Data([1]))
        }
    }

    func testProvenNewInvalidJobsRetireWithoutInventingDeletes()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let bad=source.appendingPathComponent("fresh?"),fixed=source.appendingPathComponent("fresh")
            // Separate creation from the persisted initial scan timestamp.
            Thread.sleep(forTimeInterval:0.03)
            try fm.createDirectory(at:bad,withIntermediateDirectories:false)
            try Data([8]).write(to:bad.appendingPathComponent("file.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload;"),2)
            try fm.moveItem(at:bad,to:fixed)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:fixed,eventID:3)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload;"),0)
            XCTAssertFalse(try journal.pending(limit:100).contains{$0.relativePath.hasPrefix("fresh?")})
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.relativePath=="fresh/file.jpg" && $0.kind == .upsert})
            // A manually seeded legacy target spelling is not evidence of
            // prior publication by MacSync and must not be deleted blindly.
            try fm.createDirectory(at:target.appendingPathComponent("fresh?"),withIntermediateDirectories:false)
            try Data([9]).write(to:target.appendingPathComponent("fresh?/legacy.jpg"))
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("fresh?/legacy.jpg")),Data([9]))
            XCTAssertGreaterThan(try scalar(path,"SELECT COUNT(*) FROM selective_name_guard WHERE path='fresh?';"),0)
        }
    }




    private func incomingInvalidDirectoryScenario(peerFirst:Bool,removeProof:Bool)throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let second=source.deletingLastPathComponent().appendingPathComponent("source2")
            let secondTarget=target.deletingLastPathComponent().appendingPathComponent("target2")
            try fm.createDirectory(at:second,withIntermediateDirectories:false)
            try fm.createDirectory(at:secondTarget,withIntermediateDirectories:false)
            _=try inventory.reconcile(rootID:"finished",root:second,origin:.initialInventory)
            let map=try MountedFolderMapping(rootID:"finished",source:second,target:secondTarget)
            try journal.verifyDirectoryBindings([map],allowNewTarget:true)
            // Do not run QUICK on the receiving root. The fixture therefore
            // cannot pass merely through a fresh global clean certificate.
            let bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:source.appendingPathComponent("phone"),to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE root_id='photos' AND path='phone.'"),1)
            let incoming=second.appendingPathComponent("phone.")
            try fm.moveItem(at:bad,to:incoming)
            if peerFirst {
                _=try inventory.reconcile(rootID:"photos",root:source,eventID:2)
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_retired_invalid r JOIN selective_name_exception e ON e.id=r.exception_id WHERE e.root_id='photos' AND r.path='phone.'"),1)
                if removeProof {
                    var handle:OpaquePointer?
                    guard sqlite3_open_v2(path,&handle,SQLITE_OPEN_READWRITE,nil)==SQLITE_OK,let db=handle else {throw JournalError.database("Test open failed")}
                    defer {sqlite3_close(db)}
                    XCTAssertEqual(sqlite3_exec(db,"DELETE FROM selective_retired_invalid WHERE path='phone.';",nil,nil,nil),SQLITE_OK)
                }
            }
            _=try inventory.reconcile(rootID:"finished",root:second,eventID:3)
            let count=try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE root_id='finished'")
            if removeProof {
                XCTAssertEqual(count,0)
                return
            }
            XCTAssertEqual(count,10)
            if !peerFirst {_=try inventory.reconcile(rootID:"photos",root:source,eventID:4)}
            let fixed=second.appendingPathComponent("phone-")
            try fm.moveItem(at:incoming,to:fixed)
            _=try inventory.reconcile(rootID:"finished",root:second,eventID:5)
            XCTAssertFalse(try journal.pending(limit:100).contains{$0.rootID=="finished" && $0.kind == .delete && $0.relativePath.hasPrefix("phone.")})
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.rootID=="finished" && $0.kind == .upsert && $0.relativePath=="phone-/sub/photo-0.jpg"})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_smb_quarantine WHERE root_id='finished' AND path='phone.'"),1)
            // No physical deletes or copies have been requested by this test.
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
        }
    }

    func testV0198IncomingInvalidDirectoryPeerDepartureFirst()throws {
        try incomingInvalidDirectoryScenario(peerFirst:true,removeProof:false)
    }
    func testV0198IncomingInvalidDirectoryArrivalFirst()throws {
        try incomingInvalidDirectoryScenario(peerFirst:false,removeProof:false)
    }
    func testV0198IncomingInvalidDirectoryMissingPeerProofFailsClosed()throws {
        try incomingInvalidDirectoryScenario(peerFirst:true,removeProof:true)
    }

    func testV0198NestedInvalidChildrenRetireOnlyProvenJobs()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:source.appendingPathComponent("phone"),to:bad)
            try fm.moveItem(at:bad.appendingPathComponent("sub/photo-0.jpg"),to:bad.appendingPathComponent("sub/photo-0?.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            let nested="phone./sub/photo-0?.jpg"
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE path='\(nested)'"),1)
            // While the parent is still held, add a new file under it.
            try Data([99,98]).write(to:bad.appendingPathComponent("sub/export.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:2)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE path='phone./sub/export.jpg'"),1)
            // A hidden/legacy literal object is not automatically removed
            // merely because the local invalid job cannot publish.
            let legacy=target.appendingPathComponent("phone./sub")
            try fm.createDirectory(at:legacy,withIntermediateDirectories:true)
            try Data([77]).write(to:legacy.appendingPathComponent("photo-0?.jpg"))
            try fm.moveItem(at:bad.appendingPathComponent("sub/photo-0?.jpg"),to:bad.appendingPathComponent("sub/photo-0-.jpg"))
            try fm.moveItem(at:bad,to:source.appendingPathComponent("phone-"))
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:3)
            XCTAssertFalse(try journal.pending().contains{$0.relativePath==nested && $0.kind == .delete})
            XCTAssertFalse(try journal.pending().contains{$0.relativePath=="phone./sub/export.jpg" && $0.kind == .delete})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_smb_quarantine WHERE path='\(nested)'"),1)
            XCTAssertEqual(try Data(contentsOf:legacy.appendingPathComponent("photo-0?.jpg")),Data([77]))
        }
    }

    func testV0198NestedUnprovenParentDoesNotSupplyProof()throws {
        try lab { source,_,path,inventory,_ in
            let fm=FileManager.default
            let bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:source.appendingPathComponent("phone"),to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            // Simulate unavailable provenance for every ancestor and the
            // departing leaf. Retain the guards, and do not accidentally
            // leave an independently proven child as a positive route.
            var handle:OpaquePointer?
            guard sqlite3_open_v2(path,&handle,SQLITE_OPEN_READWRITE,nil)==SQLITE_OK,let db=handle else {throw JournalError.database("Test open failed")}
            defer {sqlite3_close(db)}
            XCTAssertEqual(sqlite3_exec(db,"DELETE FROM selective_invalid_upload WHERE path IN ('phone.','phone./sub','phone./sub/photo-0.jpg');",nil,nil,nil),SQLITE_OK)
            let new=bad.appendingPathComponent("sub/photo-0?.jpg")
            try fm.moveItem(at:bad.appendingPathComponent("sub/photo-0.jpg"),to:new)
            // Test the fallback in isolation, before observe() can create
            // a new, independent exact detached-leaf association.
            let row=try XCTUnwrap(LocalScanner.scan(root:source,subtree:new,collectSourceLineageIdentity:true).first)
            XCTAssertEqual(sqlite3_exec(db,"BEGIN IMMEDIATE;",nil,nil,nil),SQLITE_OK)
            defer {sqlite3_exec(db,"ROLLBACK;",nil,nil,nil)}
            let sourceBinding=try DirectoryBinding.encoded(source)
            XCTAssertFalse(try SelectiveNameExceptionStore.canMarkSpeculative(db,root:"photos",source:sourceBinding,
                row:row,departingPath:"phone./sub/photo-0.jpg"))
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE path='phone./sub/photo-0?.jpg'"),0)
        }
    }

    func testV0198UnpublishableFileEditKeepsExactJobAndRetiresOnlyThatJob()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let bad=source.appendingPathComponent("fresh?.jpg"),fixed=source.appendingPathComponent("fresh-.jpg")
            Thread.sleep(forTimeInterval:0.03)
            try Data([1]).write(to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:1)
            let first=try XCTUnwrap(try journal.pending().first{$0.relativePath=="fresh?.jpg"})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE job_id=\(first.id)"),1)
            // In-place write: same inode and birth time, not atomic replacement.
            let before=try XCTUnwrap(LocalScanner.scan(root:source,subtree:bad,collectSourceLineageIdentity:true).first?.sourceLineageIdentity)
            let handle=try FileHandle(forWritingTo:bad)
            try handle.write(contentsOf:Data([4,5,6]))
            try handle.close()
            let after=try XCTUnwrap(LocalScanner.scan(root:source,subtree:bad,collectSourceLineageIdentity:true).first?.sourceLineageIdentity)
            XCTAssertEqual(before,after)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            XCTAssertEqual(try journal.pending().filter{$0.relativePath=="fresh?.jpg"}.map(\.id),[first.id])
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE job_id=\(first.id)"),1)
            try fm.moveItem(at:bad,to:fixed)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:3)
            XCTAssertFalse(try journal.pending().contains{$0.relativePath=="fresh?.jpg"})
            XCTAssertTrue(try journal.pending().contains{$0.relativePath=="fresh-.jpg" && $0.kind == .upsert})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_smb_quarantine WHERE path='fresh?.jpg'"),1)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let worker=try MountedFolderCopyWorker(journal:journal,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0)
            XCTAssertEqual(try worker.runCycle(enabled:true).failed,0)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("fresh-.jpg")),Data([4,5,6]))
        }
    }

    func testV0198ReplacementOfUnpublishableFileDoesNotInheritProof()throws {
        try lab { source,_,path,inventory,journal in
            let fm=FileManager.default
            let bad=source.appendingPathComponent("fresh?.jpg")
            Thread.sleep(forTimeInterval:0.03)
            try Data([1]).write(to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:1)
            let first=try XCTUnwrap(try journal.pending().first{$0.relativePath=="fresh?.jpg"})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE job_id=\(first.id)"),1)
            let before=try XCTUnwrap(LocalScanner.scan(root:source,subtree:bad,collectSourceLineageIdentity:true).first?.sourceLineageIdentity)
            // Keep the old inode alive outside the watched root.
            try fm.moveItem(at:bad,to:source.deletingLastPathComponent().appendingPathComponent("retained-old-inode"))
            try Data([2,3,4]).write(to:bad)
            let after=try XCTUnwrap(LocalScanner.scan(root:source,subtree:bad,collectSourceLineageIdentity:true).first?.sourceLineageIdentity)
            XCTAssertNotEqual(before,after)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            let replacement=try XCTUnwrap(try journal.pending().first{$0.relativePath=="fresh?.jpg"})
            XCTAssertNotEqual(replacement.id,first.id)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE job_id IN (\(first.id),\(replacement.id))"),0)
        }
    }

    func testActualDeletionNeedsCompleteCurrentScanAndNoMovedDescendants()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone")
            let outside=source.appendingPathComponent("independent.jpg")
            try fm.moveItem(at:original.appendingPathComponent("sub/photo-0.jpg"),to:outside)
            try fm.removeItem(at:original)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            let first=try XCTUnwrap(try journal.lineageAbsenceSnapshot(rootID:"photos"))
            let rows=try LocalScanner.scan(root:source)
            try journal.resolveLineageMissing(rootID:"photos",rows:rows,snapshot:first,shouldContinue:{true})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
            let delete=try XCTUnwrap(journal.pending(limit:100).first{$0.relativePath=="phone/sub/photo-0.jpg" && $0.kind == .delete})
            XCTAssertFalse(try journal.deletionIsCurrent(id:delete.id,rootID:delete.rootID,relativePath:delete.relativePath))
            try fm.removeItem(at:outside)
            // A newer inventory checkpoint invalidates the old scan proof.
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:outside,eventID:2)
            try journal.resolveLineageMissing(rootID:"photos",rows:try LocalScanner.scan(root:source),snapshot:first,shouldContinue:{true})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),1)
            let current=try XCTUnwrap(try journal.lineageAbsenceSnapshot(rootID:"photos"))
            try journal.resolveLineageMissing(rootID:"photos",rows:try LocalScanner.scan(root:source),snapshot:current,shouldContinue:{true})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
            XCTAssertTrue(try journal.deletionIsCurrent(id:delete.id,rootID:delete.rootID,relativePath:delete.relativePath))
            // Resolution does not perform any filesystem deletion.
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
        }
    }

    func testNameValidationCacheMatchesUncachedRules()throws {
        var cache=WindowsPathSafety.ComponentValidationCache()
        let paths=["","a","a/b.jpg","a//b","a/","/a","a/.","a/..","a/CON.txt","a/COM¹.txt",
            "a/CoN","a/leaf.","a/leaf ","a/leaf?","a/.macsync-stage","a/é.jpg","a/e\u{301}.jpg",
            "a/\u{1}","a/x:y","a/x\\y",String(repeating:"x",count:256)]
        for path in paths+paths {
            XCTAssertEqual(cache.validPath(path),WindowsPathSafety.validRelativePath(path),path)
        }
        for n in 0..<4200 {
            let path="folder-\(n)/photo.jpg"
            XCTAssertEqual(cache.validPath(path),WindowsPathSafety.validRelativePath(path))
        }
        for path in paths { XCTAssertEqual(cache.validPath(path),WindowsPathSafety.validRelativePath(path),path) }
    }

    func testActualDeletionAfterProvenInvalidExcursionRetainsLiteralVeto()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            let old=try journal.pending(limit:100).filter{$0.kind == .delete}
            XCTAssertEqual(old.count,10)
            for job in old { XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
            try fm.removeItem(at:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:3)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_retired_invalid WHERE path='phone.';"),1)
            XCTAssertFalse(try journal.pending(limit:100).contains{$0.relativePath.hasPrefix("phone.")})
            let snapshot=try journal.lineageAbsenceSnapshot(rootID:"photos")
            let rows=try LocalScanner.scan(root:source)
            try journal.resolveLineageMissing(rootID:"photos",rows:rows,snapshot:snapshot,shouldContinue:{true})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_smb_quarantine WHERE path='phone.';"),1)
            for job in old { XCTAssertTrue(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
            XCTAssertEqual(try journal.pending(limit:100).map(\.id).sorted(),old.map(\.id).sorted())
        }
    }

    func testCompatibleMoveNewFirstAndCombinedRequireVerifiedPublication()throws {
        for combined in [false,true] {
            try lab { source,target,path,inventory,journal in
                let original=source.appendingPathComponent("phone"),corrected=source.appendingPathComponent("corrected")
                let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
                try FileManager.default.moveItem(at:original,to:corrected)
                if combined {
                    _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
                } else {
                    _=try inventory.reconcile(rootID:"photos",root:source,subtree:corrected,eventID:1)
                    _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:2)
                }
                let pending=try journal.pending(limit:100)
                let old=pending.filter{$0.kind == .delete},fresh=pending.filter{$0.kind == .upsert}
                XCTAssertEqual(old.count,10)
                XCTAssertEqual(fresh.count,10)
                XCTAssertLessThan(try XCTUnwrap(fresh.map(\.id).max()),try XCTUnwrap(old.map(\.id).min()))
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_move_floor;"),1)
                for job in old { XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
                _=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
                for job in old { XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
                let worker=try MountedFolderCopyWorker(journal:journal,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0)
                let result=try worker.runCycle(enabled:true)
                XCTAssertEqual(result.copied,10)
                XCTAssertEqual(result.failed,0)
                for job in old { XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
                let report=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
                XCTAssertEqual(report.bytesRead,0)
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_move_floor;"),0)
                for job in old { XCTAssertTrue(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
                for k in 0..<8 {
                    XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-\(k).jpg")),Data([UInt8(k)]))
                    XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("corrected/sub/photo-\(k).jpg")),Data([UInt8(k)]))
                }
            }
        }
    }

    func testDifferentValidNameRequiresCompletedNewCopiesAndAuditBeforeOldDelete()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone."),
                corrected=source.appendingPathComponent("corrected")
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            try fm.moveItem(at:bad,to:corrected)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:3)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:corrected,eventID:4)
            let old=try journal.pending(limit:100).filter{$0.kind == .delete}
            XCTAssertEqual(old.count,10)
            func stillHeld()throws {
                for job in old { XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
            }
            try stillHeld()
            _=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
            try stillHeld()
            let worker=try MountedFolderCopyWorker(journal:journal,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0)
            let result=try worker.runCycle(enabled:true)
            XCTAssertEqual(result.copied,10)
            XCTAssertEqual(result.failed,0)
            try stillHeld()
            // An unknown additional old remote object must not be deleted.
            let unknown=target.appendingPathComponent("phone/independent.jpg")
            try Data([99]).write(to:unknown)
            _=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
            try stillHeld()
            XCTAssertEqual(try Data(contentsOf:unknown),Data([99]))
            try fm.removeItem(at:unknown)
            let report=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.intelligent,repair:true)
            XCTAssertEqual(report.bytesRead,0)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
            for job in old { XCTAssertTrue(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
            XCTAssertEqual(try journal.pending(limit:100).map(\.id).sorted(),old.map(\.id).sorted())
            for k in 0..<8 {
                XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-\(k).jpg")),Data([UInt8(k)]))
                XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("corrected/sub/photo-\(k).jpg")),Data([UInt8(k)]))
            }
        }
    }

    func testReusedOriginalCannotOverwriteRetainedServerCopy()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            try fm.createDirectory(at:original.appendingPathComponent("sub"),withIntermediateDirectories:true)
            try Data([99]).write(to:original.appendingPathComponent("sub/photo-0.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:3)
            let job=try XCTUnwrap(try journal.pending(limit:100).first{$0.relativePath=="phone/sub/photo-0.jpg" && $0.kind == .upsert})
            XCTAssertFalse(try journal.uploadIsCurrent(job))
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let worker=try MountedFolderCopyWorker(journal:journal,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0)
            _=try worker.runCycle(enabled:true)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.id==job.id})
        }
    }

    func testCleanBaselineRestorationAvoidsCopiesAndLeavesQuickQueueUntouched()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_clean_baseline;"),1)
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_restore_proof;"),10)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            try fm.moveItem(at:bad,to:original)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:3)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:4)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_restore_proof WHERE restore_job IS NOT NULL;"),10)
            XCTAssertFalse(try journal.pending(limit:100).contains{$0.relativePath.hasPrefix("phone.")})
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let ids=try journal.pending(limit:100).map(\.id)
            let report=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
            XCTAssertEqual(report.bytesRead,0)
            XCTAssertEqual(try journal.pending(limit:100).map(\.id),ids)
            let log=try SyncActivityLog(path:path)
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0)
            let result=try worker.runCycle(enabled:true)
            XCTAssertEqual(result.copied,0)
            XCTAssertEqual(result.reconciled,10)
            XCTAssertEqual(result.bytes,0)
            XCTAssertTrue(try journal.pending().isEmpty)
            _=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
            for k in 0..<8 {
                XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-\(k).jpg")),Data([UInt8(k)]))
            }
        }
    }

    func testRestorationProofRejectsChangedAndUncertainJobs()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            try Data([90,91]).write(to:bad.appendingPathComponent("sub/photo-0.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:3)
            try fm.moveItem(at:bad,to:original)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:4)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:5)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let jobs=try journal.pending(limit:100)
            let changed=try XCTUnwrap(jobs.first{$0.relativePath=="phone/sub/photo-0.jpg" && $0.kind == .upsert})
            let unchanged=try XCTUnwrap(jobs.first{$0.relativePath=="phone/sub/photo-1.jpg" && $0.kind == .upsert})
            XCTAssertFalse(try journal.selectiveRestoredCandidate(changed,mapping:map))
            XCTAssertTrue(try journal.selectiveRestoredCandidate(unchanged,mapping:map))
            try journal.recordPublicationIntent(unchanged)
            XCTAssertFalse(try journal.selectiveRestoredCandidate(unchanged,mapping:map))
            XCTAssertGreaterThan(try scalar(path,"SELECT COUNT(*) FROM selective_name_guard;"),0)
            try journal.clearPublicationIntent(unchanged)
            XCTAssertTrue(try journal.selectiveRestoredCandidate(unchanged,mapping:map))
            // A genuine new modification supersedes the exact marked job.
            try Data([88,89]).write(to:original.appendingPathComponent("sub/photo-1.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:6)
            XCTAssertFalse(try journal.selectiveRestoredCandidate(unchanged,mapping:map))
            let new=try XCTUnwrap(journal.pending(limit:100).first{$0.relativePath=="phone/sub/photo-1.jpg" && $0.kind == .upsert})
            XCTAssertFalse(try journal.selectiveRestoredCandidate(new,mapping:map))
        }
    }

    func testPersistedSelectiveModeWithNativeFSEventsAndRestart()throws {
        try lab { source,target,path,_,_ in
            let ready=expectation(description:"Monitor ready")
            ready.assertForOverFulfill=false
            let monitor=LocalMonitorService { update in
                print("SELECTIVE_MONITOR active=\(update.monitoring) pending=\(update.pendingChanges) message=\(update.message)")
                if update.monitoring { ready.fulfill() }
            }
            monitor.start(roots:[MonitorRoot(id:"photos",url:source)],databasePath:path)
            defer {
                monitor.stop()
                let stopped=expectation(description:"Monitor stopped")
                monitor.afterStopped{stopped.fulfill()}
                wait(for:[stopped],timeout:12)
            }
            wait(for:[ready],timeout:15)
            XCTAssertTrue(monitor.safetyGate.isReady)
            // As in the standalone watcher test, allow the stream to start
            // delivering its initial historical marker before mutation.
            Thread.sleep(forTimeInterval:0.3)
            func eventually(_ query:String,_ expected:Int64)throws {
                let deadline=Date().addingTimeInterval(15)
                repeat {
                    if (try? scalar(path,query))==expected { return }
                    Thread.sleep(forTimeInterval:0.1)
                } while Date()<deadline
                let entries=try SyncActivityLog(path:path).recent(limit:20)
                for entry in entries {
                    print("SELECTIVE_MONITOR_LOG action=\(entry.action) message=\(entry.message)")
                }
                print("SELECTIVE_MONITOR_TIMEOUT ready=\(monitor.safetyGate.isReady) query=\(query)")
                XCTAssertEqual(try scalar(path,query),expected)
            }
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try FileManager.default.moveItem(at:original,to:bad)
            try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='phone.';",1)
            try eventually("SELECT COUNT(*) FROM selective_name_exception WHERE current_path='phone.';",1)
            XCTAssertGreaterThan(try scalar(path,"SELECT COUNT(*) FROM selective_name_guard;"),0)
            try FileManager.default.moveItem(at:bad,to:original)
            try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='phone';",1)
            try eventually("SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND state='returned';",1)
            XCTAssertTrue(monitor.safetyGate.isReady)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
        }
    }

    func testMonitorStopsAndRestartsAfterOfflineCorrection()throws {
        try lab { source,target,path,_,_ in
            let ready=expectation(description:"Initial monitor ready")
            ready.assertForOverFulfill=false
            let first=LocalMonitorService { update in
                if update.monitoring { ready.fulfill() }
            }
            first.start(roots:[MonitorRoot(id:"photos",url:source)],databasePath:path)
            wait(for:[ready],timeout:15)
            XCTAssertTrue(first.safetyGate.isReady)
            Thread.sleep(forTimeInterval:0.3)
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try FileManager.default.moveItem(at:original,to:bad)
            let deadline=Date().addingTimeInterval(15)
            while Date()<deadline {
                if (try? scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE current_path='phone.';"))==1 { break }
                Thread.sleep(forTimeInterval:0.1)
            }
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE current_path='phone.';"),1)
            XCTAssertGreaterThan(try scalar(path,"SELECT COUNT(*) FROM selective_name_guard;"),0)
            first.stop()
            let stopped=expectation(description:"Initial monitor stopped")
            first.afterStopped{stopped.fulfill()}
            wait(for:[stopped],timeout:12)
            XCTAssertFalse(first.safetyGate.isReady)
            try FileManager.default.moveItem(at:bad,to:original)
            // No monitor or event callbacks while this correction happens.
            let restarted=expectation(description:"Reopened monitor ready")
            restarted.assertForOverFulfill=false
            let second=LocalMonitorService { update in
                if update.monitoring { restarted.fulfill() }
            }
            second.start(roots:[MonitorRoot(id:"photos",url:source)],databasePath:path)
            defer {
                second.stop()
                let done=expectation(description:"Reopened monitor stopped")
                second.afterStopped{done.fulfill()}
                wait(for:[done],timeout:12)
            }
            wait(for:[restarted],timeout:15)
            XCTAssertTrue(second.safetyGate.isReady)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='phone';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND state='returned';"),1)
            let reopened=try ChangeJournal(path:path)
            XCTAssertFalse(try reopened.pending(limit:100).contains{$0.relativePath.hasPrefix("phone.")})
            XCTAssertTrue(try reopened.pending(limit:100).contains{$0.relativePath=="phone/sub/photo-0.jpg" && $0.kind == .upsert})
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
            print("SELECTIVE_MONITOR_RESTART offline_correction_recovered=true")
        }
    }

    func testSingleParentScanRetiresOnlyProvenInvalidJobs()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let root=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone.")
            try fm.moveItem(at:root,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND current_path='phone.';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload;"),10)
            for job in try journal.pending(limit:100) where job.kind == .delete {
                XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath))
            }
            try fm.moveItem(at:bad,to:root)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:2)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='phone' AND state='returned';"),1)
            XCTAssertFalse(try journal.pending(limit:100).contains{$0.relativePath.hasPrefix("phone.")})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload;"),0)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_retired_invalid;"),1)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
        }
    }

    func testMonitorCoalescesDuplicateDirectoryParentsWithinOneCallback()throws {
        try lab { source,_,_,_,_ in
            let roots=[MonitorRoot(id:"photos",url:source)]
            let flags=FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsDir)
            let events=[
                SourceEvent(path:source.appendingPathComponent("phone").path,flags:flags,eventID:11),
                SourceEvent(path:source.appendingPathComponent("phone.").path,flags:flags,eventID:12)
            ]
            let scans=LocalMonitorService.eventScans(events,roots:roots,selective:true)
            XCTAssertEqual(scans.count,1)
            XCTAssertEqual(scans.first?.scope.path,source.path)
            XCTAssertEqual(scans.first?.eventID,12)
            XCTAssertEqual(LocalMonitorService.eventScans(events,roots:roots,selective:false).count,2)
        }
    }

    func testMonitorPathKeepsRenamedAwayLeafThroughParentAlias()throws {
        try lab { source,_,_,_,_ in
            let alias=source.deletingLastPathComponent().appendingPathComponent("source-link")
            try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:source)
            let roots=[MonitorRoot(id:"photos",url:source)]
            let missing=alias.appendingPathComponent("missing.").path
            let match=try XCTUnwrap(LocalMonitorService.eventURL(missing,roots:roots))
            XCTAssertEqual(match.0.id,"photos")
            XCTAssertEqual(match.1.path,source.appendingPathComponent("missing.").path)
            XCTAssertNil(LocalMonitorService.eventURL(source.path+"-outside/file",roots:roots))
        }
    }

    func testIntelligentAuditDoesNotConsumeNewerSourceJob()throws {
        try lab { source,target,_,inventory,journal in
            let file=source.appendingPathComponent("phone/sub/photo-0.jpg")
            try Data([44]).write(to:file)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:file,eventID:1)
            let before=try journal.pending()
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            _=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.intelligent,repair:true)
            XCTAssertTrue(try journal.pending().contains{$0.id==before.first?.id})
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
        }
    }

    /// Read-only counts on actual lifecycle evidence, not age-based pruning.
    private func v0199ProtectionMetrics(_ path:String, phase:String)throws {
        let exceptions=try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;")
        let guards=try scalar(path,"SELECT COUNT(*) FROM selective_name_guard;")
        let detached=try scalar(path,"SELECT COUNT(*) FROM selective_name_detached;")
        let orphanGuards=try scalar(path,"SELECT COUNT(*) FROM selective_name_guard g LEFT JOIN selective_name_exception e ON e.id=g.exception_id WHERE e.id IS NULL;")
        let orphanDetached=try scalar(path,"SELECT COUNT(*) FROM selective_name_detached d LEFT JOIN selective_name_exception e ON e.id=d.exception_id WHERE e.id IS NULL;")
        XCTAssertEqual(orphanGuards,0)
        XCTAssertEqual(orphanDetached,0)
        print("V0199_PROTECTION phase=\(phase) exceptions=\(exceptions) guards=\(guards) detached=\(detached) orphan_guards=\(orphanGuards) orphan_detached=\(orphanDetached)")
    }

    /// Disposable synthetic pressure fixture. Rows deliberately do NOT claim
    /// valid publication proof and must never be used for actual transfers.
    /// This probes read-only diagnostic behavior at the reported row counts.
    func testV0199DiagnosticPressurePreservesProtectionEvidence()throws {
        guard ProcessInfo.processInfo.environment["MACSYNC_V0199_PRESSURE"]=="1" else {throw XCTSkip("Synthetic pressure opt-in")}
        try lab { _,_,path,_,journal in
            var handle:OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(path,&handle,SQLITE_OPEN_READWRITE,nil),SQLITE_OK)
            let db=try XCTUnwrap(handle)
            defer {sqlite3_close(db)}
            func exec(_ sql:String)throws {
                guard sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK else {throw JournalError.database(String(cString:sqlite3_errmsg(db)))}
            }
            try exec("""
                BEGIN IMMEDIATE;
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<95268)
                INSERT INTO selective_name_exception(id,root_id,source_binding,target_binding,original_path,kind,state)
                SELECT i,'photos','synthetic-source','synthetic-target','synthetic/folder-'||i,'directory','missing' FROM n;
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<95271)
                INSERT INTO selective_name_guard(exception_id,root_id,path,folded)
                SELECT ((i-1)%95268)+1,'photos','synthetic/guard-'||i,'synthetic/guard-'||i FROM n;
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<417539)
                INSERT INTO selective_name_detached(exception_id,relative_path,kind,file_size,modified_at)
                SELECT ((i-1)%95268)+1,'synthetic/photo-'||i||'.jpg','file',64,1700000000 FROM n;
                COMMIT;
                """)
            let before=try journal.pending()
            try v0199ProtectionMetrics(path,phase:"synthetic_before")
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception;"),95268)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_guard;"),95271)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_detached;"),417539)
            let diagnostic=DatabaseDiagnosticSnapshot.collect(databasePath:path)
            print("V0199_PRESSURE complete=\(diagnostic.complete) seconds=\(diagnostic.elapsedSeconds) bytes=\(diagnostic.databaseBytes ?? -1) wal_bytes=\(diagnostic.walBytes ?? -1)")
            for (table,expected) in [("selective_name_exception",Int64(95268)),("selective_name_guard",95271),("selective_name_detached",417539)] {
                if let measured=diagnostic.counts[table] {XCTAssertEqual(measured,expected)}
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM "+table+";"),expected)
            }
            XCTAssertEqual(try journal.pending(),before)
            try v0199ProtectionMetrics(path,phase:"synthetic_after")
            print("V0199_PRESSURE_DONE evidence_preserved=true queue_preserved=true")
        }
    }

    func testRepeated1200ManualCorrectionsPreserveNewFiles()throws {
        guard ProcessInfo.processInfo.environment["MACSYNC_SELECTIVE_BULK"]=="1" else { throw XCTSkip("Bulk selective lab opt-in") }
        try lab { source,_,path,inventory,journal in
            let fm=FileManager.default
            for batch in 0..<2 {
                let root=source.appendingPathComponent("batch-\(batch)")
                try fm.createDirectory(at:root,withIntermediateDirectories:false)
                // Ensure the batch root is known before creating new
                // incompatible file identities; only these may be retired.
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:root,eventID:UInt64(batch*3+1))
                Thread.sleep(forTimeInterval:0.03)
                let start=ProcessInfo.processInfo.systemUptime
                for index in 0..<1200 {
                    try Data("batch-\(batch)-\(index)".utf8).write(to:root.appendingPathComponent("photo-\(index).jpg."))
                }
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:root,eventID:UInt64(batch*3+2))
                for index in 0..<1200 {
                    try fm.moveItem(at:root.appendingPathComponent("photo-\(index).jpg."),to:root.appendingPathComponent("photo-\(index).jpg"))
                }
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:root,eventID:UInt64(batch*3+3))
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM change_queue WHERE completed=0 AND relative_path LIKE 'batch-\(batch)/%' AND kind='upsert';"),1200)
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM change_queue WHERE completed=0 AND relative_path LIKE 'batch-\(batch)/%' AND kind='delete';"),0)
                for index in 0..<1200 {
                    XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("photo-\(index).jpg")),Data("batch-\(batch)-\(index)".utf8))
                }
                try v0199ProtectionMetrics(path,phase:"manual_batch_\(batch+1)")
                print("SELECTIVE_BULK batch=\(batch+1) names=1200 seconds=\(ProcessInfo.processInfo.systemUptime-start)")
            }
            let reopened=try ChangeJournal(path:path)
            XCTAssertEqual(try reopened.pending(limit:10000).filter{$0.kind == .upsert && $0.relativePath.hasPrefix("batch-")}.count,2402)
            XCTAssertEqual(try journal.pending(limit:10000).filter{$0.kind == .delete}.count,0)
        }
    }

    func testRepeated1200AutomaticSourceOnlyBatchesWithStopResumeAndCopies()throws {
        guard ProcessInfo.processInfo.environment["MACSYNC_SELECTIVE_BULK"]=="1" else { throw XCTSkip("Bulk selective lab opt-in") }
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let log=try SyncActivityLog(path:path)
            let count=1200
            for batch in 0..<2 {
                let name="auto-\(batch)",root=source.appendingPathComponent(name)
                for group in 0..<30 {
                    try fm.createDirectory(at:root.appendingPathComponent("group-\(group)"),withIntermediateDirectories:true)
                }
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:root,eventID:UInt64(batch*3+1))
                Thread.sleep(forTimeInterval:0.03)
                for index in 0..<count {
                    try Data("auto-\(batch)-\(index)".utf8).write(to:root.appendingPathComponent("group-\(index/40)/photo-\(index)?.jpg"))
                }
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:root,eventID:UInt64(batch*3+2))
                let rows=try inventory.incompatibleNames(rootID:"photos",sourcePath:source.path)
                XCTAssertEqual(rows.count,count)
                XCTAssertTrue(rows.allSatisfy{$0.side == .source})
                let tick=ProcessInfo.processInfo.systemUptime
                let before=try LocalScanner.scan(root:target)
                var progress=0
                let first=try NameRectification.executeLocal(items:rows,roots:["photos":source.path],journal:journal,log:log,
                    onProgress:{done,_ in progress=done},shouldContinue:{batch==0 || progress<600})
                if batch==1 {
                    XCTAssertTrue(first.cancelled)
                    XCTAssertEqual(first.sourceRenamed,600)
                    let reopened=try ChangeJournal(path:path)
                    _=try inventory.reconcile(rootID:"photos",root:source,subtree:root,eventID:UInt64(batch*3+2))
                    let remaining=try NameRectification.localMaintenanceRows(
                        inventory.incompatibleNames(rootID:"photos",sourcePath:source.path),journal:reopened)
                    XCTAssertEqual(remaining.count,600)
                    let resumed=try NameRectification.executeLocal(items:remaining,roots:["photos":source.path],journal:reopened,log:log)
                    XCTAssertEqual(resumed.sourceRenamed,600)
                    XCTAssertEqual(resumed.failed,0)
                } else { XCTAssertEqual(first.sourceRenamed,count) }
                XCTAssertEqual(first.failed,0)
                let rectificationSeconds=ProcessInfo.processInfo.systemUptime-tick
                XCTAssertFalse(try journal.hasPendingNameRectification())
                XCTAssertEqual(try LocalScanner.scan(root:target),before)
                _=try inventory.reconcile(rootID:"photos",root:source,subtree:root,eventID:UInt64(batch*3+3))
                XCTAssertTrue(try inventory.incompatibleNames(rootID:"photos",sourcePath:source.path).isEmpty)
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM change_queue WHERE completed=0 AND kind='delete';"),0)
                XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM change_queue WHERE completed=0 AND kind='upsert';"),1231)
                let copyTick=ProcessInfo.processInfo.systemUptime
                let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0)
                let result=try worker.runCycle(enabled:true)
                XCTAssertEqual(result.copied,1231)
                XCTAssertEqual(result.failed,0)
                XCTAssertTrue(try journal.pending(limit:10000).isEmpty)
                for index in 0..<count {
                    let relative="\(name)/group-\(index/40)/photo-\(index)-.jpg"
                    let expected=Data("auto-\(batch)-\(index)".utf8)
                    XCTAssertEqual(try Data(contentsOf:source.appendingPathComponent(relative)),expected)
                    XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent(relative)),expected)
                }
                let report=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
                XCTAssertEqual(report.bytesRead,0)
                XCTAssertEqual(report.queuedRepairs,0)
                XCTAssertTrue(try journal.pending().isEmpty)
                try v0199ProtectionMetrics(path,phase:"automatic_batch_\(batch+1)")
                print("SELECTIVE_AUTO_SOURCE_ONLY batch=\(batch+1) corrected=\(count) rectification_seconds=\(rectificationSeconds) sync_audit_seconds=\(ProcessInfo.processInfo.systemUptime-copyTick)")
            }
        }
    }

    func testInterruptedCorrectedPublicationKeepsOldCopyUntilRecovery()throws {
        try lab { source,target,path,inventory,journal in
            let fm=FileManager.default
            let original=source.appendingPathComponent("phone"),bad=source.appendingPathComponent("phone."),
                corrected=source.appendingPathComponent("corrected")
            try fm.moveItem(at:original,to:bad)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:original,eventID:1)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            try fm.moveItem(at:bad,to:corrected)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:3)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:corrected,eventID:4)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let log=try SyncActivityLog(path:path)
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0)
            worker.checkpoint={phase,url in
                if phase == .afterPublish && url.lastPathComponent=="photo-0.jpg" { throw MountedCopyError.copyFailed(5) }
            }
            _=try worker.runCycle(enabled:true)
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.relativePath=="corrected/sub/photo-0.jpg" && $0.kind == .upsert})
            XCTAssertGreaterThan(try scalar(path,"SELECT COUNT(*) FROM publication_intents;"),0)
            let old=try journal.pending(limit:100).filter{$0.kind == .delete}
            XCTAssertEqual(old.count,10)
            _=try ArchiveAudit(journal:journal,mappings:[map]).run(mode:.quick,repair:true)
            for job in old { XCTAssertFalse(try journal.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
            let reopened=try ChangeJournal(path:path)
            let recovery=try MountedFolderCopyWorker(journal:reopened,log:log,mappings:[map],minimumStableAge:0,
                now:{Date().addingTimeInterval(86400)})
            _=try recovery.runCycle(enabled:true)
            XCTAssertFalse(try reopened.pending(limit:100).contains{$0.kind == .upsert})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM publication_intents;"),0)
            _=try ArchiveAudit(journal:reopened,mappings:[map]).run(mode:.quick,repair:true)
            for job in old { XCTAssertTrue(try reopened.deletionIsCurrent(id:job.id,rootID:job.rootID,relativePath:job.relativePath)) }
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("corrected/sub/photo-0.jpg")),Data([0]))
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/sub/photo-0.jpg")),Data([0]))
        }
    }

    func testObsoleteInvalidJobMarkerIsRemovedWithoutDroppingGuard()throws {
        try lab { source,target,path,inventory,journal in
            let file=source.appendingPathComponent("new?.jpg")
            Thread.sleep(forTimeInterval:0.03)
            try Data([1]).write(to:file)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:file,eventID:1)
            let old=try XCTUnwrap(try journal.pending().first{$0.relativePath=="new?.jpg"})
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE job_id=\(old.id);"),1)
            // An in-place edit intentionally retains the proven pending job
            // in v0.19.8. Exercise actual obsolescence, not a content edit.
            let before=try XCTUnwrap(LocalScanner.scan(root:source,subtree:file,collectSourceLineageIdentity:true).first?.sourceLineageIdentity)
            try FileManager.default.moveItem(at:file,to:source.deletingLastPathComponent().appendingPathComponent("obsolete-marker-retained-inode"))
            try Data([1,2]).write(to:file)
            let after=try XCTUnwrap(LocalScanner.scan(root:source,subtree:file,collectSourceLineageIdentity:true).first?.sourceLineageIdentity)
            XCTAssertNotEqual(before,after)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:file,eventID:2)
            let new=try XCTUnwrap(try journal.pending().first{$0.relativePath=="new?.jpg"})
            XCTAssertNotEqual(new.id,old.id)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_invalid_upload WHERE job_id IN (\(old.id),\(new.id));"),0)
            // The old identity is missing; the replacement is a distinct
            // incompatible identity. Both vetoes are intentional. Check
            // actual owner/state/identity rather than an old row count.
            let beforeHex=try SourceNameLineageStore.identityBytes(before).map{String(format:"%02X",$0)}.joined()
            let afterHex=try SourceNameLineageStore.identityBytes(after).map{String(format:"%02X",$0)}.joined()
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='new?.jpg';"),2)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception e JOIN selective_name_guard g ON g.exception_id=e.id AND g.root_id=e.root_id WHERE e.root_id='photos' AND e.original_path='new?.jpg' AND e.kind='file' AND e.state='missing' AND e.current_path IS NULL AND hex(e.identity)='\(beforeHex)' AND g.path='new?.jpg';"),1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception e JOIN selective_name_guard g ON g.exception_id=e.id AND g.root_id=e.root_id JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.current_path AND f.lineage_observed_identity=e.identity WHERE e.root_id='photos' AND e.original_path='new?.jpg' AND e.kind='file' AND e.state='incompatible' AND e.current_path='new?.jpg' AND hex(e.identity)='\(afterHex)' AND g.path='new?.jpg';"),1)

            // An unproven literal target could already exist independently.
            // Do not turn a replacement's vanished invalid name into
            // authority to remove that target. The compatible copy and
            // unrelated work must still complete in an ordinary cycle.
            let legacy=target.appendingPathComponent("new?.jpg")
            let legacyBytes=Data([99,98,97])
            try legacyBytes.write(to:legacy)
            let fixed=source.appendingPathComponent("new-.jpg")
            try FileManager.default.moveItem(at:file,to:fixed)
            let unrelated=source.appendingPathComponent("unrelated.jpg")
            try Data([7,8,9]).write(to:unrelated)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:3)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            let log=try SyncActivityLog(path:path)
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0)
            let copied=try worker.runCycle(enabled:true)
            XCTAssertEqual(copied.failed,0)
            XCTAssertFalse(copied.interrupted)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("new-.jpg")),Data([1,2]))
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("unrelated.jpg")),Data([7,8,9]))
            XCTAssertTrue(try journal.pendingUploads(limit:1).isEmpty)
            let upper=try journal.queueSequence()
            _=try journal.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:upper)
            let deletion=try XCTUnwrap(try journal.pending().first{$0.relativePath=="new?.jpg" && $0.kind == .delete})
            XCTAssertFalse(try journal.deletionIsCurrent(id:deletion.id,rootID:deletion.rootID,relativePath:deletion.relativePath))
            XCTAssertFalse(try journal.acknowledgeDeletion(id:deletion.id,rootID:deletion.rootID,relativePath:deletion.relativePath))
            XCTAssertEqual(try Data(contentsOf:legacy),legacyBytes)
            // Only the ambiguous literal deletion may remain pending.
            // No valid-path work can be starved by that protection.
            XCTAssertTrue(try journal.pending().allSatisfy{$0.relativePath=="new?.jpg" && $0.kind == .delete})
        }
    }

    func testNewInvalidAndRollbackRetainEvidenceWithoutAssumingRemoteAbsence()throws {
        try lab { source,_,path,inventory,journal in
            let fm=FileManager.default
            let bad=source.appendingPathComponent("new:"),fixed=source.appendingPathComponent("new")
            try fm.createDirectory(at:bad,withIntermediateDirectories:false)
            try Data([3]).write(to:bad.appendingPathComponent("file.jpg"))
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:1)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='new:';"),1)
            try fm.moveItem(at:bad,to:fixed)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:bad,eventID:2)
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:fixed,eventID:3)
            XCTAssertTrue(try journal.pending(limit:100).contains{$0.relativePath=="new/file.jpg" && $0.kind == .upsert})
            let db=URL(fileURLWithPath:path),backup=db.deletingLastPathComponent().appendingPathComponent("backup.sqlite")
            try ArchiveDatabaseSafety.backup(db,to:backup)
            XCTAssertThrowsError(try SignedRollbackTransaction.validateCompatibility(database:db))
            try SignedRollbackTransaction.validateCompatibility(database:db,allowProtectedDeletions:true)
            try SignedRollbackTransaction.preparePredecessorDatabase(database:db,allowProtectedDeletions:true)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM pragma_table_info('file_inventory');"),6)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM sqlite_master WHERE name='selective_name_exception';"),0)
            XCTAssertEqual(try scalar(path,"SELECT COUNT(*) FROM mirror_safety_lock;"),1)
            XCTAssertGreaterThan(try scalar(backup.path,"SELECT COUNT(*) FROM selective_name_exception;"),0)
            XCTAssertNoThrow(try SignedRollbackTransaction.validateCompatibility(database:db))
        }
    }
}
