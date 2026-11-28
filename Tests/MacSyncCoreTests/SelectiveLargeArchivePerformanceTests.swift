import Darwin
import Foundation
import SQLite3
import XCTest
@testable import MacSyncCore

final class SelectiveLargeArchivePerformanceTests:XCTestCase {
    private struct ResourceSample {
        let cpu:Double
        let peakRSS:Int64
        static func read()->ResourceSample {
            var usage=rusage()
            guard getrusage(RUSAGE_SELF,&usage)==0 else { return .init(cpu:-1,peakRSS:-1) }
            let user=Double(usage.ru_utime.tv_sec)+Double(usage.ru_utime.tv_usec)/1_000_000
            let system=Double(usage.ru_stime.tv_sec)+Double(usage.ru_stime.tv_usec)/1_000_000
            return .init(cpu:user+system,peakRSS:Int64(usage.ru_maxrss))
        }
    }
    private func measured<T>(_ label:String,_ body:()throws->T)throws->T {
        let before=ResourceSample.read(),tick=ProcessInfo.processInfo.systemUptime
        let result=try body()
        let after=ResourceSample.read()
        let cpu=before.cpu<0 || after.cpu<0 ? -1 : after.cpu-before.cpu
        print("SELECTIVE_LARGE_METRIC phase=\(label) wall_seconds=\(ProcessInfo.processInfo.systemUptime-tick) cpu_seconds=\(cpu) cumulative_peak_rss_bytes=\(after.peakRSS)")
        return result
    }
    private func dbMetrics(_ url:URL,label:String)throws {
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
        let db=try XCTUnwrap(handle)
        defer {sqlite3_close(db)}
        var stmt:OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db,"SELECT page_count*page_size FROM pragma_page_count(),pragma_page_size();",-1,&stmt,nil),SQLITE_OK)
        let q=try XCTUnwrap(stmt)
        defer {sqlite3_finalize(q)}
        XCTAssertEqual(sqlite3_step(q),SQLITE_ROW)
        let bytes=sqlite3_column_int64(q,0)
        let wal=(try? FileManager.default.attributesOfItem(atPath:url.path+"-wal")[.size] as? NSNumber)?.int64Value ?? 0
        print("SELECTIVE_LARGE_DB layout=\(label) logical_bytes=\(bytes) wal_bytes=\(wal)")
    }

    func testLargeFinalistArchive()throws {
        guard ProcessInfo.processInfo.environment["MACSYNC_SELECTIVE_LARGE"]=="1" else {
            throw XCTSkip("Large finalist archive opt-in")
        }
        let fm=FileManager.default
        let base=fm.temporaryDirectory.appendingPathComponent("MacSync-large-finalist-"+UUID().uuidString).resolvingSymlinksInPath()
        defer {try? fm.removeItem(at:base)}
        let source=base.appendingPathComponent("source"),target=base.appendingPathComponent("target")
        let folderCount=18182,filesPerFolder=10,total=folderCount*(filesPerFolder+1)
        let fixed=Date(timeIntervalSince1970:1_700_000_000),bytes=Data(repeating:0x42,count:64)
        print("SELECTIVE_LARGE_BEGIN files=\(folderCount*filesPerFolder) directories=\(folderCount) entries=\(total)")
        try measured("fixture") {
            for root in [source,target] {
                try fm.createDirectory(at:root,withIntermediateDirectories:true)
                for n in 0..<folderCount {
                    let folder=root.appendingPathComponent("folder-\(n)")
                    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
                    for k in 0..<filesPerFolder {
                        let file=folder.appendingPathComponent("photo-\(k).jpg")
                        try bytes.write(to:file)
                        try fm.setAttributes([.modificationDate:fixed],ofItemAtPath:file.path)
                    }
                }
            }
        }
        let map=try MountedFolderMapping(rootID:"photos",source:source,target:target)
        let a=base.appendingPathComponent("baseline.sqlite"),d=base.appendingPathComponent("selective.sqlite")
        let baseline=try LocalInventory(path:a.path),candidate=try LocalInventory(path:d.path)
        let ja=try ChangeJournal(path:a.path),jd=try ChangeJournal(path:d.path)
        baseline.experimentalSourceNameLineage=false
        baseline.experimentalLineageQueueProtection=false
        baseline.experimentalSelectiveNameExceptions=false
        ja.experimentalSourceNameLineage=false
        candidate.experimentalSourceNameLineage=false
        candidate.experimentalLineageQueueProtection=false
        candidate.experimentalSelectiveNameExceptions=true
        jd.experimentalSourceNameLineage=false
        let reverse = ProcessInfo.processInfo.environment["MACSYNC_SELECTIVE_REVERSE"] == "1"
        print("SELECTIVE_LARGE_ORDER reverse=\(reverse)")
        let initialOrder = [("A",baseline,ja),("D",candidate,jd)]
        for (label,inventory,journal) in (reverse ? Array(initialOrder.reversed()) : initialOrder) {
            let result=try measured("\(label)_initial") {
                try inventory.reconcile(rootID:"photos",root:source,origin:.initialInventory)
            }
            XCTAssertEqual(result.inspected,total)
            XCTAssertEqual(result.queuedUpserts,0)
            XCTAssertEqual(result.queuedDeletes,0)
            try journal.verifyDirectoryBindings([map],allowNewTarget:true)
        }
        let aa=try ArchiveAudit(journal:ja,mappings:[map]),ad=try ArchiveAudit(journal:jd,mappings:[map])
        // Scoped findings are released after each report, rather than retaining
        // six full archive copies. Same fixture, reverse QUICK repeat order.
        func audit(_ label:String,_ engine:ArchiveAudit,mode:ArchiveAuditMode)throws {
            let report=try measured(label){try engine.run(mode:mode,repair:true)}
            XCTAssertEqual(report.findings.count,total)
            XCTAssertTrue(report.findings.allSatisfy{$0.kind == .matching})
            XCTAssertEqual(report.bytesRead,0)
            XCTAssertEqual(report.queuedRepairs,0)
            print("SELECTIVE_LARGE_AUDIT phase=\(label) entries=\(report.findings.count) report_seconds=\(report.seconds) source_scan=\(report.sourceMetrics?.scanSeconds ?? -1) target_scan=\(report.destinationMetrics?.scanSeconds ?? -1) compare=\(report.comparisonSeconds ?? -1) hash_calculations=\(report.hashCalculations ?? -1) listing_reads=\(report.directoryListingReads ?? -1) content_bytes=\(report.bytesRead)")
        }
        let auditOrder = [("A",aa),("D",ad)]
        let first = reverse ? Array(auditOrder.reversed()) : auditOrder
        for (label,engine) in first { try audit("\(label)_quick_first",engine,mode:.quick) }
        for (label,engine) in first.reversed() { try audit("\(label)_quick_repeat",engine,mode:.quick) }
        for (label,engine) in first { try audit("\(label)_intelligent",engine,mode:.intelligent) }
        XCTAssertTrue(try ja.pending().isEmpty)
        XCTAssertTrue(try jd.pending().isEmpty)
        // 40 changed folders, 9 modified files each. No remote content reads.
        for n in 0..<40 {
            for k in 0..<9 {
                let file=source.appendingPathComponent("folder-\(n)/photo-\(k).jpg")
                try Data(repeating:0x43,count:65).write(to:file)
                try fm.setAttributes([.modificationDate:fixed.addingTimeInterval(100)],ofItemAtPath:file.path)
            }
        }
        for (label,inventory) in [("D",candidate),("A",baseline)] {
            let count=try measured("\(label)_daily"){
                var jobs=0
                for n in 0..<40 {
                    let result=try inventory.reconcile(rootID:"photos",root:source,
                        subtree:source.appendingPathComponent("folder-\(n)"),eventID:UInt64(n+1))
                    jobs+=result.queuedUpserts
                    XCTAssertEqual(result.queuedDeletes,0)
                }
                return jobs
            }
            XCTAssertEqual(count,360)
        }
        XCTAssertEqual(try ja.pending(limit:1000).map(\.relativePath).sorted(),
                       try jd.pending(limit:1000).map(\.relativePath).sorted())
        var handle:OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(d.path,&handle,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
        let db=try XCTUnwrap(handle)
        defer {sqlite3_close(db)}
        XCTAssertFalse(try SelectiveNameExceptionStore.hasExceptions(db))
        try dbMetrics(a,label:"A")
        try dbMetrics(d,label:"D")
        print("SELECTIVE_LARGE_DONE entries=\(total) daily_jobs=360 content_bytes_read=0 exceptions=0")
    }
}
