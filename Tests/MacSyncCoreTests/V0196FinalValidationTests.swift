import Foundation
import SQLite3
import XCTest
@testable import MacSyncCore

/// Final validation fixtures; production files are not changed by this block.
final class V0196FinalValidationTests:XCTestCase {
    private let fm=FileManager.default
    private func scalar(_ path:String,_ sql:String)throws->Int {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(path,&handle,SQLITE_OPEN_READONLY,nil)==SQLITE_OK,let db=handle else {
            throw JournalError.database("Diagnostic open failed")
        }
        defer {sqlite3_close(db)}
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK,let q=statement else {
            throw JournalError.database(String(cString:sqlite3_errmsg(db)))
        }
        defer {sqlite3_finalize(q)}
        guard sqlite3_step(q)==SQLITE_ROW else {throw JournalError.database(String(cString:sqlite3_errmsg(db)))}
        return Int(sqlite3_column_int64(q,0))
    }
    private func put(_ path:String,under root:URL,data:Data=Data([37,42]))throws {
        let u=root.appendingPathComponent(path)
        try fm.createDirectory(at:u.deletingLastPathComponent(),withIntermediateDirectories:true)
        try data.write(to:u)
        try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:1_700_000_000)],ofItemAtPath:u.path)
    }
    private func fixture(_ smb:Bool=false,_ body:(URL,URL,URL,String)throws->Void)throws {
        let env=ProcessInfo.processInfo.environment
        let name="macsync-ci-final-"+UUID().uuidString
        let base=fm.temporaryDirectory.appendingPathComponent(name).resolvingSymlinksInPath()
        defer {try? fm.removeItem(at:base)}
        let source=base.appendingPathComponent("source")
        try fm.createDirectory(at:source,withIntermediateDirectories:true)
        var target=base.appendingPathComponent("target"),raw=target
        if smb {
            guard env["MACSYNC_V0192_REQUIRE_SMB"]=="1",env["MACSYNC_TEST_SMB_HOST"]=="127.0.0.1",
                  env["MACSYNC_TEST_SMB_SHARE"]=="MacSyncCI" else {throw XCTSkip("Disposable SMB fixture required")}
            let mount=URL(fileURLWithPath:try XCTUnwrap(env["MACSYNC_TEST_SMB_MOUNT"]))
            let binding=try DirectoryBinding.read(mount)
            XCTAssertEqual(binding.volume.fileSystem.lowercased(),"smbfs")
            XCTAssertTrue(binding.volume.isStrongIdentity)
            let f=URL(fileURLWithPath:try XCTUnwrap(env["MACSYNC_TEST_SMB_ROOT"]))
            let path=try String(contentsOf:f.appendingPathComponent("share-path"),encoding:.utf8)
                .trimmingCharacters(in:.whitespacesAndNewlines)
            guard path.hasPrefix("/private/tmp/macsync-ci-share.") else {throw JournalError.database("Unexpected test share")}
            target=mount.appendingPathComponent(name);raw=URL(fileURLWithPath:path).appendingPathComponent(name)
        }
        try fm.createDirectory(at:target,withIntermediateDirectories:false)
        try body(source,target,raw,base.appendingPathComponent("state.sqlite").path)
    }
    private func audit(_ session:SeededArchiveSession)throws->ArchiveAuditReport {
        try session.auditPreservingQueuedChanges(mode:.quick,repair:true,queueMirrorExtras:true,reconcileOrdinaryJobs:true)
    }
    private func inventory(_ path:String,_ source:URL)throws->LocalInventory {
        let i=try LocalInventory(path:path)
        i.experimentalSourceNameLineage=false
        i.experimentalLineageQueueProtection=false
        i.experimentalSelectiveNameExceptions=true
        _=try i.reconcile(rootID:"photos",root:source,origin:.initialInventory)
        return i
    }
    private func rows(_ i:LocalInventory,_ source:URL,_ j:ChangeJournal)throws->[IncompatibleName] {
        try NameRectification.localMaintenanceRows(i.incompatibleNames(rootID:"photos",sourcePath:source.path),journal:j)
    }
    private func setup(_ source:URL,_ target:URL,_ path:String)throws->(LocalInventory,ChangeJournal,MountedFolderMapping,SeededArchiveSession) {
        let i=try inventory(path,source),j=try ChangeJournal(path:path)
        j.experimentalSourceNameLineage=false
        let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
        try j.verifyDirectoryBindings([map],allowNewTarget:true)
        let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:[map])
        _=try audit(session)
        return (i,j,map,session)
    }
    private func worker(_ j:ChangeJournal,_ map:MountedFolderMapping,_ path:String)throws->MountedFolderCopyWorker {
        // Native engine for metadata-focused benchmark and large fixture;
        // previous reproduction suites already exercised pinned Rclone.
        try MountedFolderCopyWorker(journal:j,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0)
    }
    private func pendingDeletes(_ path:String)throws->Int {
        try scalar(path,"SELECT COUNT(*) FROM change_queue WHERE completed=0 AND kind='delete'")
    }
    // Identical fixture and test source on published 0.19.6 and candidate.
    // 1000 objects exactly, 200 changed by rectification, no bulk suite.
    func testV0197Benchmark1000Local()throws {
        try fixture { source,target,_,path in
            for group in 0..<100 {
                let folder=group<20 ? "phone-\(group) ":"phone-\(group)"
                for k in 0..<9 {
                    let rel=folder+"/p-\(k).jpg"
                    try put(rel,under:source)
                    if group>=20 {try put(rel,under:target)}
                }
            }
            let (i,j,map,session)=try setup(source,target,path)
            let names=try rows(i,source,j)
            XCTAssertEqual(names.count,20)
            let start=ProcessInfo.processInfo.systemUptime
            let rect=try NameRectification.executeLocal(items:names,roots:["photos":source.path],journal:j,log:SyncActivityLog(path:path))
            XCTAssertEqual(rect.sourceRenamed,20)
            XCTAssertEqual(rect.failed,0)
            _=try i.reconcile(rootID:"photos",root:source,eventID:1)
            let rectSeconds=ProcessInfo.processInfo.systemUptime-start
            let copyStart=ProcessInfo.processInfo.systemUptime
            let copied=try worker(j,map,path).runCycle(enabled:true)
            let copySeconds=ProcessInfo.processInfo.systemUptime-copyStart
            XCTAssertEqual(copied.copied,200)
            XCTAssertEqual(copied.failed,0)
            let before=try pendingDeletes(path)
            var visited=0
            let reconcileStart=ProcessInfo.processInfo.systemUptime
            let retired=try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),onProbe:{_,_,n in visited+=n})
            let reconcileSeconds=ProcessInfo.processInfo.systemUptime-reconcileStart
            XCTAssertEqual(retired,before)
            XCTAssertEqual(try pendingDeletes(path),0)
            XCTAssertLessThanOrEqual(visited,200)
            let idleStart=ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),onProbe:{_,_,_ in XCTFail("Idle cycle must not probe filesystem")}),0)
            let idle=ProcessInfo.processInfo.systemUptime-idleStart
            for group in 0..<100 {
                for k in 0..<9 {
                    XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone-\(group)/p-\(k).jpg")),Data([37,42]))
                }
            }
            let report=try audit(session)
            XCTAssertEqual(report.bytesRead,0)
            XCTAssertEqual(report.queuedRepairs,0)
            print("V0197_BENCH total=1000 affected=200 rect=\(rectSeconds) copy=\(copySeconds) reconcile=\(reconcileSeconds) idle=\(idle) before=\(before) retired=\(retired) pending=0 target_rows=\(visited)")
        }
    }


    // Benchmark the exact failing repeated-spelling scenario with one
    // initial audit only. Same native engine, fixture and test source on
    // 0.19.7 and candidate; baseline may retain its known obsolete deletes.
    func testV0198BenchmarkRepeated1000Local()throws {
        try fixture { source,target,_,path in
            let baseline=ProcessInfo.processInfo.environment["MACSYNC_V0198_BENCH_BASELINE"]=="1"
            for group in 0..<100 {
                let folder=group<20 ? "phone-\(group) ":"phone-\(group)"
                for k in 0..<9 {
                    let rel=folder+"/p-\(k).jpg"
                    try put(rel,under:source)
                    if group>=20 {try put(rel,under:target)}
                }
            }
            let (i,j,map,_)=try setup(source,target,path)
            let w=try worker(j,map,path)
            for phase in 0..<2 {
                let start=ProcessInfo.processInfo.systemUptime
                if phase==1 {
                    for group in 0..<20 {
                        try fm.moveItem(at:source.appendingPathComponent("phone-\(group)"),to:source.appendingPathComponent("phone-\(group) "))
                    }
                    _=try i.reconcile(rootID:"photos",root:source,eventID:2)
                }
                let names=try rows(i,source,j)
                XCTAssertEqual(names.count,20)
                let rect=try NameRectification.executeLocal(items:names,roots:["photos":source.path],journal:j,log:SyncActivityLog(path:path))
                XCTAssertEqual(rect.sourceRenamed,20);XCTAssertEqual(rect.failed,0)
                _=try i.reconcile(rootID:"photos",root:source,eventID:phase==0 ? 1:3)
                let rectSeconds=ProcessInfo.processInfo.systemUptime-start
                let copyStart=ProcessInfo.processInfo.systemUptime
                let copied=try w.runCycle(enabled:true)
                let copySeconds=ProcessInfo.processInfo.systemUptime-copyStart
                XCTAssertEqual(copied.failed,0)
                XCTAssertTrue(try j.pendingUploads(limit:1).isEmpty)
                let before=try pendingDeletes(path)
                var visited=0
                let checkStart=ProcessInfo.processInfo.systemUptime
                let retired=try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),onProbe:{_,_,n in visited+=n})
                let checkSeconds=ProcessInfo.processInfo.systemUptime-checkStart
                let pending=try pendingDeletes(path)
                let active=try scalar(path,"SELECT COUNT(*) FROM selective_name_exception")
                let idleStart=ProcessInfo.processInfo.systemUptime
                var idleVisited=0
                _=try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),onProbe:{_,_,n in idleVisited+=n})
                let idle=ProcessInfo.processInfo.systemUptime-idleStart
                if phase==0 || !baseline {
                    XCTAssertEqual(pending,0)
                    XCTAssertEqual(active,0)
                    XCTAssertEqual(idleVisited,0)
                }
                XCTAssertLessThanOrEqual(visited,200)
                for group in 0..<100 {
                    for k in 0..<9 {
                        XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone-\(group)/p-\(k).jpg")),Data([37,42]))
                    }
                }
                print("V0198_BENCH phase=\(phase==0 ? "initial":"repeated") total=1000 affected=200 rect=\(rectSeconds) copy=\(copySeconds) reconcile=\(checkSeconds) idle=\(idle) before=\(before) retired=\(retired) pending=\(pending) active=\(active) target_rows=\(visited) idle_rows=\(idleVisited)")
            }
        }
    }

    func testBenchmark1000Local()throws {
        try fixture { source,target,_,path in
            // Exactly 1,000 objects, 200 affected, 800 unchanged. Match
            // contents and metadata independently of the copy worker.
            for group in 0..<100 {
                let folder=group<20 ? "phone-\(group) ":"phone-\(group)"
                for k in 0..<9 {
                    let rel=folder+"/p-\(k).jpg"
                    try put(rel,under:source)
                    if group>=20 {try put(rel,under:target)}
                }
            }
            let (i,j,map,session)=try setup(source,target,path)
            let names=try rows(i,source,j)
            XCTAssertEqual(names.count,20)
            XCTAssertTrue(try j.pending().isEmpty)
            let rectStart=ProcessInfo.processInfo.systemUptime
            let result=try NameRectification.executeLocal(items:names,roots:["photos":source.path],journal:j,log:SyncActivityLog(path:path))
            XCTAssertEqual(result.sourceRenamed,20)
            XCTAssertEqual(result.failed,0)
            _=try i.reconcile(rootID:"photos",root:source,eventID:1)
            let rectSeconds=ProcessInfo.processInfo.systemUptime-rectStart
            let copyStart=ProcessInfo.processInfo.systemUptime
            let copy=try worker(j,map,path).runCycle(enabled:true)
            let copySeconds=ProcessInfo.processInfo.systemUptime-copyStart
            XCTAssertEqual(copy.copied,200)
            XCTAssertEqual(copy.failed,0)
            XCTAssertEqual(try pendingDeletes(path),200)
            let start=ProcessInfo.processInfo.systemUptime
            #if MACSYNC_V0196_BASELINE
            let report=try audit(session)
            let resolved=200-(try pendingDeletes(path))
            print("FINAL_BENCH version=0.19.5 total=1000 affected=200 rect=\(rectSeconds) copy=\(copySeconds) reconcile=\(ProcessInfo.processInfo.systemUptime-start) resolved=\(resolved) pending=\(try pendingDeletes(path)) audit_rows=\(report.findings.count) hash_bytes=\(report.bytesRead)")
            XCTAssertEqual(resolved,0)
            #else
            var visits=0
            let resolved=try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),onProbe:{_,_,b in visits+=b})
            let elapsed=ProcessInfo.processInfo.systemUptime-start
            XCTAssertEqual(resolved,200)
            XCTAssertEqual(visits,200)
            XCTAssertEqual(try pendingDeletes(path),0)
            let idle=ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),onProbe:{_,_,_ in XCTFail("Idle cycle must not probe filesystem")}),0)
            print("FINAL_BENCH version=0.19.6 total=1000 affected=200 rect=\(rectSeconds) copy=\(copySeconds) reconcile=\(elapsed) resolved=\(resolved) pending=0 target_rows=\(visits) idle=\(ProcessInfo.processInfo.systemUptime-idle)")
            let report=try audit(session)
            XCTAssertEqual(report.bytesRead,0)
            XCTAssertEqual(report.queuedRepairs,0)
            #endif
            for group in 0..<100 {
                XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone-\(group)/p-0.jpg")),Data([37,42]))
            }
        }
    }

    #if !MACSYNC_V0196_BASELINE
    func testStreamed5001AndCancellationLocal()throws {
        try fixture { source,target,_,path in
            // 5,001 objects in one invalid subtree, NOT a speed benchmark.
            // Empty directories make the limit test inexpensive and exact.
            let bad=source.appendingPathComponent("bulk "),good=source.appendingPathComponent("bulk")
            try fm.createDirectory(at:bad,withIntermediateDirectories:false)
            for k in 0..<5000 {try fm.createDirectory(at:bad.appendingPathComponent("d-\(k)"),withIntermediateDirectories:false)}
            let (i,j,map,session)=try setup(source,target,path)
            try fm.moveItem(at:bad,to:good)
            _=try i.reconcile(rootID:"photos",root:source,eventID:1)
            let copy=try worker(j,map,path).runCycle(enabled:true)
            XCTAssertEqual(copy.copied,5001);XCTAssertEqual(copy.failed,0)
            XCTAssertEqual(try pendingDeletes(path),5001)
            let sequence=try j.queueSequence()
            var checks=0
            XCTAssertThrowsError(try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:sequence,
                shouldContinue:{checks+=1;return checks<1500}))
            XCTAssertEqual(try pendingDeletes(path),5001)
            let reopened=try ChangeJournal(path:path)
            var visited=0
            let retired=try reopened.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:sequence,
                onProbe:{_,a,b in XCTAssertEqual(a,5001);visited+=b})
            XCTAssertEqual(retired,5001)
            XCTAssertEqual(visited,5001)
            XCTAssertEqual(try pendingDeletes(path),0)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath:target.appendingPathComponent("bulk").path).count,5000)
            _=try audit(session)
            XCTAssertEqual(try pendingDeletes(path),0)
            print("FINAL_STREAM affected=5001 cancelled_pending=5001 resumed=\(retired) pending=0 preserved=5001")
        }
    }
    func testRealFSEventsFileAndFolderRectificationLocal()throws {
        try fixture { source,target,_,path in
            try put("keep.jpg",under:source);try put("keep.jpg",under:target)
            let (i,j,map,_)=try setup(source,target,path)
            let ready=expectation(description:"Real FSEvents ready")
            ready.assertForOverFulfill=false
            let monitor=LocalMonitorService { u in if u.monitoring {ready.fulfill()} }
            monitor.start(roots:[MonitorRoot(id:"photos",url:source)],databasePath:path)
            defer {
                monitor.stop()
                let stopped=expectation(description:"Monitor stopped")
                monitor.afterStopped{stopped.fulfill()}
                wait(for:[stopped],timeout:20)
            }
            wait(for:[ready],timeout:20)
            XCTAssertTrue(monitor.safetyGate.isReady)
            Thread.sleep(forTimeInterval:0.3)
            func eventually(_ query:String,_ expected:Int)throws {
                let end=Date().addingTimeInterval(20)
                while Date()<end {
                    if monitor.safetyGate.isReady,(try? scalar(path,query))==expected {return}
                    Thread.sleep(forTimeInterval:0.1)
                }
                XCTAssertEqual(try scalar(path,query),expected)
                XCTAssertTrue(monitor.safetyGate.isReady)
            }
            try put("newfolder /child.jpg",under:source)
            try put("end.jpg ",under:source)
            try put("point.jpg.",under:source)
            try put("allowed .jpg",under:source)
            try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",3)
            let names=try rows(i,source,j)
            XCTAssertEqual(Set(names.map(\.name)),Set(["newfolder ","end.jpg ","point.jpg."]))
            let result=try monitor.rectifyQueuedNames(names,pendingOnly:false,shouldContinue:{true})
            XCTAssertEqual(result.sourceRenamed,3)
            XCTAssertEqual(result.failed,0)
            try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",0)
            let copy=try worker(j,map,path).runCycle(enabled:true,shouldContinue:{monitor.safetyGate.isReady})
            XCTAssertEqual(copy.failed,0)
            try eventually("SELECT COUNT(*) FROM change_queue WHERE completed=0 AND kind='upsert'",0)
            let retired=try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),shouldContinue:{monitor.safetyGate.isReady})
            let residual=try j.pending(limit:1000)
            print("V0197_REAL_MONITOR retired=\(retired) pending=\(residual.count) gate=\(monitor.safetyGate.isReady)")
            for job in residual {
                print("V0197_REAL_MONITOR_JOB id=\(job.id) kind=\(job.kind) path=\(job.relativePath.debugDescription)")
            }
            var h:OpaquePointer?
            if sqlite3_open_v2(path,&h,SQLITE_OPEN_READONLY,nil)==SQLITE_OK,let db=h {
                defer {sqlite3_close(db)}
                for sql in ["SELECT id,original_path,current_path,state,observed_sequence FROM selective_name_exception ORDER BY id",
                            "SELECT exception_id,path FROM selective_name_guard ORDER BY exception_id,path",
                            "SELECT exception_id,path FROM selective_retired_invalid ORDER BY exception_id,path",
                            "SELECT root_id,path FROM selective_smb_quarantine ORDER BY root_id,path",
                            "SELECT job_id,path FROM selective_invalid_upload ORDER BY job_id"] {
                    var stmt:OpaquePointer?
                    if sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK,let q=stmt {
                        while sqlite3_step(q)==SQLITE_ROW {
                            let fields=(0..<sqlite3_column_count(q)).map { col in
                                sqlite3_column_text(q,col).map{String(cString:$0)} ?? "NULL"
                            }
                            print("V0197_REAL_MONITOR_SQL \(fields)")
                        }
                        sqlite3_finalize(q)
                    }
                }
            }
            XCTAssertEqual(try pendingDeletes(path),0)
            for name in ["newfolder/child.jpg","end.jpg","point.jpg-","allowed .jpg","keep.jpg"] {
                XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent(name)),Data([37,42]))
            }
            print("FINAL_FSEVENTS corrected=3 pending=\(try pendingDeletes(path))")
        }
    }
    func testTargetedMutationAndLegacySafetyLocal()throws {
        try fixture { source,target,_,path in
            try put("phone /child.jpg",under:source)
            let (i,j,map,session)=try setup(source,target,path)
            try fm.moveItem(at:source.appendingPathComponent("phone "),to:source.appendingPathComponent("phone"))
            _=try i.reconcile(rootID:"photos",root:source,eventID:1)
            XCTAssertEqual(try worker(j,map,path).runCycle(enabled:true).copied,2)
            let before=try pendingDeletes(path)
            XCTAssertEqual(before,2)
            // Race: mutate and commit a newer event after probe, before
            // retirement. The old queue checkpoint must be rejected.
            var changed=false
            let retired=try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence(),onProbe:{_,_,_ in
                if !changed {
                    changed=true
                    do {
                        try self.put("phone/child.jpg",under:source,data:Data([99,100,101]))
                        _=try i.reconcile(rootID:"photos",root:source,eventID:2)
                    } catch {XCTFail("Race fixture: \(error)")}
                }
            })
            XCTAssertTrue(changed)
            XCTAssertEqual(retired,0)
            XCTAssertEqual(try pendingDeletes(path),before)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/child.jpg")),Data([37,42]))
            XCTAssertEqual(try worker(j,map,path).runCycle(enabled:true).failed,0)
            try put("phone /legacy.jpg",under:target,data:Data([55]))
            XCTAssertEqual(try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence()),0)
            _=try audit(session)
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone /legacy.jpg")),Data([55]))
            XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("phone/child.jpg")),Data([99,100,101]))
            XCTAssertGreaterThan(try pendingDeletes(path),0)
            print("FINAL_RACE stale_retirement=0 legacy_preserved=true corrected_preserved=true")
        }
    }
    func testLegacyLiteralSMBProtected()throws {
        try fixture(true) { source,target,raw,path in
            try put("phone /child.jpg",under:source)
            let (i,j,map,session)=try setup(source,target,path)
            let consent=try MirrorAuthorization.capture(journal:j,mappings:[map])
            try fm.moveItem(at:source.appendingPathComponent("phone "),to:source.appendingPathComponent("phone"))
            _=try i.reconcile(rootID:"photos",root:source,eventID:1)
            let helper=URL(fileURLWithPath:try XCTUnwrap(ProcessInfo.processInfo.environment["MACSYNC_TEST_RCLONE"]))
            let copy=try MountedFolderCopyWorker(journal:j,log:SyncActivityLog(path:path),mappings:[map],minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            XCTAssertEqual(try copy.runCycle(enabled:true).copied,2)
            // Raw server view can expose names that the SMB client hides.
            try put("phone /legacy.jpg",under:raw,data:Data([55]))
            let retired=try j.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:j.queueSequence())
            _=try audit(session)
            let mirror=try MirrorDeletionWorker(journal:j,manifest:RecoveryManifest(path:path),log:SyncActivityLog(path:path),mappings:[map],
                policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),authorization:consent,
                transferEngine:.rcloneDirect(helper))
            let result=try mirror.runCycle(pageSize:100)
            XCTAssertEqual(result.removed,0)
            XCTAssertEqual(result.directories,0)
            XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("phone /legacy.jpg")),Data([55]))
            XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("phone/child.jpg")),Data([37,42]))
            print("FINAL_SMB_LEGACY retired=\(retired) pending=\(try pendingDeletes(path)) raw_legacy_preserved=true")
        }
    }
    #endif
}
