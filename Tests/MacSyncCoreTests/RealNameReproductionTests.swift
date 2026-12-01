import Foundation
import SQLite3
import XCTest
@testable import MacSyncCore

/// Reproduction only, no production changes. Failures are expected evidence.
final class RealNameReproductionTests: XCTestCase {
    private let fm=FileManager.default
    private func scalarForReproduction(_ path:String,_ sql:String)throws->Int {
        var handle:OpaquePointer?
        guard sqlite3_open_v2(path,&handle,SQLITE_OPEN_READONLY,nil)==SQLITE_OK,let db=handle else {
            throw JournalError.database("Diagnostic open failed")
        }
        defer {sqlite3_close(db)}
        var stmt:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK,let q=stmt else {
            throw JournalError.database(String(cString:sqlite3_errmsg(db)))
        }
        defer {sqlite3_finalize(q)}
        guard sqlite3_step(q)==SQLITE_ROW else {throw JournalError.database("Diagnostic scalar failed")}
        return Int(sqlite3_column_int64(q,0))
    }
    private func dumpState(_ path:String,_ journal:ChangeJournal,_ label:String)throws {
        let jobs=try journal.pending(limit:1000)
        print("NAME_REPRO phase=\(label) pending=\(jobs.count) deletes=\(jobs.filter{$0.kind == .delete}.count)")
        for j in jobs {
            let current = j.kind == .delete ? try journal.deletionIsCurrent(id:j.id,rootID:j.rootID,relativePath:j.relativePath) : true
            print("NAME_REPRO_JOB phase=\(label) id=\(j.id) kind=\(j.kind) path=\(j.relativePath.debugDescription) current=\(current)")
        }
        var h:OpaquePointer?
        guard sqlite3_open_v2(path,&h,SQLITE_OPEN_READONLY,nil)==SQLITE_OK,let db=h else {
            throw JournalError.database("Diagnostic open failed")
        }
        defer {sqlite3_close(db)}
        for sql in ["SELECT id,root_id,original_path,current_path,state,observed_sequence FROM selective_name_exception ORDER BY id",
                    "SELECT exception_id,root_id,path FROM selective_name_guard ORDER BY exception_id,path",
                    "SELECT COUNT(*) FROM selective_invalid_upload",
                    "SELECT exception_id,path FROM selective_retired_invalid ORDER BY exception_id,path",
                    "SELECT root_id,path FROM selective_smb_quarantine ORDER BY root_id,path",
                    "SELECT root_id,relative_path,kind,reason FROM source_name_members WHERE reason<>'' ORDER BY relative_path"] {
            var st:OpaquePointer?
            if sqlite3_prepare_v2(db,sql,-1,&st,nil)==SQLITE_OK,let q=st {
                while sqlite3_step(q)==SQLITE_ROW {
                    let row=(0..<sqlite3_column_count(q)).map{ i in
                        sqlite3_column_text(q,i).map{String(cString:$0)} ?? "NULL"
                    }
                    print("NAME_REPRO_SQL \(row)")
                }
                sqlite3_finalize(q)
            }
        }
    }
    private func withFixture(smb:Bool,_ body:(URL,URL,URL,String,URL)throws->Void)throws {
        let env=ProcessInfo.processInfo.environment
        let helper=URL(fileURLWithPath:try XCTUnwrap(env["MACSYNC_TEST_RCLONE"]))
        XCTAssertTrue(fm.isExecutableFile(atPath:helper.path))
        let name="macsync-ci-name-repro-"+UUID().uuidString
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
            let fixture=URL(fileURLWithPath:try XCTUnwrap(env["MACSYNC_TEST_SMB_ROOT"]))
            let rawPath=try String(contentsOf:fixture.appendingPathComponent("share-path"),encoding:.utf8)
                .trimmingCharacters(in:.whitespacesAndNewlines)
            guard rawPath.hasPrefix("/private/tmp/macsync-ci-share.") else {throw JournalError.database("Unexpected test share")}
            target=mount.appendingPathComponent(name)
            raw=URL(fileURLWithPath:rawPath).appendingPathComponent(name)
        }
        try fm.createDirectory(at:target,withIntermediateDirectories:false)
        try body(source,target,raw,base.appendingPathComponent("state.sqlite").path,helper)
    }
    private func put(_ path:String,under root:URL)throws {
        let url=root.appendingPathComponent(path)
        try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(path.utf8).write(to:url)
        // Avoid stability-age effects and compare exact bytes on destination.
        try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:1_700_000_000)],ofItemAtPath:url.path)
    }
    private func audit(_ session:SeededArchiveSession,_ mode:ArchiveAuditMode)throws {
        let result=try session.auditPreservingQueuedChanges(mode:mode,repair:true,queueMirrorExtras:true,reconcileOrdinaryJobs:true)
        print("NAME_REPRO_AUDIT mode=\(mode) findings=\(result.findings.count) queued=\(result.queuedRepairs) bytes=\(result.bytesRead)")
    }
    private func folders(smb:Bool,preexisting:Bool,automatic:Bool,legacyVisible:Bool=false,targeted:Bool=false,skipMirror:Bool=false)throws {
        try withFixture(smb:smb) { source,target,raw,path,helper in
            let bad=["52989 AX571 - ","53705 AX571 - ","53782 AX571 - ","54918 KE690 - PROTEZIONE FOTOCAMERA MAGNETICA."]
            let good=try bad.map{try XCTUnwrap(NameRectification.proposedName($0))}
            var files:[String]=[]
            for i in bad.indices {
                for k in 0..<(i==3 ? 4:3) {
                    let ext=i==3 ? ["jpg","jpg","jpg","psd"][k]:"DNG"
                    files.append(bad[i]+"/photo-\(k)."+ext)
                }
            }
            // Exact log shape: 3 valid directories + 9 files, 4 invalid
            // directories + 13 files; total 29 objects, no old target objects.
            for i in 0..<3 {for k in 0..<3 {try put("valid-\(i)/photo-\(k).jpg",under:source)}}
            if preexisting {for f in files {try put(f,under:source)}}
            let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
            inventory.experimentalSourceNameLineage=false
            inventory.experimentalLineageQueueProtection=false
            inventory.experimentalSelectiveNameExceptions=true
            journal.experimentalSourceNameLineage=false
            _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            try journal.verifyDirectoryBindings([map],allowNewTarget:true)
            let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:[map])
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            try audit(session,.quick)
            let first=try worker.runCycle(enabled:true)
            XCTAssertEqual(first.copied,12)
            XCTAssertEqual(first.failed,0)
            if !preexisting {
                try audit(session,.quick)
                Thread.sleep(forTimeInterval:0.03)
                for f in files {try put(f,under:source)}
                _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            }
            // Server-side raw directory listings are independent of SMB
            // aliases. Never treat a missing client listing as absence.
            for n in bad {XCTAssertFalse(try fm.contentsOfDirectory(atPath:raw.path).contains{Array($0.utf8)==Array(n.utf8)})}
            let consent=try MirrorAuthorization.capture(journal:journal,mappings:[map])
            let mirror=try MirrorDeletionWorker(journal:journal,manifest:RecoveryManifest(path:path),log:log,mappings:[map],
                policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),
                authorization:consent,transferEngine:.rcloneDirect(helper))
            let rows=try inventory.incompatibleNames(rootID:"photos",sourcePath:source.path)
            XCTAssertEqual(Set(rows.map(\.relativePath)),Set(bad))
            try dumpState(path,journal,"before-rectification")
            if automatic {
                let result=try NameRectification.executeLocal(items:rows,roots:["photos":source.path],journal:journal,log:log)
                XCTAssertEqual(result.sourceRenamed,4)
                XCTAssertEqual(result.failed,0)
            } else {
                for (a,b) in zip(bad,good) {try fm.moveItem(at:source.appendingPathComponent(a),to:source.appendingPathComponent(b))}
            }
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:2)
            try dumpState(path,journal,"after-rectification")
            if !targeted {
                try audit(session,.intelligent)
                try dumpState(path,journal,"after-intelligent-before-copy")
            }
            let copied=try worker.runCycle(enabled:true)
            XCTAssertEqual(copied.copied,17)
            XCTAssertEqual(copied.failed,0)
            if targeted && legacyVisible {try put(bad[0]+"/legacy-preserve.jpg",under:raw)}
            if targeted {
                let pendingBefore=try journal.pending(limit:1000).filter{$0.kind == .delete}.count
                var probes:[String]=[],localItems=0,remoteItems=0
                let retired=try journal.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:journal.queueSequence(),
                    onProbe:{name,a,b in probes.append(name);localItems+=a;remoteItems+=b})
                print("NAME_TARGETED retired=\(retired) probes=\(probes) local=\(localItems) remote=\(remoteItems)")
                XCTAssertTrue(probes.allSatisfy{good.contains($0)})
                XCTAssertLessThanOrEqual(localItems,17)
                XCTAssertLessThanOrEqual(remoteItems,17)
                if legacyVisible {
                    XCTAssertFalse(try journal.pending().isEmpty)
                    XCTAssertTrue(fm.fileExists(atPath:raw.appendingPathComponent(bad[0]+"/legacy-preserve.jpg").path))
                } else {
                    // Prevention can eliminate DELETE generation entirely;
                    // retain strict accounting for every DELETE that did exist.
                    XCTAssertEqual(retired,pendingBefore)
                    if preexisting { XCTAssertEqual(pendingBefore,17) }
                    else { XCTAssertLessThanOrEqual(pendingBefore,13) }
                    XCTAssertTrue(try journal.pending().isEmpty,"REPRO: same-cycle targeted retirement, no post-copy archive audit")
                    XCTAssertEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception"),0,"No active exception after proven corrected copy")
                }
                if !legacyVisible {
                    let again=try journal.reconcileRectifiedNamesAfterCopy(mappings:[map],throughID:journal.queueSequence(),onProbe:{_,_,_ in XCTFail("Unexpected repeat probe")})
                    XCTAssertEqual(again,0)
                }
            }
            let candidates=try journal.pending(limit:1000).filter{$0.kind == .delete}
            let acknowledged=try journal.acknowledgeAbsentAuditDeletes(candidates,mappings:[map],shouldContinue:{true})
            let deleted=skipMirror ? MirrorDeletionSummary() : try mirror.runCycle(pageSize:100,priorAbsenceCandidates:candidates)
            print("NAME_REPRO_MIRROR acknowledged=\(acknowledged) removed=\(deleted.removed) dirs=\(deleted.directories) deferred=\(deleted.deferred)")
            XCTAssertEqual(deleted.removed,0)
            XCTAssertEqual(deleted.directories,0)
            try dumpState(path,journal,"after-copy-and-mirror")
            if legacyVisible && !targeted {
                try put(bad[0]+"/legacy-preserve.jpg",under:raw)
            }
            for mode in (targeted ? [] : [ArchiveAuditMode.quick,.intelligent]) {
                try audit(session,mode)
                try dumpState(path,journal,"after-\(mode)")
            }
            let reopened=try ChangeJournal(path:path)
            try dumpState(path,reopened,"reopened")
            for f in files {
                let i=try XCTUnwrap(bad.firstIndex{f.hasPrefix($0+"/")})
                let dest=good[i]+String(f.dropFirst(bad[i].count))
                XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent(dest)),Data(f.utf8))
            }
            if legacyVisible {
                XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent(bad[0]+"/legacy-preserve.jpg")),Data((bad[0]+"/legacy-preserve.jpg").utf8))
                XCTAssertFalse(try reopened.pending(limit:1000).isEmpty,"Visible legacy original must remain protected")
                let again=try mirror.runCycle(pageSize:100)
                XCTAssertEqual(again.removed,0)
                XCTAssertEqual(again.directories,0)
                XCTAssertTrue(fm.fileExists(atPath:raw.appendingPathComponent(bad[0]+"/legacy-preserve.jpg").path))
            } else {
                for n in bad {XCTAssertFalse(try fm.contentsOfDirectory(atPath:raw.path).contains{Array($0.utf8)==Array(n.utf8)})}
                XCTAssertTrue(try reopened.pending(limit:1000).isEmpty,"REPRO: obsolete deletions after rectifying never-published paths")
            }
        }
    }
    func testTargetedInitialAutomaticLocal()throws {try folders(smb:false,preexisting:true,automatic:true,targeted:true)}
    func testTargetedInitialManualSMB()throws {try folders(smb:true,preexisting:true,automatic:false,targeted:true)}
    func testTargetedNewLocal()throws {try folders(smb:false,preexisting:false,automatic:true,targeted:true)}
    func testTargetedNewSMB()throws {try folders(smb:true,preexisting:false,automatic:true,targeted:true)}
    func testTargetedMirrorOffLocal()throws {try folders(smb:false,preexisting:true,automatic:true,targeted:true,skipMirror:true)}
    func testTargetedVisibleLegacyLocal()throws {try folders(smb:false,preexisting:true,automatic:true,legacyVisible:true,targeted:true)}
    func testVisibleLegacyOriginalLocal()throws {try folders(smb:false,preexisting:true,automatic:true,legacyVisible:true)}
    func testInitialFoldersAutomaticLocal()throws {try folders(smb:false,preexisting:true,automatic:true)}
    func testInitialFoldersManualLocal()throws {try folders(smb:false,preexisting:true,automatic:false)}
    func testNewFoldersAutomaticLocal()throws {try folders(smb:false,preexisting:false,automatic:true)}
    func testInitialFoldersAutomaticSMB()throws {try folders(smb:true,preexisting:true,automatic:true)}
    func testInitialFoldersManualSMB()throws {try folders(smb:true,preexisting:true,automatic:false)}
    func testNewFoldersAutomaticSMB()throws {try folders(smb:true,preexisting:false,automatic:true)}

    private func fileNames(smb:Bool)throws {
        try withFixture(smb:smb) { source,target,raw,path,helper in
            let names=["end-space.jpg ","end-dot.jpg.","mid-space .jpg","mid-dot..jpg","question?.jpg","colon:.jpg","space-noext ","valid.jpg"]
            let invalid=Set(["end-space.jpg ","end-dot.jpg.","question?.jpg","colon:.jpg","space-noext "])
            for n in names {try put("valid-folder/"+n,under:source)}
            let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
            inventory.experimentalSourceNameLineage=false
            inventory.experimentalLineageQueueProtection=false
            inventory.experimentalSelectiveNameExceptions=true
            _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            try journal.verifyDirectoryBindings([map],allowNewTarget:true)
            let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:[map])
            let rows=try inventory.incompatibleNames(rootID:"photos",sourcePath:source.path)
            print("NAME_REPRO_FILES rows=\(rows.map{$0.name.debugDescription})")
            XCTAssertEqual(Set(rows.map(\.name)),invalid)
            for n in names {
                print("NAME_REPRO_LEAF \(n.debugDescription) utf8=\(Array(n.utf8)) valid=\(WindowsPathSafety.validComponent(n))")
                XCTAssertEqual(WindowsPathSafety.validComponent(n),!invalid.contains(n))
            }
            try audit(session,.quick)
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            _=try worker.runCycle(enabled:true)
            let actual=try fm.contentsOfDirectory(atPath:raw.appendingPathComponent("valid-folder").path)
            print("NAME_REPRO_FILES_TARGET \(actual.map{$0.debugDescription})")
            XCTAssertEqual(Set(actual),Set(names).subtracting(invalid))
            for n in actual {XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("valid-folder/"+n)),Data(("valid-folder/"+n).utf8))}
            // Monitor event paths after the initial audit; separate names.
            let newNames=["later.jpg ","later.jpg.","later .jpg"]
            for n in newNames {try put("valid-folder/"+n,under:source)}
            _=try inventory.reconcile(rootID:"photos",root:source,subtree:source.appendingPathComponent("valid-folder"),eventID:1)
            let later=try inventory.incompatibleNames(rootID:"photos",sourcePath:source.path)
            XCTAssertEqual(Set(later.map(\.name)),invalid.union(["later.jpg ","later.jpg."]))
            _=try worker.runCycle(enabled:true)
            let laterActual=try fm.contentsOfDirectory(atPath:raw.appendingPathComponent("valid-folder").path)
            print("NAME_REPRO_FILES_LATER_TARGET \(laterActual.map{$0.debugDescription})")
            XCTAssertEqual(Set(laterActual),Set(names).subtracting(invalid).union(["later .jpg"]))
            try dumpState(path,journal,"file-names")
        }
    }
    func testFileNamesLocal()throws {try fileNames(smb:false)}
    func testFileNamesSMB()throws {try fileNames(smb:true)}

    // Exercise the same ordering as the app controller, without an archive
    // audit after the initial baseline. No destructive changes to real data.
    @discardableResult
    private func ordinaryCycle(_ journal:ChangeJournal,_ map:MountedFolderMapping,
                               _ worker:MountedFolderCopyWorker,_ mirror:MirrorDeletionWorker?,
                               _ label:String,additionalMappings:[MountedFolderMapping]=[])throws->Bool {
        let maps=[map]+additionalMappings
        let upper=try journal.queueSequence()
        let copied=try worker.runCycle(enabled:true,pageSize:100,throughID:upper)
        XCTAssertEqual(copied.failed,0)
        if !copied.interrupted,try journal.pendingUploads(limit:1).isEmpty {
            let targeted=try journal.reconcileRectifiedNamesAfterCopy(mappings:maps,throughID:upper)
            let page=try journal.pendingDeletePage(afterID:0,throughID:upper,
                previousLength:Int64.max,previousID:0,limit:1000)
            let eligible=page.filter { job in
                WindowsPathSafety.validRelativePath(job.relativePath) ||
                (WindowsPathSafety.validDeletionPath(job.relativePath) &&
                maps.contains{ m in m.rootID==job.rootID && ["apfs","hfs"].contains(m.targetVolume.fileSystem.lowercased()) })
            }
            let absent=try journal.acknowledgeAbsentAuditDeletes(eligible,mappings:maps,shouldContinue:{true})
            var deleted=MirrorDeletionSummary()
            if let mirror {
                try mirror.verifyBeforeSynchronization()
                deleted=try mirror.runCycle(pageSize:100,throughID:upper,priorAbsenceCandidates:eligible)
            }
            print("V0197_CYCLE \(label) targeted=\(targeted) absent=\(absent) removed=\(deleted.removed) dirs=\(deleted.directories) deferred=\(deleted.deferred) final_reconciled=\(deleted.reconciledAbsences)")
        }
        let pending=try journal.pending(limit:1000)
        print("V0197_PENDING \(label) uploads=\(pending.filter{$0.kind == .upsert}.count) deletes=\(pending.filter{$0.kind == .delete}.count) interrupted=\(copied.interrupted)")
        return copied.interrupted
    }

    private func publishedExcursion(smb:Bool,automatic:Bool)throws {
        try withFixture(smb:smb) { source,target,raw,path,helper in
            let originals=["restore","change","keep"]
            for name in originals {for k in 0..<3 {try put(name+"/p-\(k).jpg",under:source)}}
            try put("leaf.jpg",under:source)
            let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
            inventory.experimentalSourceNameLineage=false
            inventory.experimentalLineageQueueProtection=false
            inventory.experimentalSelectiveNameExceptions=true
            journal.experimentalSourceNameLineage=false
            _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            try journal.verifyDirectoryBindings([map],allowNewTarget:true)
            let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:[map])
            try audit(session,.quick)
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            XCTAssertEqual(try worker.runCycle(enabled:true).copied,13)
            // Clean matching baseline before creating the temporary excursion.
            try audit(session,.quick)
            let consent=try MirrorAuthorization.capture(journal:journal,mappings:[map])
            let mirror=try MirrorDeletionWorker(journal:journal,manifest:RecoveryManifest(path:path),log:log,mappings:[map],
                policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),
                authorization:consent,transferEngine:.rcloneDirect(helper))
            for (a,b) in [("restore","restore "),("change","change."),("leaf.jpg","leaf.jpg ")] {
                try fm.moveItem(at:source.appendingPathComponent(a),to:source.appendingPathComponent(b))
            }
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            let bad=try inventory.incompatibleNames(rootID:"photos",sourcePath:source.path)
            XCTAssertEqual(Set(bad.map(\.relativePath)),Set(["restore ","change.","leaf.jpg "]))
            // While invalid, the original valid copies must survive.
            try ordinaryCycle(journal,map,worker,mirror,"invalid-excursion")
            for name in originals {XCTAssertTrue(fm.fileExists(atPath:raw.appendingPathComponent(name+"/p-0.jpg").path))}
            XCTAssertTrue(fm.fileExists(atPath:raw.appendingPathComponent("leaf.jpg").path))
            XCTAssertFalse(try fm.contentsOfDirectory(atPath:raw.path).contains{["restore ","change.","leaf.jpg "].contains($0)})
            if automatic {
                let r=try NameRectification.executeLocal(items:bad,roots:["photos":source.path],journal:journal,log:log)
                XCTAssertEqual(r.sourceRenamed,3);XCTAssertEqual(r.failed,0)
            } else {
                for (a,b) in [("restore ","restore"),("change.","change-"),("leaf.jpg ","leaf.jpg")] {
                    try fm.moveItem(at:source.appendingPathComponent(a),to:source.appendingPathComponent(b))
                }
            }
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:2)
            try ordinaryCycle(journal,map,worker,mirror,"rectified")
            XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"No obsolete deletes after first rectified cycle")
            try ordinaryCycle(journal,map,worker,mirror,"next-cycle")
            for k in 0..<3 {
                XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("restore/p-\(k).jpg")),Data("restore/p-\(k).jpg".utf8))
                XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("change-/p-\(k).jpg")),Data("change/p-\(k).jpg".utf8))
                XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("keep/p-\(k).jpg")),Data("keep/p-\(k).jpg".utf8))
            }
            XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("leaf.jpg")),Data("leaf.jpg".utf8))
            XCTAssertFalse(fm.fileExists(atPath:raw.appendingPathComponent("change").path),"Old compatible path must be removed after new copy")
            try dumpState(path,journal,"v0197-excursion")
            XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"No obsolete deletes after normal cycles without QUICK")
        }
    }

    // Reproduce the full operational sequence after a database reset.
    // Initial invalid names are corrected and copied, then the same names
    // are reused under a real monitor. No second QUICK is allowed.
    private func postInitialMonitorRenames(smb:Bool,invalidAgain:Bool,multiRoot:Bool=false,mirrorEnabled:Bool=true)throws {
        try withFixture(smb:smb) { source,target,raw,path,helper in
            let originals=["alpha ","beta.","keep-one","keep-two"]
            let corrected=["alpha","beta-","keep-one","keep-two"]
            for (index,name) in originals.enumerated() {
                for k in 0..<(index==1 ? 4:3) {try put(name+"/p-\(k).jpg",under:source)}
            }
            let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
            inventory.experimentalSourceNameLineage=false
            inventory.experimentalLineageQueueProtection=false
            inventory.experimentalSelectiveNameExceptions=true
            journal.experimentalSourceNameLineage=false
            _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            var additionalMappings:[MountedFolderMapping]=[]
            var monitorRoots=[MonitorRoot(id:"photos",url:source)]
            let otherSource=source.deletingLastPathComponent().appendingPathComponent("source2")
            let otherTarget=target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent+"-other")
            let otherRaw=raw.deletingLastPathComponent().appendingPathComponent(raw.lastPathComponent+"-other")
            if multiRoot {
                try fm.createDirectory(at:otherSource,withIntermediateDirectories:false)
                try fm.createDirectory(at:otherTarget,withIntermediateDirectories:false)
                try put("alpha/p-0.jpg",under:otherSource)
                try put("alpha/p-0.jpg",under:otherTarget)
                _=try inventory.reconcile(rootID:"other",root:otherSource,origin:.initialInventory)
                additionalMappings.append(try MountedFolderMapping(rootID:"other",source:otherSource,target:otherTarget))
                monitorRoots.append(MonitorRoot(id:"other",url:otherSource))
            }
            let maps=[map]+additionalMappings
            try journal.verifyDirectoryBindings(maps,allowNewTarget:true)
            let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:maps)
            let ready=expectation(description:"Real FSEvents ready after reset")
            ready.assertForOverFulfill=false
            let monitor=LocalMonitorService { u in if u.monitoring {ready.fulfill()} }
            monitor.start(roots:monitorRoots,databasePath:path)
            defer {
                monitor.stop()
                let stopped=expectation(description:"Real monitor stopped")
                monitor.afterStopped{stopped.fulfill()}
                wait(for:[stopped],timeout:20)
            }
            wait(for:[ready],timeout:20)
            XCTAssertTrue(monitor.safetyGate.isReady)
            func eventually(_ query:String,_ expected:Int)throws {
                let deadline=Date().addingTimeInterval(20)
                while Date()<deadline {
                    if monitor.safetyGate.isReady,(try? scalarForReproduction(path,query))==expected {
                        Thread.sleep(forTimeInterval:0.3)
                        if monitor.safetyGate.isReady,(try? scalarForReproduction(path,query))==expected {return}
                    }
                    Thread.sleep(forTimeInterval:0.1)
                }
                XCTAssertEqual(try scalarForReproduction(path,query),expected)
                XCTAssertTrue(monitor.safetyGate.isReady)
            }
            func state(_ label:String)throws {
                try dumpState(path,journal,label)
                for table in ["selective_clean_baseline","selective_name_detached","selective_restore_proof","selective_retired_invalid","selective_smb_quarantine"] {
                    print("V0198_STATE \(label) \(table)=\(try scalarForReproduction(path,"SELECT COUNT(*) FROM "+table))")
                }
            }
            func rectify()throws {
                let names=try NameRectification.localMaintenanceRows(inventory.incompatibleNames(rootID:"photos",sourcePath:source.path),journal:journal)
                XCTAssertEqual(Set(names.map(\.relativePath)),Set(["alpha ","beta."]))
                let result=try monitor.rectifyQueuedNames(names,pendingOnly:false,shouldContinue:{true})
                XCTAssertEqual(result.sourceRenamed,2)
                XCTAssertEqual(result.failed,0)
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",0)
            }
            try audit(session,.quick)
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:maps,minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            // Match the controller: a disabled mirror has no worker and
            // captures no deletion authorization. Read-only reconciliation
            // and copies are still exercised in exactly the same order.
            let mirror:MirrorDeletionWorker?
            if mirrorEnabled {
                let consent=try MirrorAuthorization.capture(journal:journal,mappings:maps)
                mirror=try MirrorDeletionWorker(journal:journal,manifest:RecoveryManifest(path:path),log:log,mappings:maps,
                    policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),
                    authorization:consent,transferEngine:.rcloneDirect(helper))
            } else {
                mirror=nil
            }
            func cycle(_ label:String)throws {
                try ordinaryCycle(journal,map,worker,mirror,label,additionalMappings:additionalMappings)
                if multiRoot {
                    XCTAssertEqual(try Data(contentsOf:otherRaw.appendingPathComponent("alpha/p-0.jpg")),Data("alpha/p-0.jpg".utf8))
                    XCTAssertEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception WHERE root_id='other'"),0)
                }
            }
            try cycle("v0198-initial-valid")
            try rectify()
            try cycle("v0198-initial-rectified")
            try state("v0198-initial-rectified")
            XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"Initial phase must succeed before testing subsequent renames")
            for name in corrected {XCTAssertTrue(fm.fileExists(atPath:raw.appendingPathComponent(name+"/p-0.jpg").path))}
            // No archive verification, no reset, no intervening forced scan.
            let newNames=invalidAgain ? Array(originals.prefix(2)):["alpha-renamed","beta-renamed"]
            // Separate user renames, as opposed to a single synthetic scan.
            for index in 0..<2 {
                try fm.moveItem(at:source.appendingPathComponent(corrected[index]),to:source.appendingPathComponent(newNames[index]))
                try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='"+newNames[index]+"'",1)
            }
            if multiRoot {
                try put("independent/new.jpg",under:otherSource)
                try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='other' AND relative_path='independent/new.jpg'",1)
            }
            try state("v0198-after-monitor-renames")
            if invalidAgain {
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",2)
                try rectify()
            }
            try state("v0198-before-cycle")
            try cycle("v0198-first-followup")
            try state("v0198-first-followup")
            if multiRoot {
                XCTAssertEqual(try Data(contentsOf:otherRaw.appendingPathComponent("independent/new.jpg")),Data("independent/new.jpg".utf8))
            }
            XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"No obsolete DELETE after first followup cycle, without QUICK")
            let expected=invalidAgain ? Array(corrected.prefix(2)):newNames
            for index in 0..<2 {
                for k in 0..<(index==1 ? 4:3) {
                    XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent(expected[index]+"/p-\(k).jpg")),Data((originals[index]+"/p-\(k).jpg").utf8))
                }
                if !invalidAgain {XCTAssertFalse(fm.fileExists(atPath:raw.appendingPathComponent(corrected[index]).path),"Old compatible path must be removed after new copy")}
            }
            for name in ["keep-one","keep-two"] {XCTAssertTrue(fm.fileExists(atPath:raw.appendingPathComponent(name+"/p-0.jpg").path))}
            try cycle("v0198-second-followup")
            try state("v0198-second-followup")
            XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"No repeated pending DELETE")
            XCTAssertEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception"),0,"No active veto left after verified rename")
            if invalidAgain {
                // A second excursion to the same spelling, this time
                // manually restored; then a normal move of both directories.
                for index in 0..<2 {
                    try fm.moveItem(at:source.appendingPathComponent(corrected[index]),to:source.appendingPathComponent(originals[index]))
                    try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='"+originals[index]+"'",1)
                }
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",2)
                for index in 0..<2 {
                    try fm.moveItem(at:source.appendingPathComponent(originals[index]),to:source.appendingPathComponent(corrected[index]))
                    try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='"+corrected[index]+"'",1)
                }
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",0)
                try cycle("v0198-repeat-manual")
                try state("v0198-repeat-manual")
                XCTAssertTrue(try journal.pending(limit:1000).isEmpty)
                XCTAssertEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception"),0)
                // Next, an invalid intermediate that rectifies to a
                // DIFFERENT compatible name, without any audit.
                for index in 0..<2 {
                    let intermediate="alter-\(index)."
                    try fm.moveItem(at:source.appendingPathComponent(corrected[index]),to:source.appendingPathComponent(intermediate))
                    try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='"+intermediate+"'",1)
                }
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",2)
                let more=try NameRectification.localMaintenanceRows(inventory.incompatibleNames(rootID:"photos",sourcePath:source.path),journal:journal)
                XCTAssertEqual(Set(more.map(\.relativePath)),Set(["alter-0.","alter-1."]))
                let fix=try monitor.rectifyQueuedNames(more,pendingOnly:false,shouldContinue:{true})
                XCTAssertEqual(fix.sourceRenamed,2);XCTAssertEqual(fix.failed,0)
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",0)
                try cycle("v0198-different-compatible")
                try state("v0198-different-compatible")
                for index in 0..<2 {
                    for k in 0..<(index==1 ? 4:3) {
                        XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("alter-\(index)-/p-\(k).jpg")),Data((originals[index]+"/p-\(k).jpg").utf8))
                    }
                }
                if !mirrorEnabled {
                    // Incompatible-only jobs must not accumulate, but real
                    // compatible removals stay queued and originals survive.
                    let pending=try journal.pending(limit:1000)
                    XCTAssertEqual(pending.count,9)
                    XCTAssertTrue(pending.allSatisfy{$0.kind == .delete && WindowsPathSafety.validRelativePath($0.relativePath)})
                    for name in corrected.prefix(2) {XCTAssertTrue(fm.fileExists(atPath:raw.appendingPathComponent(name+"/p-0.jpg").path))}
                    try cycle("v0198-mirror-off-idle")
                    XCTAssertEqual(try journal.pending(limit:1000).count,9)
                    return
                }
                XCTAssertTrue(try journal.pending(limit:1000).isEmpty)
                XCTAssertEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception"),0)
                for name in corrected.prefix(2) {XCTAssertFalse(fm.fileExists(atPath:raw.appendingPathComponent(name).path))}
                for index in 0..<2 {
                    let final="final-\(index)"
                    try fm.moveItem(at:source.appendingPathComponent("alter-\(index)-"),to:source.appendingPathComponent(final))
                    try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='photos' AND relative_path='"+final+"'",1)
                }
                try cycle("v0198-compatible-after-repeat")
                try state("v0198-compatible-after-repeat")
                XCTAssertTrue(try journal.pending(limit:1000).isEmpty)
                for index in 0..<2 {
                    XCTAssertFalse(fm.fileExists(atPath:raw.appendingPathComponent("alter-\(index)-").path))
                    for k in 0..<(index==1 ? 4:3) {
                        XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("final-\(index)/p-\(k).jpg")),Data((originals[index]+"/p-\(k).jpg").utf8))
                    }
                }
                XCTAssertGreaterThanOrEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_smb_quarantine"),2)
            }
        }
    }


    // User-requested matrix: two independent mappings, five folders
    // and four files (2 JPG, 1 DNG, 1 PSD) per folder, empty DB/target.
    // Small synthetic payloads test exact names and byte integrity, not codecs.
    private func userTwoSourceScenario(_ scenario:String,smb:Bool)throws {
        try withFixture(smb:smb) { baseSource,baseTarget,baseRaw,path,helper in
            let rootIDs=["prova1","prova2"]
            let initialBad=scenario=="initial" || scenario=="combined"
            var sources:[URL]=[],targets:[URL]=[],raws:[URL]=[]
            var expected:[[String:Data]]=[[:],[:]]
            let leaves=["Foto1.jpg","Foto2.jpg","Raw.dng","Modifica.psd"]
            for index in 0..<2 {
                let src=baseSource.appendingPathComponent(rootIDs[index])
                let dst=baseTarget.appendingPathComponent(rootIDs[index])
                let raw=baseRaw.appendingPathComponent(rootIDs[index])
                try fm.createDirectory(at:src,withIntermediateDirectories:false)
                try fm.createDirectory(at:dst,withIntermediateDirectories:false)
                sources.append(src);targets.append(dst);raws.append(raw)
                for n in 1...5 {
                    let folder=initialBad && n==1 ? "Cartella1." : initialBad && n==2 ? "Cartella2 " : "Cartella\(n)"
                    for leaf in leaves {
                        let name=initialBad && n==3 && leaf=="Foto1.jpg" ? "Foto1.jpg " :
                            initialBad && n==4 && leaf=="Foto2.jpg" ? "Foto2?.jpg" : leaf
                        let rel=folder+"/"+name
                        let bytes=Data((rootIDs[index]+"/"+rel).utf8)
                        let url=src.appendingPathComponent(rel)
                        try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
                        try bytes.write(to:url)
                        try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:1_700_000_000)],ofItemAtPath:url.path)
                        expected[index][rel]=bytes
                    }
                }
            }
            let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
            inventory.experimentalSourceNameLineage=false
            inventory.experimentalLineageQueueProtection=false
            inventory.experimentalSelectiveNameExceptions=true
            journal.experimentalSourceNameLineage=false
            var maps:[MountedFolderMapping]=[]
            for index in 0..<2 {
                _=try inventory.reconcile(rootID:rootIDs[index],root:sources[index],origin:.initialInventory)
                maps.append(try MountedFolderMapping(rootID:rootIDs[index],source:sources[index],target:targets[index]))
            }
            try journal.verifyDirectoryBindings(maps,allowNewTarget:true)
            let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:maps)
            let ready=expectation(description:"Two real monitor roots ready")
            ready.assertForOverFulfill=false
            let monitor=LocalMonitorService { u in if u.monitoring {ready.fulfill()} }
            monitor.start(roots:rootIDs.indices.map{MonitorRoot(id:rootIDs[$0],url:sources[$0])},databasePath:path)
            defer {
                monitor.stop()
                let stopped=expectation(description:"Two-root monitor stopped")
                monitor.afterStopped{stopped.fulfill()}
                wait(for:[stopped],timeout:20)
            }
            wait(for:[ready],timeout:20)
            XCTAssertTrue(monitor.safetyGate.isReady)
            func eventually(_ query:String,_ count:Int)throws {
                let deadline=Date().addingTimeInterval(20)
                while Date()<deadline {
                    if monitor.safetyGate.isReady,(try? scalarForReproduction(path,query))==count {
                        Thread.sleep(forTimeInterval:0.3)
                        if monitor.safetyGate.isReady,(try? scalarForReproduction(path,query))==count {return}
                    }
                    Thread.sleep(forTimeInterval:0.1)
                }
                XCTAssertEqual(try scalarForReproduction(path,query),count,query)
                XCTAssertTrue(monitor.safetyGate.isReady)
            }
            func rels(_ index:Int)throws->[IncompatibleName] {
                try NameRectification.localMaintenanceRows(inventory.incompatibleNames(rootID:rootIDs[index],sourcePath:sources[index].path),journal:journal)
            }
            func replaceExpected(_ index:Int,_ old:String,_ new:String) {
                let snapshot=expected[index]
                for (key,value) in snapshot where key==old || key.hasPrefix(old+"/") {
                    expected[index].removeValue(forKey:key)
                    expected[index][new+String(key.dropFirst(old.count))]=value
                }
            }
            func observedRename(_ index:Int,_ old:String,_ new:String)throws {
                try fm.moveItem(at:sources[index].appendingPathComponent(old),to:sources[index].appendingPathComponent(new))
                replaceExpected(index,old,new)
                try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='"+rootIDs[index]+"' AND relative_path='"+new+"'",1)
            }
            func rectify(_ pairs:[[(String,String)]])throws {
                let names=try rels(0)+rels(1)
                for index in 0..<2 {
                    XCTAssertEqual(Set(try rels(index).map(\.relativePath)),Set(pairs[index].map{$0.0}))
                }
                let result=try monitor.rectifyQueuedNames(names,pendingOnly:false,shouldContinue:{true})
                XCTAssertEqual(result.sourceRenamed,pairs.reduce(0){$0+$1.count})
                XCTAssertEqual(result.failed,0)
                for index in 0..<2 {
                    for (old,new) in pairs[index] {replaceExpected(index,old,new)}
                }
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",0)
            }
            func snapshot(_ label:String)throws {
                let jobs=try journal.pending(limit:1000)
                for index in 0..<2 {
                    let own=jobs.filter{$0.rootID==rootIDs[index]}
                    let bad=try rels(index)
                    let invalid=own.filter{!WindowsPathSafety.validRelativePath($0.relativePath)}
                    let active=try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception WHERE root_id='"+rootIDs[index]+"'")
                    print("V0198_USER scenario=\(scenario) phase=\(label) root=\(rootIDs[index]) upserts=\(own.filter{$0.kind == .upsert}.count) deletes=\(own.filter{$0.kind == .delete}.count) incompatible=\(bad.count) invalid_upserts=\(invalid.filter{$0.kind == .upsert}.count) invalid_deletes=\(invalid.filter{$0.kind == .delete}.count) active=\(active)")
                    for job in own {print("V0198_USER_JOB phase=\(label) root=\(rootIDs[index]) kind=\(job.kind) path=\(job.relativePath.debugDescription)")}
                }
                try dumpState(path,journal,scenario+"-"+label)
            }
            func disk(_ root:URL)throws->[String:Data] {
                // Raw Samba backing path: do not infer literal absence
                // from an SMB alias or a case-insensitive lookup.
                var result:[String:Data]=[:]
                func walk(_ dir:URL,_ prefix:String)throws {
                    for url in try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey]) {
                        let rel=prefix+url.lastPathComponent
                        let props=try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                        XCTAssertNotEqual(props.isSymbolicLink,true)
                        if props.isDirectory==true {try walk(url,rel+"/")}
                        else {result[rel]=try Data(contentsOf:url)}
                    }
                }
                try walk(root,"")
                return result
            }
            func verifyExact(_ label:String)throws {
                for index in 0..<2 {
                    let actual=try disk(raws[index])
                    XCTAssertEqual(actual,expected[index],"\(scenario) \(label) \(rootIDs[index])")
                    XCTAssertEqual(actual.count,20)
                    XCTAssertEqual(try fm.contentsOfDirectory(atPath:raws[index].path).count,5)
                    XCTAssertTrue(actual.keys.allSatisfy{WindowsPathSafety.validRelativePath($0)})
                    XCTAssertEqual(try disk(sources[index]),expected[index])
                }
                XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"\(scenario) \(label) queue must be empty")
                XCTAssertEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception"),0,"No active guards after fully matched episode")
            }
            try audit(session,.quick)
            try snapshot("after-quick")
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:maps,minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            worker.onEvent = { event in
                print("V0198_USER_COPY scenario=\(scenario) root=\(event.rootID) id=\(event.jobID) kind=\(event.kind) path=\(event.relativePath.debugDescription) detail=\(event.detail)")
            }
            let consent=try MirrorAuthorization.capture(journal:journal,mappings:maps)
            let mirror=try MirrorDeletionWorker(journal:journal,manifest:RecoveryManifest(path:path),log:log,mappings:maps,
                policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),
                authorization:consent,transferEngine:.rcloneDirect(helper))
            func cycle(_ label:String)throws {
                try ordinaryCycle(journal,maps[0],worker,mirror,scenario+"-"+label,additionalMappings:[maps[1]])
                try snapshot(label)
            }
            if initialBad {
                let fixes=[("Cartella1.","Cartella1-"),("Cartella2 ","Cartella2"),
                    ("Cartella3/Foto1.jpg ","Cartella3/Foto1.jpg"),("Cartella4/Foto2?.jpg","Cartella4/Foto2-.jpg")]
                try rectify([fixes,fixes])
                try snapshot("initial-rectified-before-copy")
                try cycle("initial-sync")
                try verifyExact("initial-sync")
                if scenario=="initial" {
                    try cycle("idle")
                    try verifyExact("idle")
                    return
                }
            } else if scenario=="published" {
                try cycle("baseline-sync")
                try verifyExact("baseline-sync")
            }
            let oldPublished=scenario=="before-first" ? nil : expected
            // One directory and two leaf files per source (six incompatible
            // roots, 14 affected objects). For combined, reuse exact old names.
            let renamePairs:[[(String,String)]]
            let fixPairs:[[(String,String)]]
            if scenario=="combined" {
                renamePairs=[[("Cartella1-","Cartella1."),("Cartella3/Foto1.jpg","Cartella3/Foto1.jpg "),("Cartella4/Foto2-.jpg","Cartella4/Foto2?.jpg")],
                    [("Cartella2","Cartella2 "),("Cartella3/Foto1.jpg","Cartella3/Foto1.jpg "),("Cartella4/Foto2-.jpg","Cartella4/Foto2?.jpg")]]
                fixPairs=renamePairs.map{$0.map{($0.1,$0.0)}}
            } else {
                renamePairs=[[("Cartella1","Cartella1."),("Cartella3/Foto1.jpg","Cartella3/Foto1.jpg "),("Cartella4/Foto2.jpg","Cartella4/Foto2?.jpg")],
                    [("Cartella2","Cartella2 "),("Cartella3/Foto1.jpg","Cartella3/Foto1.jpg "),("Cartella4/Foto2.jpg","Cartella4/Foto2?.jpg")]]
                fixPairs=[[("Cartella1.","Cartella1-"),("Cartella3/Foto1.jpg ","Cartella3/Foto1.jpg"),("Cartella4/Foto2?.jpg","Cartella4/Foto2-.jpg")],
                    [("Cartella2 ","Cartella2"),("Cartella3/Foto1.jpg ","Cartella3/Foto1.jpg"),("Cartella4/Foto2?.jpg","Cartella4/Foto2-.jpg")]]
            }
            for index in 0..<2 {
                for (old,new) in renamePairs[index] {try observedRename(index,old,new)}
            }
            try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",6)
            try snapshot("monitor-invalid")
            // Intentionally synchronize BEFORE correcting, as requested.
            try cycle("invalid-sync")
            for index in 0..<2 {
                let actual=try disk(raws[index])
                XCTAssertTrue(actual.keys.allSatisfy{WindowsPathSafety.validRelativePath($0)},"Invalid literal must not be copied")
                if let oldPublished {
                    XCTAssertEqual(actual,oldPublished[index],"Published originals must survive invalid excursion")
                } else {
                    let allowed=expected[index].filter{WindowsPathSafety.validRelativePath($0.key)}
                    XCTAssertEqual(actual,allowed,"Other compatible files must copy")
                }
                XCTAssertEqual(try rels(index).count,3)
            }
            try rectify(fixPairs)
            try snapshot("monitor-rectified-before-copy")
            try cycle("rectified-sync")
            try verifyExact("rectified-sync")
            try cycle("idle")
            try verifyExact("idle")
            if scenario=="combined" {
                for index in 0..<2 {
                    try observedRename(index,"Cartella5","Cartella5-nuova")
                }
                try cycle("compatible-after-combined")
                try verifyExact("compatible-after-combined")
            }
        }
    }


    // Expanded checklist: deterministic source observations exercise the
    // real inventory and transfer/mirror workers on disposable mappings.
    // Separate existing native FSEvents tests exercise actual delivery.
    private func extendedChecklist(_ scenario:Int,smb:Bool)throws {
        try withFixture(smb:smb) { baseSource,baseTarget,baseRaw,path,helper in
            let roots=["prova1","prova2"]
            let sources=roots.map{baseSource.appendingPathComponent($0)}
            let targets=roots.map{baseTarget.appendingPathComponent($0)}
            let raws=roots.map{baseRaw.appendingPathComponent($0)}
            let leaves=["a.jpg","b.jpg","c.dng","d.psd"]
            for index in 0..<2 {
                try fm.createDirectory(at:sources[index],withIntermediateDirectories:false)
                try fm.createDirectory(at:targets[index],withIntermediateDirectories:false)
                for n in 1...5 {
                    let folder=n==1 && scenario==22 ? "Cartella1." : "Cartella\(n)"
                    for leaf in leaves {
                        try put(roots[index]+"/"+folder+"/"+leaf,under:baseSource)
                    }
                }
            }
            func tree(_ root:URL)throws->[String:Data] {
                var out:[String:Data]=[:]
                func walk(_ dir:URL,_ prefix:String)throws {
                    for u in try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey]) {
                        let p=prefix+u.lastPathComponent
                        let v=try u.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                        XCTAssertNotEqual(v.isSymbolicLink,true)
                        if v.isDirectory==true {out[p+"/"]=Data();try walk(u,p+"/")}
                        else {out[p]=try Data(contentsOf:u)}
                    }
                }
                try walk(root,"")
                return out
            }
            func seed(_ i:Int)throws {
                for name in try fm.contentsOfDirectory(atPath:sources[i].path) {
                    let targetName=name=="Cartella1." ? "Cartella1-" : name
                    try fm.copyItem(at:sources[i].appendingPathComponent(name),to:raws[i].appendingPathComponent(targetName))
                }
            }
            if [21,22,23,24].contains(scenario) {
                for i in 0..<2 {try seed(i)}
            }
            if scenario==23 {
                // Both literal invalid spelling and corrected spelling
                // really exist on the Samba backing filesystem.
                try put("legacy /independent.jpg",under:raws[0])
                try put("legacy/independent.jpg",under:raws[0])
                try put("legacy /independent.jpg",under:sources[0])
                // Make the corrected server copy differ from the source.
                try Data("independent retained server data".utf8).write(to:raws[0].appendingPathComponent("legacy/independent.jpg"))
            }
            if scenario==24 {
                let src=sources[0].appendingPathComponent("Cartella1/a.jpg")
                let dst=raws[0].appendingPathComponent("Cartella1/a.jpg")
                let bytes=try Data(contentsOf:src)
                try Data(repeating:0x5A,count:bytes.count).write(to:dst)
                try fm.setAttributes([.modificationDate:try XCTUnwrap(fm.attributesOfItem(atPath:src.path)[.modificationDate] as? Date)],ofItemAtPath:dst.path)
            }
            var database=path
            var inv=try LocalInventory(path:database),j=try ChangeJournal(path:database),log=try SyncActivityLog(path:database)
            func configure() {
                inv.experimentalSourceNameLineage=false
                inv.experimentalLineageQueueProtection=false
                inv.experimentalSelectiveNameExceptions=true
                j.experimentalSourceNameLineage=false
            }
            configure()
            let maps=try roots.indices.map{try MountedFolderMapping(rootID:roots[$0],source:sources[$0],target:targets[$0])}
            func initialize()throws->SeededArchiveSession {
                for i in 0..<2 {_=try inv.reconcile(rootID:roots[i],root:sources[i],origin:.initialInventory)}
                try j.verifyDirectoryBindings(maps,allowNewTarget:true)
                return try SeededArchiveSession(database:URL(fileURLWithPath:database),mappings:maps)
            }
            var session=try initialize()
            var event:UInt64=0
            func observe(_ i:Int)throws {
                event+=1
                _=try inv.reconcile(rootID:roots[i],root:sources[i],eventID:event)
            }
            func observeBoth()throws {try observe(0);try observe(1)}
            func move(_ i:Int,_ from:String,_ to:String)throws {
                try fm.moveItem(at:sources[i].appendingPathComponent(from),to:sources[i].appendingPathComponent(to))
                try observe(i)
            }
            func names(_ i:Int)throws->[IncompatibleName] {
                try NameRectification.localMaintenanceRows(inv.incompatibleNames(rootID:roots[i],sourcePath:sources[i].path),journal:j)
            }
            func rectify(_ indices:[Int],expect:Int)throws {
                var items:[IncompatibleName]=[]
                for i in indices {items+=try names(i)}
                let result=try NameRectification.executeLocal(items:items,roots:Dictionary(uniqueKeysWithValues:roots.indices.map{(roots[$0],sources[$0].path)}),journal:j,log:log)
                XCTAssertEqual(result.sourceRenamed,expect,"scenario \(scenario)")
                for i in indices {try observe(i)}
            }
            func worker()throws->MountedFolderCopyWorker {
                try MountedFolderCopyWorker(journal:j,log:log,mappings:maps,minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            }
            try audit(session,.quick)
            var consent=try MirrorAuthorization.capture(journal:j,mappings:maps)
            func mirror()throws->MirrorDeletionWorker {
                try MirrorDeletionWorker(journal:j,manifest:RecoveryManifest(path:database),log:log,mappings:maps,
                    policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),
                    authorization:consent,transferEngine:.rcloneDirect(helper))
            }
            func state(_ label:String)throws {
                let pending=try j.pending(limit:1000)
                let active=try scalarForReproduction(database,"SELECT COUNT(*) FROM selective_name_exception")
                print("V0198_CHECK scenario=\(scenario) phase=\(label) uploads=\(pending.filter{$0.kind == .upsert}.count) deletes=\(pending.filter{$0.kind == .delete}.count) guards=\(active)")
                for job in pending {print("V0198_CHECK_JOB scenario=\(scenario) phase=\(label) root=\(job.rootID) kind=\(job.kind) path=\(job.relativePath.debugDescription)")}
                if [3,4,8,14,26].contains(scenario) {
                    var handle:OpaquePointer?
                    guard sqlite3_open_v2(database,&handle,SQLITE_OPEN_READONLY,nil)==SQLITE_OK,let db=handle else {throw JournalError.database("Diagnostic open failed")}
                    defer {sqlite3_close(db)}
                    for sql in [
                        "SELECT id,root_id,kind,state,original_path,current_path,hex(identity),observed_sequence FROM selective_name_exception ORDER BY id",
                        "SELECT exception_id,path FROM selective_name_guard ORDER BY exception_id,path",
                        "SELECT exception_id,sequence FROM selective_move_floor ORDER BY exception_id",
                        "SELECT exception_id,path,delete_job,restore_job FROM selective_restore_proof ORDER BY exception_id,path",
                        "SELECT exception_id,relative_path,kind,hex(identity) FROM selective_name_detached ORDER BY exception_id,relative_path",
                        "SELECT exception_id,path,hex(identity) FROM selective_retired_invalid ORDER BY exception_id,path",
                        "SELECT job_id,root_id,path,hex(identity) FROM selective_invalid_upload ORDER BY job_id",
                        "SELECT root_id,path FROM selective_smb_quarantine ORDER BY root_id,path",
                        "SELECT root_id,relative_path,kind,hex(lineage_observed_identity) FROM file_inventory WHERE relative_path LIKE 'Cartella1%' OR relative_path LIKE 'Cartella5%' OR relative_path LIKE 'NuovoNome%' ORDER BY root_id,relative_path",
                        "SELECT q.id,q.root_id,q.relative_path,q.kind,q.completed,q.origin,EXISTS(SELECT 1 FROM queue_completion_ledger l WHERE l.job_id=q.id) FROM change_queue q WHERE q.relative_path LIKE 'Cartella1%' OR q.relative_path LIKE 'Cartella5%' OR q.relative_path LIKE 'NuovoNome%' ORDER BY q.id"
                    ] {
                        var st:OpaquePointer?
                        guard sqlite3_prepare_v2(db,sql,-1,&st,nil)==SQLITE_OK,let q=st else {throw JournalError.database("Diagnostic query failed")}
                        defer {sqlite3_finalize(q)}
                        while sqlite3_step(q)==SQLITE_ROW {
                            let row=(0..<sqlite3_column_count(q)).map{c in sqlite3_column_text(q,c).map{String(cString:$0)} ?? "NULL"}
                            print("V0198_PROOF scenario=\(scenario) phase=\(label) row=\(row)")
                        }
                    }
                }
            }
            func cycle(_ label:String)throws {
                try ordinaryCycle(j,maps[0],worker(),mirror(),"\(scenario)-"+label,additionalMappings:[maps[1]])
                try state(label)
            }
            func exact(_ label:String)throws {
                try state(label)
                for i in 0..<2 {
                    let a=try tree(sources[i]),b=try tree(raws[i])
                    XCTAssertEqual(a,b,"scenario \(scenario) \(label) \(roots[i])")
                    XCTAssertTrue(b.keys.allSatisfy{WindowsPathSafety.validRelativePath($0.hasSuffix("/") ? String($0.dropLast()):$0)})
                }
                XCTAssertTrue(try j.pending(limit:1000).isEmpty,"scenario \(scenario) \(label)")
                XCTAssertEqual(try scalarForReproduction(database,"SELECT COUNT(*) FROM selective_name_exception"),0)
            }
            if scenario==21 {
                try exact("seeded-quick")
                var events=0
                let copy=try worker()
                copy.onEvent={_ in events+=1}
                XCTAssertEqual(try copy.runCycle(enabled:true).copied,0)
                XCTAssertEqual(events,0)
                return
            }
            if scenario==22 {
                try rectify([0,1],expect:2)
                try cycle("seeded-corrected");try exact("seeded-corrected");return
            }
            if scenario==23 {
                let literal=try Data(contentsOf:raws[0].appendingPathComponent("legacy /independent.jpg"))
                let corrected=try Data(contentsOf:raws[0].appendingPathComponent("legacy/independent.jpg"))
                // Collision/legacy content must not be blindly removed.
                // No claim of automatic cleanup or safe overwrite here.
                try cycle("legacy-ambiguous")
                XCTAssertEqual(try Data(contentsOf:raws[0].appendingPathComponent("legacy /independent.jpg")),literal)
                XCTAssertEqual(try Data(contentsOf:raws[0].appendingPathComponent("legacy/independent.jpg")),corrected)
                return
            }
            if scenario==24 {
                let src=sources[0].appendingPathComponent("Cartella1/a.jpg")
                let dst=raws[0].appendingPathComponent("Cartella1/a.jpg")
                let different=try Data(contentsOf:dst)
                // Quick intentionally compares metadata, not content.
                XCTAssertTrue(try j.pending().isEmpty)
                XCTAssertNotEqual(try Data(contentsOf:src),different)
                try cycle("quick-no-content-proof")
                XCTAssertEqual(try Data(contentsOf:dst),different)
                // Explicit queued file: existing copy worker must hash
                // and replace it rather than accept a metadata match.
                _=try j.enqueue(rootID:roots[0],relativePath:"Cartella1/a.jpg",kind:.upsert)
                try cycle("queued-content-check");try exact("queued-content-check");return
            }
            if scenario==25 {
                let copy=try worker()
                var stopped=false
                let partial=try copy.runCycle(enabled:true,pageSize:5,shouldContinue:{!stopped},onProgress:{_ in stopped=true})
                XCTAssertTrue(partial.interrupted)
                XCTAssertGreaterThan(partial.copied,0)
                XCTAssertFalse(try j.pendingUploads().isEmpty)
                // A new database is equivalent to an empty internal
                // profile for engine rebuild; FactoryReset separately
                // tests the real deletion of internal-only files.
                database=baseSource.deletingLastPathComponent().appendingPathComponent("reset.sqlite").path
                inv=try LocalInventory(path:database);j=try ChangeJournal(path:database);log=try SyncActivityLog(path:database)
                configure();session=try initialize()
                try audit(session,.quick)
                consent=try MirrorAuthorization.capture(journal:j,mappings:maps)
                try cycle("reset-rebuilt");try exact("reset-rebuilt");return
            }
            try cycle("baseline");try exact("baseline")
            switch scenario {
            case 1:
                for leaf in leaves {try put("Nuova/"+leaf,under:sources[0])}
                try observe(0);try move(0,"Nuova","Nuova ")
                try cycle("invalid-before-copy")
                XCTAssertFalse(try tree(raws[0]).keys.contains{$0.hasPrefix("Nuova")})
                try rectify([0],expect:1)
            case 2:
                let old=try tree(raws[0])
                try move(0,"Cartella1","Cartella1.")
                try cycle("invalid")
                XCTAssertEqual(try tree(raws[0]),old)
                try fm.removeItem(at:sources[0].appendingPathComponent("Cartella1."))
                try observe(0)
            case 3,36,37:
                try move(0,"Cartella1","Cartella1 ")
                let old=try tree(raws[0])
                try Data([1,4,9]).write(to:sources[0].appendingPathComponent("Cartella1 /a.jpg"))
                try Data([2,5,8,7]).write(to:sources[0].appendingPathComponent("Cartella1 /c.dng"))
                if scenario==36 {
                    try fm.moveItem(at:sources[0].appendingPathComponent("Cartella1 /b.jpg"),
                        to:sources[1].appendingPathComponent("moved-b.jpg"))
                } else {
                    try fm.removeItem(at:sources[0].appendingPathComponent("Cartella1 /b.jpg"))
                }
                try put("Cartella1 /extra.jpg",under:sources[0])
                if scenario==36 {try observeBoth()} else {try observe(0)}
                try cycle("invalid-edits")
                XCTAssertEqual(try tree(raws[0]),old)
                try rectify([0],expect:1)
                if scenario==36 || scenario==37 {
                    if scenario==37 {
                        let copy=try worker().runCycle(enabled:true)
                        XCTAssertEqual(copy.failed,0)
                        XCTAssertTrue(try j.pendingUploads(limit:1).isEmpty)
                        try fm.removeItem(at:raws[0].appendingPathComponent("Cartella1/extra.jpg"))
                    }
                    try cycle("returned-membership-held")
                    XCTAssertEqual(try Data(contentsOf:raws[0].appendingPathComponent("Cartella1/b.jpg")),old["Cartella1/b.jpg"])
                    XCTAssertTrue(try j.pending().contains{$0.rootID==roots[0] && $0.relativePath=="Cartella1/b.jpg" && $0.kind == .delete})
                    XCTAssertGreaterThan(try scalarForReproduction(database,"SELECT COUNT(*) FROM selective_name_exception WHERE root_id='prova1' AND original_path='Cartella1'"),0)
                    if scenario==36 {
                        XCTAssertEqual(try Data(contentsOf:raws[1].appendingPathComponent("moved-b.jpg")),old["Cartella1/b.jpg"])
                    }
                    return
                }
            case 4,35:
                let old=try tree(raws[0]).filter{$0.key=="Cartella1/" || $0.key.hasPrefix("Cartella1/")}
                try fm.moveItem(at:sources[0].appendingPathComponent("Cartella1"),to:sources[0].appendingPathComponent("Cartella1."))
                try fm.moveItem(at:sources[0].appendingPathComponent("Cartella1./a.jpg"),to:sources[0].appendingPathComponent("Cartella1./a.jpg "))
                try fm.moveItem(at:sources[0].appendingPathComponent("Cartella1./b.jpg"),to:sources[0].appendingPathComponent("Cartella1./b?.jpg"))
                try observe(0);try rectify([0],expect:3)
                if scenario==35 {
                    // Verify the exact newly rectified leaf is required.
                    // Even with a completion ledger, removing its target
                    // before mirror must keep the original subtree intact.
                    let copy=try worker()
                    let result=try copy.runCycle(enabled:true)
                    XCTAssertEqual(result.failed,0)
                    XCTAssertTrue(try j.pendingUploads(limit:1).isEmpty)
                    let missing=raws[0].appendingPathComponent("Cartella1-/b-.jpg")
                    try fm.removeItem(at:missing)
                    try cycle("nested-leaf-missing")
                    XCTAssertEqual(try tree(raws[0]).filter{$0.key=="Cartella1/" || $0.key.hasPrefix("Cartella1/")},old)
                    XCTAssertTrue(try j.pending().contains{$0.relativePath=="Cartella1/b.jpg" && $0.kind == .delete})
                    return
                }
            case 5:
                for n in 1...10 {
                    try move(0,"Cartella1","Cartella1 ")
                    if n%2==0 {try move(0,"Cartella1 ","Cartella1")}
                    else {try rectify([0],expect:1)}
                    try cycle("repeat-\(n)");try exact("repeat-\(n)")
                }
                return
            case 7:
                try move(0,"Cartella1","Cartella1.")
                for leaf in leaves {try put("Cartella1-/"+leaf,under:sources[0])}
                try observe(0)
                let before=try tree(sources[0])
                try rectify([0],expect:0)
                XCTAssertEqual(try tree(sources[0]),before)
                XCTAssertEqual(try names(0).count,1)
                try cycle("collision-held")
                XCTAssertTrue(try tree(raws[0]).keys.contains{$0.hasPrefix("Cartella1/")})
                try move(0,"Cartella1.","Cartella1-manuale")
            case 8, 28, 39, 40:
                try move(0,"Cartella1","NuovoNome")
                for leaf in leaves {try put("Cartella1/"+leaf,under:sources[0])}
                // Distinct payload at the reused name.
                try Data("replacement".utf8).write(to:sources[0].appendingPathComponent("Cartella1/a.jpg"))
                try observe(0)
                if scenario==28 || scenario==39 || scenario==40 {
                    let before=try tree(raws[0]).filter{$0.key.hasPrefix("Cartella1/")}
                    let copy=try worker()
                    _=try copy.runOnce(enabled:true,maxJobs:5)
                    let missing=raws[0].appendingPathComponent("NuovoNome/a.jpg")
                    XCTAssertTrue(fm.fileExists(atPath:missing.path))
                    if scenario==39 || scenario==40 {
                        // Warm the mounted listing and file metadata before
                        // an independent server-side unlink. The old copy
                        // must not be overwritten using stale SMB metadata.
                        let mounted=targets[0].appendingPathComponent("NuovoNome/a.jpg")
                        let names=try fm.contentsOfDirectory(atPath:mounted.deletingLastPathComponent().path)
                        XCTAssertTrue(names.contains("a.jpg"))
                        XCTAssertEqual(try Data(contentsOf:mounted),try Data(contentsOf:missing))
                        _=try SeededArchiveVerifier.fingerprint(mounted)
                        if scenario==40 && smb {
                            // Warm BOTH proposed deny modes, not only the
                            // ordinary read handle. A later probe must not
                            // reuse a stale handle as fresh pathname proof.
                            let rows=try LocalScanner.scan(root:targets[0],subtree:mounted,
                                excludeManaged:true,preferPOSIXMetadata:true)
                            XCTAssertEqual(rows.count,1)
                            try MirrorDeletionWorker.verifyLiveSMBPublication(maps[0],rows:rows,shouldContinue:{true})
                        }
                    }
                    try fm.removeItem(at:missing)
                    let refused=try j.reconcileReusedOriginalsAfterCopy(mappings:maps,throughID:j.queueSequence(),shouldContinue:{true})
                    XCTAssertTrue(refused.isEmpty,"Missing new copy must keep the original veto")
                    XCTAssertTrue(try j.pending().contains{$0.relativePath=="Cartella1/a.jpg" && $0.kind == .upsert})
                    XCTAssertEqual(try tree(raws[0]).filter{$0.key.hasPrefix("Cartella1/")},before)
                    try cycle("missing-new-copy")
                    XCTAssertEqual(try tree(raws[0]).filter{$0.key.hasPrefix("Cartella1/")},before)
                    XCTAssertTrue(try j.pending().contains{$0.relativePath=="Cartella1/a.jpg" && $0.kind == .upsert})
                    return
                }
            case 10:
                try move(0,"Cartella1","Cartella1 ")
                try move(1,"Cartella1","Cartella1 ")
                let retained=try tree(raws[1])
                try rectify([0],expect:1)
                try cycle("only-first-root-corrected")
                XCTAssertEqual(try tree(raws[0]),try tree(sources[0]))
                XCTAssertEqual(try tree(raws[1]),retained)
                XCTAssertEqual(try names(0).count,0);XCTAssertEqual(try names(1).count,1)
                try rectify([1],expect:1)
            case 11:
                try fm.moveItem(at:sources[0].appendingPathComponent("Cartella1"),to:sources[1].appendingPathComponent("Trasferita"))
                try observeBoth()
            case 12:
                try move(0,"Cartella1","Cartella1.")
                try fm.moveItem(at:sources[0].appendingPathComponent("Cartella1."),to:sources[1].appendingPathComponent("Trasferita."))
                try observeBoth();try rectify([1],expect:1)
            case 13:
                try move(0,"Cartella1/a.jpg","Cartella2/a-nuova.jpg")
                try move(0,"Cartella1/c.dng","Cartella3/c-nuova.dng")
            case 14,38:
                let tmp=baseSource.appendingPathComponent("swap-temporary")
                try fm.moveItem(at:sources[0].appendingPathComponent("Cartella1"),to:tmp)
                try fm.moveItem(at:sources[1].appendingPathComponent("Cartella1"),to:sources[0].appendingPathComponent("Cartella1"))
                try fm.moveItem(at:tmp,to:sources[1].appendingPathComponent("Cartella1"))
                try observeBoth()
                if scenario==38 {
                    let result=try worker().runCycle(enabled:true)
                    XCTAssertEqual(result.failed,0)
                    XCTAssertFalse(result.interrupted)
                    XCTAssertTrue(try j.pendingUploads(limit:1).isEmpty)
                    let missing=raws[1].appendingPathComponent("Cartella1/b.jpg")
                    try fm.removeItem(at:missing)
                    try cycle("swap-missing-peer-leaf")
                    XCTAssertEqual(try scalarForReproduction(database,"SELECT COUNT(*) FROM selective_name_exception WHERE original_path='Cartella1'"),2)
                    XCTAssertFalse(fm.fileExists(atPath:missing.path))
                    XCTAssertEqual(try tree(raws[0]),try tree(sources[0]))
                    return
                }
            case 15,16:
                try move(0,"Cartella1","Cartella1 ")
                if scenario==16 {try rectify([0],expect:1)}
                let pending=try j.pending()
                inv=try LocalInventory(path:database);j=try ChangeJournal(path:database);log=try SyncActivityLog(path:database)
                configure()
                XCTAssertEqual(try j.pending(),pending)
                if scenario==15 {XCTAssertEqual(try names(0).count,1);try rectify([0],expect:1)}
            case 19:
                let retained=try tree(raws[0])
                let offline=baseSource.appendingPathComponent("offline")
                try fm.moveItem(at:sources[0],to:offline)
                XCTAssertThrowsError(try observe(0))
                XCTAssertEqual(try tree(raws[0]),retained)
                XCTAssertFalse(try j.pending().contains{$0.rootID==roots[0] && $0.kind == .delete})
                try fm.moveItem(at:offline,to:sources[0])
                try observeBoth()
            case 20:
                // Core cancellation only: no assertion that the GUI timer
                // itself fired. Simulate the negative decision before any
                // rename; all other compatible work must still complete.
                try move(0,"Cartella1","Cartella1 ")
                let retained=try tree(raws[0])
                let proposed=try names(0)
                XCTAssertEqual(proposed.count,1)
                try put("independent.jpg",under:sources[1]);try observe(1)
                try cycle("declined-rectification")
                XCTAssertEqual(try tree(raws[0]),retained)
                XCTAssertEqual(try names(0).count,1)
                XCTAssertEqual(try Data(contentsOf:raws[1].appendingPathComponent("independent.jpg")),Data("independent.jpg".utf8))
                try rectify([0],expect:1)
            case 29:
                // Negative: a captured descendant was moved elsewhere,
                // rather than deleted. Do not equate root replacement
                // with disappearance of every old member.
                let old=try tree(raws[0]).filter{$0.key.hasPrefix("Cartella5/")}
                try fm.moveItem(at:sources[0].appendingPathComponent("Cartella5/a.jpg"),
                    to:sources[0].appendingPathComponent("moved-child.jpg"))
                try fm.removeItem(at:sources[0].appendingPathComponent("Cartella5"))
                try put("Cartella5/recreated.jpg",under:sources[0])
                try observeBoth();try cycle("replaced-but-child-moved")
                XCTAssertEqual(try Data(contentsOf:raws[0].appendingPathComponent("moved-child.jpg")),old["Cartella5/a.jpg"])
                for (p,bytes) in old where !p.hasSuffix("/") {
                    XCTAssertEqual(try Data(contentsOf:raws[0].appendingPathComponent(p)),bytes)
                }
                XCTAssertTrue(try j.pending().contains{$0.relativePath=="Cartella5/a.jpg" && $0.kind == .delete})
                XCTAssertGreaterThan(try scalarForReproduction(database,"SELECT COUNT(*) FROM selective_name_exception"),0)
                return
            case 26:
                // Combined day, with independent byte/path oracle after
                // every phase; no intermediate archive audit.
                for leaf in leaves {try put("Nuova/"+leaf,under:sources[0])}
                try Data("edited".utf8).write(to:sources[1].appendingPathComponent("Cartella4/d.psd"))
                try observeBoth();try cycle("day-add-edit");try exact("day-add-edit")
                try move(0,"Cartella1","Cartella1 ")
                try move(1,"Cartella2/a.jpg","Cartella2/a?.jpg")
                try rectify([0],expect:1)
                try move(1,"Cartella2/a?.jpg","Cartella2/a-manuale.jpg")
                try cycle("day-rectify");try exact("day-rectify")
                try fm.moveItem(at:sources[0].appendingPathComponent("Nuova"),to:sources[1].appendingPathComponent("Nuova"))
                try fm.removeItem(at:sources[0].appendingPathComponent("Cartella5"))
                try put("Cartella5/recreated.jpg",under:sources[0])
                try observeBoth()
                let queued=try j.pending()
                inv=try LocalInventory(path:database);j=try ChangeJournal(path:database);log=try SyncActivityLog(path:database);configure()
                XCTAssertEqual(try j.pending(),queued)
            default: XCTFail("Unknown scenario \(scenario)")
            }
            try cycle("first-final");try exact("first-final")
            try cycle("idle");try exact("idle")
        }
    }

    func testV0198Checklist01Local()throws {try extendedChecklist(1,smb:false)}
    func testV0198Checklist01SMB()throws {try extendedChecklist(1,smb:true)}
    func testV0198Checklist02Local()throws {try extendedChecklist(2,smb:false)}
    func testV0198Checklist02SMB()throws {try extendedChecklist(2,smb:true)}
    func testV0198Checklist36Local()throws {try extendedChecklist(36,smb:false)}
    func testV0198Checklist36SMB()throws {try extendedChecklist(36,smb:true)}
    func testV0198Checklist37Local()throws {try extendedChecklist(37,smb:false)}
    func testV0198Checklist37SMB()throws {try extendedChecklist(37,smb:true)}
    func testV0198Checklist03Local()throws {try extendedChecklist(3,smb:false)}
    func testV0198Checklist03SMB()throws {try extendedChecklist(3,smb:true)}
    func testV0198Checklist35Local()throws {try extendedChecklist(35,smb:false)}
    func testV0198Checklist35SMB()throws {try extendedChecklist(35,smb:true)}
    func testV0198Checklist04Local()throws {try extendedChecklist(4,smb:false)}
    func testV0198Checklist04SMB()throws {try extendedChecklist(4,smb:true)}
    func testV0198Checklist05Local()throws {try extendedChecklist(5,smb:false)}
    func testV0198Checklist05SMB()throws {try extendedChecklist(5,smb:true)}
    func testV0198Checklist07Local()throws {try extendedChecklist(7,smb:false)}
    func testV0198Checklist07SMB()throws {try extendedChecklist(7,smb:true)}
    func testV0198Checklist40Local()throws {try extendedChecklist(40,smb:false)}
    func testV0198Checklist40SMB()throws {try extendedChecklist(40,smb:true)}
    func testV0198Checklist39Local()throws {try extendedChecklist(39,smb:false)}
    func testV0198Checklist39SMB()throws {try extendedChecklist(39,smb:true)}
    func testV0198Checklist28Local()throws {try extendedChecklist(28,smb:false)}
    func testV0198Checklist28SMB()throws {try extendedChecklist(28,smb:true)}
    func testV0198Checklist08Local()throws {try extendedChecklist(8,smb:false)}
    func testV0198Checklist08SMB()throws {try extendedChecklist(8,smb:true)}
    func testV0198Checklist10Local()throws {try extendedChecklist(10,smb:false)}
    func testV0198Checklist10SMB()throws {try extendedChecklist(10,smb:true)}
    func testV0198Checklist11Local()throws {try extendedChecklist(11,smb:false)}
    func testV0198Checklist11SMB()throws {try extendedChecklist(11,smb:true)}
    func testV0198Checklist12Local()throws {try extendedChecklist(12,smb:false)}
    func testV0198Checklist12SMB()throws {try extendedChecklist(12,smb:true)}
    func testV0198Checklist13Local()throws {try extendedChecklist(13,smb:false)}
    func testV0198Checklist13SMB()throws {try extendedChecklist(13,smb:true)}
    func testV0198Checklist38Local()throws {try extendedChecklist(38,smb:false)}
    func testV0198Checklist38SMB()throws {try extendedChecklist(38,smb:true)}
    func testV0198Checklist14Local()throws {try extendedChecklist(14,smb:false)}
    func testV0198Checklist14SMB()throws {try extendedChecklist(14,smb:true)}
    func testV0198Checklist15Local()throws {try extendedChecklist(15,smb:false)}
    func testV0198Checklist15SMB()throws {try extendedChecklist(15,smb:true)}
    func testV0198Checklist16Local()throws {try extendedChecklist(16,smb:false)}
    func testV0198Checklist16SMB()throws {try extendedChecklist(16,smb:true)}
    func testV0198Checklist19Local()throws {try extendedChecklist(19,smb:false)}
    func testV0198Checklist19SMB()throws {try extendedChecklist(19,smb:true)}
    func testV0198Checklist20Local()throws {try extendedChecklist(20,smb:false)}
    func testV0198Checklist20SMB()throws {try extendedChecklist(20,smb:true)}
    func testV0198Checklist21Local()throws {try extendedChecklist(21,smb:false)}
    func testV0198Checklist21SMB()throws {try extendedChecklist(21,smb:true)}
    func testV0198Checklist22Local()throws {try extendedChecklist(22,smb:false)}
    func testV0198Checklist22SMB()throws {try extendedChecklist(22,smb:true)}
    func testV0198Checklist23Local()throws {try extendedChecklist(23,smb:false)}
    func testV0198Checklist23SMB()throws {try extendedChecklist(23,smb:true)}
    func testV0198Checklist24Local()throws {try extendedChecklist(24,smb:false)}
    func testV0198Checklist24SMB()throws {try extendedChecklist(24,smb:true)}
    func testV0198Checklist25Local()throws {try extendedChecklist(25,smb:false)}
    func testV0198Checklist25SMB()throws {try extendedChecklist(25,smb:true)}
    func testV0198Checklist29Local()throws {try extendedChecklist(29,smb:false)}
    func testV0198Checklist29SMB()throws {try extendedChecklist(29,smb:true)}
    func testV0198Checklist26Local()throws {try extendedChecklist(26,smb:false)}
    func testV0198Checklist26SMB()throws {try extendedChecklist(26,smb:true)}


    // Actual photo workflow requested by the user. Real FSEvents on two
    // watched roots, different mapped target directories, ordinary cycles
    // after a single initial QUICK. Payloads are synthetic bytes, not codecs.
    private func photoWorkflowCrossRoot(_ mode:String,smb:Bool)throws {
        try withFixture(smb:smb) { baseSource,baseTarget,baseRaw,path,helper in
            let ids=["prova1","prova2"],targetNames=["foto1","foto2"]
            let sources=ids.map{baseSource.appendingPathComponent($0)}
            let targets=targetNames.map{baseTarget.appendingPathComponent($0)}
            let raws=targetNames.map{baseRaw.appendingPathComponent($0)}
            let large=mode=="realistic"
            let collision=mode=="collision" || mode=="collision-missing"
            let leafNames=["front.jpg","back.jpg","raw.dng","edit.psd"]
            let sizes=large ? [2_000_000,3_000_000,25_000_000,50_000_000] : [31,47,63,91]
            var original:[String:Data]=[:],edited:[String:Data]=[:]
            for i in 0..<2 {
                try fm.createDirectory(at:sources[i],withIntermediateDirectories:false)
                try fm.createDirectory(at:targets[i],withIntermediateDirectories:false)
                try put("keep-\(i)/independent.jpg",under:sources[i])
            }
            let initialFolder=sources[0].appendingPathComponent("Foto1")
            try fm.createDirectory(at:initialFolder,withIntermediateDirectories:false)
            for i in leafNames.indices {
                let content=Data(repeating:UInt8(10+i),count:sizes[i])
                original[leafNames[i]]=content
                try content.write(to:initialFolder.appendingPathComponent(leafNames[i]))
                // Non-future mtime, unchanged file is distinguishable by content.
            }
            if collision {
                try put("Foto1-/existing.jpg",under:sources[1])
            }
            let inv=try LocalInventory(path:path),j=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
            inv.experimentalSourceNameLineage=false
            inv.experimentalLineageQueueProtection=false
            inv.experimentalSelectiveNameExceptions=true
            j.experimentalSourceNameLineage=false
            let maps=try ids.indices.map{try MountedFolderMapping(rootID:ids[$0],source:sources[$0],target:targets[$0])}
            for i in 0..<2 {_=try inv.reconcile(rootID:ids[i],root:sources[i],origin:.initialInventory)}
            try j.verifyDirectoryBindings(maps,allowNewTarget:true)
            let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:maps)
            try audit(session,.quick)
            let ready=expectation(description:"Photo workflow monitor ready")
            ready.assertForOverFulfill=false
            let monitor=LocalMonitorService { u in if u.monitoring {ready.fulfill()} }
            monitor.start(roots:ids.indices.map{MonitorRoot(id:ids[$0],url:sources[$0])},databasePath:path)
            defer {
                monitor.stop()
                let stopped=expectation(description:"Photo workflow monitor stopped")
                monitor.afterStopped{stopped.fulfill()}
                wait(for:[stopped],timeout:20)
            }
            wait(for:[ready],timeout:20)
            XCTAssertTrue(monitor.safetyGate.isReady)
            func eventually(_ query:String,_ expected:Int)throws {
                let deadline=Date().addingTimeInterval(25)
                while Date()<deadline {
                    if monitor.safetyGate.isReady,(try? scalarForReproduction(path,query))==expected {
                        Thread.sleep(forTimeInterval:0.35)
                        if monitor.safetyGate.isReady,(try? scalarForReproduction(path,query))==expected {return}
                    }
                    Thread.sleep(forTimeInterval:0.1)
                }
                XCTAssertEqual(try scalarForReproduction(path,query),expected,query)
                XCTAssertTrue(monitor.safetyGate.isReady)
            }
            func exists(_ root:Int,_ rel:String,_ yes:Bool=true)throws {
                try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='\(ids[root])' AND relative_path='\(rel)'",yes ? 1:0)
            }
            func absentScope(_ root:Int,_ rel:String)throws {
                try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='\(ids[root])' AND (relative_path='\(rel)' OR instr(relative_path,'\(rel)/')=1)",0)
            }
            func localNames(_ root:Int)throws->[IncompatibleName] {
                try NameRectification.localMaintenanceRows(inv.incompatibleNames(rootID:ids[root],sourcePath:sources[root].path),journal:j)
            }
            func disk(_ root:URL)throws->[String:Data] {
                var out:[String:Data]=[:]
                func walk(_ dir:URL,_ prefix:String)throws {
                    for u in try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey]) {
                        let p=prefix+u.lastPathComponent
                        let v=try u.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                        XCTAssertNotEqual(v.isSymbolicLink,true)
                        if v.isDirectory==true {out[p+"/"]=Data();try walk(u,p+"/")}
                        else {out[p]=try Data(contentsOf:u)}
                    }
                }
                try walk(root,"")
                return out
            }
            func worker()throws->MountedFolderCopyWorker {
                let w=try MountedFolderCopyWorker(journal:j,log:log,mappings:maps,minimumStableAge:0,stageEngine:.rcloneDirect(helper))
                w.operationAllowed={monitor.safetyGate.isReady}
                return w
            }
            let consent=try MirrorAuthorization.capture(journal:j,mappings:maps)
            @discardableResult
            func cycle(_ label:String)throws->Bool {
                let w=try worker()
                let mirror=try MirrorDeletionWorker(journal:j,manifest:RecoveryManifest(path:path),log:log,mappings:maps,
                    policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),
                    authorization:consent,transferEngine:.rcloneDirect(helper))
                mirror.operationAllowed={monitor.safetyGate.isReady}
                let interrupted=try ordinaryCycle(j,maps[0],w,mirror,"photo-\(mode)-"+label,additionalMappings:[maps[1]])
                let pending=try j.pending(limit:1000)
                let active=try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception")
                print("V0198_PHOTO mode=\(mode) phase=\(label) uploads=\(pending.filter{$0.kind == .upsert}.count) deletes=\(pending.filter{$0.kind == .delete}.count) guards=\(active)")
                for job in pending {
                    print("V0198_PHOTO_JOB mode=\(mode) phase=\(label) root=\(job.rootID) kind=\(job.kind) path=\(job.relativePath.debugDescription)")
                }
                if !pending.isEmpty || active>0 {try dumpState(path,j,"photo-\(mode)-"+label)}
                return interrupted
            }
            func verifyExact(_ label:String)throws {
                for i in 0..<2 {
                    let actual=try disk(raws[i])
                    XCTAssertEqual(actual,try disk(sources[i]),"\(mode) \(label) \(ids[i])")
                    XCTAssertTrue(actual.keys.allSatisfy{WindowsPathSafety.validRelativePath($0.hasSuffix("/") ? String($0.dropLast()):$0)})
                }
                XCTAssertTrue(try j.pending(limit:1000).isEmpty,"\(mode) \(label)")
                XCTAssertEqual(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception"),0)
            }
            var interrupted=try cycle("baseline")
            // A real monitor gate can briefly close during startup.
            // Resume only a reported interrupted INITIAL copy, not a
            // completed cycle that failed its oracle. No second QUICK.
            let baselineDeadline=Date().addingTimeInterval(20)
            var resumes=0
            while interrupted && Date()<baselineDeadline && resumes<3 {
                while !monitor.safetyGate.isReady && Date()<baselineDeadline {
                    Thread.sleep(forTimeInterval:0.1)
                }
                guard monitor.safetyGate.isReady else {break}
                resumes+=1
                interrupted=try cycle("baseline-resume-\(resumes)")
            }
            print("V0198_BASELINE_RESUMES mode=\(mode) count=\(resumes) interrupted=\(interrupted)")
            try verifyExact("baseline")
            let retained=try disk(raws[0])
            let independent=try disk(raws[1])
            guard retained == (try disk(sources[0])),independent == (try disk(sources[1])),
                  try j.pending(limit:1000).isEmpty else {
                XCTFail("Photo workflow baseline not established; later safety assertions would be invalid")
                return
            }
            // Change JPG in place and PSD by replacement, like a save/export.
            // Retain a DNG unchanged, and add an exported JPEG.
            edited=original
            let jpg=Data(repeating:0xA1,count:sizes[0]+37)
            let psd=Data(repeating:0xC2,count:sizes[3]+53)
            let fh=try FileHandle(forWritingTo:initialFolder.appendingPathComponent("front.jpg"))
            try fh.truncate(atOffset:0);try fh.write(contentsOf:jpg);try fh.close()
            try psd.write(to:initialFolder.appendingPathComponent("edit.psd"),options:.atomic)
            edited["front.jpg"]=jpg;edited["edit.psd"]=psd
            let exported=Data(repeating:0xEF,count:large ? 2_500_000:101)
            try exported.write(to:initialFolder.appendingPathComponent("export.jpg"))
            edited["export.jpg"]=exported
            // Some real workdays delete an obsolete preview.
            try fm.removeItem(at:initialFolder.appendingPathComponent("back.jpg"))
            edited.removeValue(forKey:"back.jpg")
            var spelling="Foto1",finalName="Foto1"
            if mode=="before" {
                try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='prova1' AND relative_path='Foto1/edit.psd' AND file_size=\(psd.count)",1)
                try fm.moveItem(at:initialFolder.appendingPathComponent("front.jpg"),to:initialFolder.appendingPathComponent("front?.jpg"))
                try fm.moveItem(at:initialFolder,to:sources[0].appendingPathComponent("Foto1 "))
                spelling="Foto1 "
                try exists(0,"Foto1 /front?.jpg")
                try absentScope(0,"Foto1")
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE root_id='prova1' AND reason<>''",2)
                try cycle("invalid-before-move")
                XCTAssertEqual(try disk(raws[0]),retained)
                edited["front-.jpg"]=edited.removeValue(forKey:"front.jpg")
            }
            // No sync of the compatible edits before this move.
            try fm.moveItem(at:sources[0].appendingPathComponent(spelling),to:sources[1].appendingPathComponent(spelling))
            try absentScope(0,spelling)
            try exists(1,spelling+"/edit.psd")
            try eventually("SELECT COUNT(*) FROM file_inventory WHERE root_id='prova2' AND relative_path='\(spelling)/edit.psd' AND file_size=\(psd.count)",1)
            if mode=="after" || collision {
                try fm.moveItem(at:sources[1].appendingPathComponent(spelling+"/export.jpg"),to:sources[1].appendingPathComponent(spelling+"/export.jpg "))
                try fm.moveItem(at:sources[1].appendingPathComponent(spelling),to:sources[1].appendingPathComponent("Foto1."))
                spelling="Foto1.";finalName="Foto1-"
                try exists(1,"Foto1./export.jpg ")
                try absentScope(1,"Foto1")
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE root_id='prova2' AND reason<>''",2)
            }
            // An ordinary cycle is allowed to see invalid names before the
            // operator approves rectification. Never delete the previous
            // server copy while the new mapping has unresolved uploads.
            if mode=="before" || mode=="after" || collision {
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE root_id='prova1' AND reason<>''",0)
                try cycle("invalid-after-move")
                XCTAssertEqual(try disk(raws[0]),retained)
                XCTAssertEqual(try disk(raws[1]),independent)
                XCTAssertTrue(try j.pending().contains{$0.rootID=="prova2" && $0.kind == .upsert})
                let names=try localNames(1)
                XCTAssertEqual(names.count,2)
                if collision {
                    // Corrected folder name already occupied on the new
                    // source. A collision must not merge or overwrite it.
                    let old=try disk(sources[1])
                    let result=try monitor.rectifyQueuedNames(names.filter{$0.relativePath=="Foto1."},pendingOnly:false,shouldContinue:{true})
                    XCTAssertEqual(result.sourceRenamed,0)
                    XCTAssertEqual(try disk(sources[1]),old)
                    try cycle("collision-held")
                    XCTAssertEqual(try disk(raws[0]),retained)
                    XCTAssertEqual(try disk(raws[1]),independent)
                    finalName="Foto1-finished"
                    try fm.moveItem(at:sources[1].appendingPathComponent(spelling),to:sources[1].appendingPathComponent(finalName))
                    try exists(1,finalName+"/export.jpg ")
                    try absentScope(1,spelling)
                    try eventually("SELECT COUNT(*) FROM source_name_members WHERE root_id='prova2' AND reason<>''",1)
                }
                let remaining=try localNames(1)
                let result=try monitor.rectifyQueuedNames(remaining,pendingOnly:false,shouldContinue:{true})
                XCTAssertEqual(result.sourceRenamed,collision ? 1:2)
                XCTAssertEqual(result.failed,0)
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",0)
                try exists(1,finalName+"/edit.psd")
                try exists(1,finalName+(mode=="before" ? "/front-.jpg":"/export.jpg"))
                try absentScope(1,spelling)
            }
            // Force a copy-only page to exercise copy-before-delete while
            // there are still new files in the queue, not a second archive audit.
            let partial=try worker().runOnce(enabled:true,maxJobs:1)
            XCTAssertEqual(partial.failed,0)
            XCTAssertEqual(try disk(raws[0]),retained,"Old copy survives incomplete new upload")
            XCTAssertFalse(try j.pendingUploads(limit:1).isEmpty)
            if mode=="collision-missing" {
                let copy=try worker().runCycle(enabled:true)
                XCTAssertEqual(copy.failed,0)
                XCTAssertTrue(try j.pendingUploads(limit:1).isEmpty)
                let missing=raws[1].appendingPathComponent(finalName+"/export.jpg")
                let data=try Data(contentsOf:missing)
                let attrs=try fm.attributesOfItem(atPath:missing.path)
                try fm.removeItem(at:missing)
                try cycle("collision-missing-leaf")
                XCTAssertGreaterThan(try scalarForReproduction(path,"SELECT COUNT(*) FROM selective_name_exception WHERE root_id='prova2' AND original_path='Foto1'"),0)
                XCTAssertTrue(try j.pending().contains{$0.rootID=="prova2" && $0.relativePath=="Foto1" && $0.kind == .delete})
                try data.write(to:missing)
                if let date=attrs[.modificationDate] {try fm.setAttributes([.modificationDate:date],ofItemAtPath:missing.path)}
                // The raw server restoration may not yet be visible in
                // the mounted namespace. Wait only for independent mount
                // visibility, not for successful engine reconciliation.
                if smb {
                    let mounted=targets[1].appendingPathComponent(finalName+"/export.jpg")
                    let deadline=Date().addingTimeInterval(35)
                    let started=Date()
                    var visible=false
                    repeat {
                        let names=try? fm.contentsOfDirectory(atPath:mounted.deletingLastPathComponent().path)
                        if names?.contains(where:{$0.utf8.elementsEqual("export.jpg".utf8)})==true,
                           (try? Data(contentsOf:mounted))==data {
                            visible=true;break
                        }
                        Thread.sleep(forTimeInterval:0.25)
                    } while Date()<deadline
                    print("V0198_RESTORED_VISIBILITY seconds=\(Date().timeIntervalSince(started)) visible=\(visible)")
                    XCTAssertTrue(visible,"External restoration must become visible through SMB")
                }
                // Keep the original assertion and expose raw vs mounted
                // metadata; a server-side write need not invalidate macOS's
                // SMB caches immediately.
                for (side,url) in [("source",sources[1].appendingPathComponent(finalName+"/export.jpg")),
                    ("raw",missing),("mounted",targets[1].appendingPathComponent(finalName+"/export.jpg"))] {
                    do {
                        let fp=try SeededArchiveVerifier.fingerprint(url)
                        print("V0198_RESTORED_LEAF side=\(side) size=\(fp.size) modified=\(fp.modifiedAt)")
                    } catch {print("V0198_RESTORED_LEAF side=\(side) error=\(error)")}
                }
            }
            try cycle("first-final")
            let actual=try disk(raws[1].appendingPathComponent(finalName))
            XCTAssertEqual(actual,edited,"Edited JPEG/PSD, unchanged DNG, export and removed preview")
            XCTAssertFalse(fm.fileExists(atPath:raws[0].appendingPathComponent("Foto1").path))
            try verifyExact("first-final")
            try cycle("idle");try verifyExact("idle")
            if mode=="roundtrip" {
                // User reopens the finished work and moves it back with a
                // newly invalid name. Repeat the same protection in reverse.
                try fm.moveItem(at:sources[1].appendingPathComponent(finalName),to:sources[0].appendingPathComponent("Foto1 "))
                try absentScope(1,finalName);try exists(0,"Foto1 /edit.psd")
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE root_id='prova1' AND reason<>''",1)
                let held=try disk(raws[1])
                try cycle("return-invalid")
                XCTAssertEqual(try disk(raws[1]),held)
                let result=try monitor.rectifyQueuedNames(localNames(0),pendingOnly:false,shouldContinue:{true})
                XCTAssertEqual(result.sourceRenamed,1);XCTAssertEqual(result.failed,0)
                try eventually("SELECT COUNT(*) FROM source_name_members WHERE reason<>''",0)
                try exists(0,"Foto1/edit.psd");try absentScope(0,"Foto1 ")
                try cycle("return-final");try verifyExact("return-final")
                XCTAssertEqual(try disk(raws[0].appendingPathComponent("Foto1")),edited)
                try cycle("return-idle");try verifyExact("return-idle")
            }
        }
    }

    func testV0198PhotoWorkflowRealisticLocal()throws {try photoWorkflowCrossRoot("realistic",smb:false)}
    func testV0198PhotoWorkflowRealisticSMB()throws {try photoWorkflowCrossRoot("realistic",smb:true)}
    func testV0198PhotoWorkflowBeforeLocal()throws {try photoWorkflowCrossRoot("before",smb:false)}
    func testV0198PhotoWorkflowBeforeSMB()throws {try photoWorkflowCrossRoot("before",smb:true)}
    func testV0198PhotoWorkflowAfterLocal()throws {try photoWorkflowCrossRoot("after",smb:false)}
    func testV0198PhotoWorkflowAfterSMB()throws {try photoWorkflowCrossRoot("after",smb:true)}
    func testV0198PhotoWorkflowCollisionMissingLocal()throws {try photoWorkflowCrossRoot("collision-missing",smb:false)}
    func testV0198PhotoWorkflowCollisionMissingSMB()throws {try photoWorkflowCrossRoot("collision-missing",smb:true)}
    func testV0198PhotoWorkflowCollisionLocal()throws {try photoWorkflowCrossRoot("collision",smb:false)}
    func testV0198PhotoWorkflowCollisionSMB()throws {try photoWorkflowCrossRoot("collision",smb:true)}
    func testV0198PhotoWorkflowRoundtripLocal()throws {try photoWorkflowCrossRoot("roundtrip",smb:false)}
    func testV0198PhotoWorkflowRoundtripSMB()throws {try photoWorkflowCrossRoot("roundtrip",smb:true)}

    func testV0198UserInitialSMB()throws {try userTwoSourceScenario("initial",smb:true)}
    func testV0198UserBeforeFirstSMB()throws {try userTwoSourceScenario("before-first",smb:true)}
    func testV0198UserPublishedSMB()throws {try userTwoSourceScenario("published",smb:true)}
    func testV0198UserCombinedSMB()throws {try userTwoSourceScenario("combined",smb:true)}
    func testV0198UserInitialLocal()throws {try userTwoSourceScenario("initial",smb:false)}
    func testV0198UserBeforeFirstLocal()throws {try userTwoSourceScenario("before-first",smb:false)}
    func testV0198UserPublishedLocal()throws {try userTwoSourceScenario("published",smb:false)}
    func testV0198UserCombinedLocal()throws {try userTwoSourceScenario("combined",smb:false)}

    func testV0198RepeatedIncompatibleRenameLocal()throws {try postInitialMonitorRenames(smb:false,invalidAgain:true)}
    func testV0198RepeatedIncompatibleRenameSMB()throws {try postInitialMonitorRenames(smb:true,invalidAgain:true)}
    func testV0198CompatibleRenameAfterInitialCorrectionLocal()throws {try postInitialMonitorRenames(smb:false,invalidAgain:false)}
    func testV0198CompatibleRenameAfterInitialCorrectionSMB()throws {try postInitialMonitorRenames(smb:true,invalidAgain:false)}
    func testV0198RepeatedMultiRootLocal()throws {try postInitialMonitorRenames(smb:false,invalidAgain:true,multiRoot:true)}
    func testV0198RepeatedMultiRootSMB()throws {try postInitialMonitorRenames(smb:true,invalidAgain:true,multiRoot:true)}
    func testV0198RepeatedMirrorOffLocal()throws {try postInitialMonitorRenames(smb:false,invalidAgain:true,mirrorEnabled:false)}
    func testV0198RepeatedMirrorOffSMB()throws {try postInitialMonitorRenames(smb:true,invalidAgain:true,mirrorEnabled:false)}


    func testV0197PublishedExcursionAutomaticLocal()throws {try publishedExcursion(smb:false,automatic:true)}
    func testV0197PublishedExcursionManualSMB()throws {try publishedExcursion(smb:true,automatic:false)}
    func testV0197PublishedExcursionAutomaticSMB()throws {try publishedExcursion(smb:true,automatic:true)}

    private func ordinaryRemoval(smb:Bool)throws {
        try withFixture(smb:smb) { source,target,raw,path,helper in
            for name in ["remove/a.jpg","remove/sub/b.jpg","move/c.jpg","keep.jpg","file.jpg"] {try put(name,under:source)}
            let inventory=try LocalInventory(path:path),journal=try ChangeJournal(path:path),log=try SyncActivityLog(path:path)
            inventory.experimentalSourceNameLineage=false
            inventory.experimentalLineageQueueProtection=false
            inventory.experimentalSelectiveNameExceptions=true
            journal.experimentalSourceNameLineage=false
            _=try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
            let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
            try journal.verifyDirectoryBindings([map],allowNewTarget:true)
            let session=try SeededArchiveSession(database:URL(fileURLWithPath:path),mappings:[map])
            try audit(session,.quick)
            let worker=try MountedFolderCopyWorker(journal:journal,log:log,mappings:[map],minimumStableAge:0,stageEngine:.rcloneDirect(helper))
            XCTAssertEqual(try worker.runCycle(enabled:true).failed,0)
            try audit(session,.quick)
            let consent=try MirrorAuthorization.capture(journal:journal,mappings:[map])
            let mirror=try MirrorDeletionWorker(journal:journal,manifest:RecoveryManifest(path:path),log:log,mappings:[map],
                policy:MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil),
                authorization:consent,transferEngine:.rcloneDirect(helper))
            try put("never-published /child.jpg",under:source)
            try put("never-published.jpg ",under:source)
            try put("not-copied/a.jpg",under:source)
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:1)
            // Create then remove before any transfer, plus ordinary published removal and rename.
            for name in ["never-published ","never-published.jpg ","not-copied","remove","file.jpg"] {
                try fm.removeItem(at:source.appendingPathComponent(name))
            }
            try fm.moveItem(at:source.appendingPathComponent("move"),to:source.appendingPathComponent("moved"))
            _=try inventory.reconcile(rootID:"photos",root:source,eventID:2)
            try dumpState(path,journal,"v0197-before-cycle")
            try ordinaryCycle(journal,map,worker,mirror,"ordinary-removal")
            try dumpState(path,journal,"v0197-after-first-cycle")
            XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"All safe residual deletes must close in the first cycle without QUICK")
            try ordinaryCycle(journal,map,worker,mirror,"ordinary-removal-next")
            for name in ["remove","file.jpg","move","not-copied","never-published ","never-published.jpg "] {
                XCTAssertFalse(try fm.contentsOfDirectory(atPath:raw.path).contains{Array($0.utf8)==Array(name.utf8)})
            }
            XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("moved/c.jpg")),Data("move/c.jpg".utf8))
            XCTAssertEqual(try Data(contentsOf:raw.appendingPathComponent("keep.jpg")),Data("keep.jpg".utf8))
            try dumpState(path,journal,"v0197-ordinary-removal")
            XCTAssertTrue(try journal.pending(limit:1000).isEmpty,"No QUICK needed for ordinary deletion or never-published paths")
        }
    }
    func testV0197OrdinaryRemovalLocal()throws {try ordinaryRemoval(smb:false)}
    func testV0197OrdinaryRemovalSMB()throws {try ordinaryRemoval(smb:true)}
}
