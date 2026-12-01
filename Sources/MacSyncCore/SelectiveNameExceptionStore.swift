import Foundation
import SQLite3
import Darwin

/// Candidate laboratory: persistent, sparse vetoes for suspicious source
/// transitions. Never grants delete, publication or queue acknowledgement
/// authority. Normal inventory is the only archive-sized identity index.
enum SelectiveNameExceptionStore {
    private static let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
    private static func fail(_ db:OpaquePointer)->JournalError {
        .database(String(cString:sqlite3_errmsg(db)))
    }
    private static func exec(_ db:OpaquePointer,_ sql:String)throws {
        guard sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK else { throw fail(db) }
    }
    private static func prepare(_ db:OpaquePointer,_ sql:String)throws->OpaquePointer {
        var q:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&q,nil)==SQLITE_OK,let q else { throw fail(db) }
        return q
    }
    private static func bind(_ text:String,_ index:Int32,_ q:OpaquePointer,_ db:OpaquePointer)throws {
        guard !text.utf8.contains(0),text.withCString({sqlite3_bind_text(q,index,$0,-1,transient)})==SQLITE_OK else { throw fail(db) }
    }
    private static func bind(_ bytes:Data?,_ index:Int32,_ q:OpaquePointer,_ db:OpaquePointer)throws {
        if let bytes {
            guard bytes.count==33,bytes.withUnsafeBytes({sqlite3_bind_blob(q,index,$0.baseAddress,33,transient)})==SQLITE_OK else { throw fail(db) }
        } else {
            guard sqlite3_bind_null(q,index)==SQLITE_OK else { throw fail(db) }
        }
    }
    private static func string(_ q:OpaquePointer,_ col:Int32)throws->String {
        guard let ptr=sqlite3_column_text(q,col) else { throw SourceNameLineageStore.Failure.invalid }
        let bytes=Data(bytes:ptr,count:Int(sqlite3_column_bytes(q,col)))
        guard !bytes.contains(0),let result=String(data:bytes,encoding:.utf8) else { throw SourceNameLineageStore.Failure.invalid }
        return result
    }
    private static func fold(_ path:String)->String {
        path.split(separator:"/",omittingEmptySubsequences:false)
            .map{WindowsPathSafety.comparisonFold(String($0))}.joined(separator:"/")
    }
    private static func ancestors(_ path:String)->[String] {
        let parts=path.split(separator:"/",omittingEmptySubsequences:false)
        guard parts.count>1 else { return [] }
        return (1..<parts.count).map{parts.prefix($0).joined(separator:"/")}
    }
    private static func exact(_ a:String,_ b:String)->Bool { a.utf8.elementsEqual(b.utf8) }
    static func installed(_ db:OpaquePointer)throws->Bool {
        let q=try prepare(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='selective_name_exception';")
        defer { sqlite3_finalize(q) }
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }
    static func install(_ db:OpaquePointer)throws {
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        if try installed(db) {
            try installSpeculativeJobs(db)
            try installRestorationProof(db)
            try installObservationSequence(db)
            return
        }
        try SourceNameLineageStore.installIntegratedLayout(db)
        // Do not mix the two experimental stores or reinterpret prior
        // publication evidence. Start on a fresh lab profile.
        let q=try prepare(db,"SELECT (SELECT COUNT(*) FROM source_lineage_index)+(SELECT COUNT(*) FROM source_lineage_hold)+(SELECT COUNT(*) FROM file_inventory WHERE lineage_mapping_id IS NOT NULL);")
        defer { sqlite3_finalize(q) }
        guard sqlite3_step(q)==SQLITE_ROW,sqlite3_column_int64(q,0)==0 else { throw SourceNameLineageStore.Failure.invalid }
        try exec(db,"""
            CREATE INDEX idx_selective_live_identity ON file_inventory(root_id,lineage_observed_identity)
              WHERE lineage_observed_identity IS NOT NULL;
            CREATE TABLE selective_name_exception(
                id INTEGER PRIMARY KEY AUTOINCREMENT, root_id TEXT NOT NULL,
                source_binding TEXT NOT NULL,target_binding TEXT NOT NULL,
                original_path TEXT NOT NULL,current_path TEXT,
                identity BLOB CHECK(identity IS NULL OR length(identity)=33),
                kind TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('missing','incompatible','returned','moved','ambiguous')),
                observed_sequence INTEGER
            );
            CREATE INDEX idx_selective_exception_identity ON selective_name_exception(root_id,source_binding,target_binding,identity);
            CREATE INDEX idx_selective_exception_root ON selective_name_exception(root_id);
            CREATE TABLE selective_name_guard(
                exception_id INTEGER NOT NULL,root_id TEXT NOT NULL,path TEXT NOT NULL,folded TEXT NOT NULL,
                PRIMARY KEY(exception_id,path)
            ) WITHOUT ROWID;
            CREATE INDEX idx_selective_guard_root ON selective_name_guard(root_id);
            CREATE TABLE selective_name_detached(
                exception_id INTEGER NOT NULL,relative_path TEXT NOT NULL,kind TEXT NOT NULL,
                file_size INTEGER NOT NULL,modified_at REAL NOT NULL,change_stamp TEXT,identity BLOB,
                PRIMARY KEY(exception_id,relative_path)
            ) WITHOUT ROWID;
            """)
        try installSpeculativeJobs(db)
        try installRestorationProof(db)
        try installObservationSequence(db)
    }

    private static func installObservationSequence(_ db:OpaquePointer)throws {
        // The caller already owns BEGIN IMMEDIATE. Schema changes must
        // participate in that transaction; do not start or commit another.
        // NULL for pre-migration exceptions: never invent an old queue floor.
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        let q=try prepare(db,"PRAGMA table_info(selective_name_exception);")
        var hasColumn=false
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            if let name=sqlite3_column_text(q,1),String(cString:name)=="observed_sequence" { hasColumn=true }
            rc=sqlite3_step(q)
        }
        sqlite3_finalize(q)
        guard rc==SQLITE_DONE else { throw fail(db) }
        if !hasColumn {
            try exec(db,"ALTER TABLE selective_name_exception ADD COLUMN observed_sequence INTEGER;")
        }
    }

    private static func restorationInstalled(_ db:OpaquePointer)throws->Bool {
        let q=try prepare(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='selective_restore_proof';")
        defer { sqlite3_finalize(q) }
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    private static func installRestorationProof(_ db:OpaquePointer)throws {
        try exec(db,"""
            CREATE TABLE IF NOT EXISTS selective_clean_baseline(
                root_id TEXT PRIMARY KEY,source_binding TEXT NOT NULL,target_binding TEXT NOT NULL,
                scan TEXT NOT NULL,event TEXT NOT NULL,sequence INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS selective_restore_proof(
                exception_id INTEGER NOT NULL,path TEXT NOT NULL,
                delete_job INTEGER UNIQUE,restore_job INTEGER UNIQUE,
                PRIMARY KEY(exception_id,path)
            ) WITHOUT ROWID;
            -- Captured only with the clean-root certificate and exact
            -- detached rows, before any jobs for this exception are queued.
            CREATE TABLE IF NOT EXISTS selective_move_floor(
                exception_id INTEGER PRIMARY KEY,sequence INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS selective_remount_hold(
                exception_id INTEGER PRIMARY KEY
            );
            CREATE TABLE IF NOT EXISTS selective_retired_invalid(
                exception_id INTEGER NOT NULL,path TEXT NOT NULL,identity BLOB NOT NULL,
                PRIMARY KEY(exception_id,path)
            ) WITHOUT ROWID;
            -- A literal name may be hidden by SMB. This quarantine is not
            -- an active rename exception and cannot veto valid paths.
            CREATE TABLE IF NOT EXISTS selective_smb_quarantine(
                root_id TEXT NOT NULL,path TEXT NOT NULL,folded TEXT NOT NULL,
                PRIMARY KEY(root_id,path)
            ) WITHOUT ROWID;
            """)
    }

    // One conservative certificate per clean, completely matching root.
    // It is not a permanent file history. A changed inventory checkpoint
    // or queue sequence makes it ineligible for NEW exception capture.
    static func certifyCleanBaseline(_ db:OpaquePointer,root:String,source:String,target:String,
                                    snapshot:ChangeJournal.LineageAbsenceSnapshot)throws {
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        try installRestorationProof(db)
        let q=try prepare(db,"""
            INSERT INTO selective_clean_baseline(root_id,source_binding,target_binding,scan,event,sequence)
            VALUES(?,?,?,?,?,?)
            ON CONFLICT(root_id) DO UPDATE SET source_binding=excluded.source_binding,
              target_binding=excluded.target_binding,scan=excluded.scan,event=excluded.event,sequence=excluded.sequence;
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(target,3,q,db)
        try bind(snapshot.scan,4,q,db);try bind(snapshot.event,5,q,db)
        guard sqlite3_bind_int64(q,6,snapshot.sequence)==SQLITE_OK,sqlite3_step(q)==SQLITE_DONE else { throw fail(db) }
    }

    static func invalidateCertificate(_ db:OpaquePointer,root:String)throws {
        let q=try prepare(db,"DELETE FROM selective_clean_baseline WHERE root_id=?;")
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db)
        guard sqlite3_step(q)==SQLITE_DONE else { throw fail(db) }
    }

    // Fail closed on all unresolved publication/rectification state in this
    // root. This is deliberately stricter than normal copy eligibility.
    static func rootUncertain(_ db:OpaquePointer,root:String)throws->Bool {
        let q=try prepare(db,"""
            SELECT 1 WHERE EXISTS(SELECT 1 FROM publication_intents WHERE root_id=?1)
               OR EXISTS(SELECT 1 FROM transfer_recovery WHERE root_id=?1)
               OR EXISTS(SELECT 1 FROM upload_retry WHERE root_id=?1)
               OR EXISTS(SELECT 1 FROM retired_publication_evidence r JOIN change_queue c ON c.id=r.job_id WHERE c.root_id=?1)
               OR EXISTS(SELECT 1 FROM queue_rebuild_hold)
               OR EXISTS(SELECT 1 FROM name_rectification_batch)
               OR EXISTS(SELECT 1 FROM name_rectification_groups WHERE root_id=?1);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db)
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    private static func captureRestoreProof(_ db:OpaquePointer,id:Int64,root:String,source:String,target:String)throws {
        guard try !rootUncertain(db,root:root) else { return }
        let q=try prepare(db,"""
            INSERT INTO selective_restore_proof(exception_id,path)
            SELECT d.exception_id,d.relative_path FROM selective_name_detached d
            JOIN selective_clean_baseline b ON b.root_id=?2
            JOIN watched_roots w ON w.root_id=b.root_id
            WHERE d.exception_id=?1 AND d.identity IS NOT NULL AND d.kind IN ('file','directory')
              AND b.source_binding=?3 AND b.target_binding=?4
              AND b.scan=CAST(w.last_scan_at AS TEXT) AND b.event=COALESCE(w.last_event_id,'')
              AND b.sequence=COALESCE((SELECT seq FROM sqlite_sequence WHERE name='change_queue'),0)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=?2 AND c.completed=0);
            """)
        defer { sqlite3_finalize(q) }
        guard sqlite3_bind_int64(q,1,id)==SQLITE_OK else { throw fail(db) }
        try bind(root,2,q,db);try bind(source,3,q,db);try bind(target,4,q,db)
        guard sqlite3_step(q)==SQLITE_DONE else { throw fail(db) }
        // The new spelling can be queued before the old DELETE in the same
        // scan (or a new-first event). Both must be newer than the clean
        // captured checkpoint, rather than ordered relative to each other.
        let floor=try prepare(db,"""
            INSERT OR IGNORE INTO selective_move_floor(exception_id,sequence)
            SELECT ?1,b.sequence FROM selective_clean_baseline b
            WHERE b.root_id=?2 AND b.source_binding=?3 AND b.target_binding=?4
              AND EXISTS(SELECT 1 FROM selective_restore_proof p WHERE p.exception_id=?1);
            """)
        defer { sqlite3_finalize(floor) }
        guard sqlite3_bind_int64(floor,1,id)==SQLITE_OK else { throw fail(db) }
        try bind(root,2,floor,db);try bind(source,3,floor,db);try bind(target,4,floor,db)
        guard sqlite3_step(floor)==SQLITE_DONE else { throw fail(db) }
    }

    static func markOriginalDelete(_ db:OpaquePointer,root:String,source:String,old:TrackedItem,job:Int64)throws {
        guard let identity=old.storedLineageIdentity else { return }
        let q=try prepare(db,"""
            UPDATE selective_restore_proof SET delete_job=?1
            WHERE path=?2 AND delete_job IS NULL AND restore_job IS NULL
              AND exception_id IN (SELECT e.id FROM selective_name_exception e
                JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
                JOIN selective_name_detached d ON d.exception_id=e.id AND d.relative_path=?2 AND d.identity=?5
                WHERE e.root_id=?3 AND e.source_binding=?4);
            """)
        defer { sqlite3_finalize(q) }
        guard sqlite3_bind_int64(q,1,job)==SQLITE_OK else { throw fail(db) }
        try bind(old.relativePath,2,q,db);try bind(root,3,q,db);try bind(source,4,q,db);try bind(identity,5,q,db)
        guard sqlite3_step(q)==SQLITE_DONE else { throw fail(db) }
    }

    // The old generated DELETE must still be the exact pending job. A
    // genuinely edited/replaced file, preexisting or superseding job,
    // collision, or uncertain publication can never get this capability.
    static func restoreCandidate(_ db:OpaquePointer,root:String,source:String,row:TrackedItem)throws->Int64? {
        guard WindowsPathSafety.validRelativePath(row.relativePath),
              let identity=row.sourceLineageIdentity else { return nil }
        let q=try prepare(db,"""
            SELECT p.exception_id FROM selective_restore_proof p
            JOIN selective_name_exception e ON e.id=p.exception_id
            JOIN selective_name_detached d ON d.exception_id=p.exception_id AND d.relative_path=p.path
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            JOIN change_queue c ON c.id=p.delete_job AND c.root_id=e.root_id AND c.relative_path=p.path
            WHERE e.root_id=?1 AND e.source_binding=?2 AND e.state='returned' AND e.current_path=e.original_path
              AND p.path=?3 AND p.restore_job IS NULL AND d.identity=?4 AND d.kind=?5
              AND (d.kind='directory' OR (d.file_size=?6 AND d.modified_at=?7 AND d.change_stamp=?8))
              AND c.completed=0 AND c.kind='delete' AND c.origin='source_monitor'
              AND NOT EXISTS(SELECT 1 FROM change_queue other WHERE other.root_id=?1 AND other.relative_path=?3
                  AND other.id<>c.id AND (other.completed=0 OR other.id>c.id))
              AND NOT EXISTS(SELECT 1 FROM mirror_attempts m WHERE m.job_id=c.id)
              AND NOT EXISTS(SELECT 1 FROM retired_delete_evidence r WHERE r.job_id=c.id)
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other WHERE other.id<>e.id AND other.root_id=e.root_id
                  AND other.identity=e.identity);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(row.relativePath,3,q,db)
        try bind(try SourceNameLineageStore.identityBytes(identity),4,q,db);try bind(row.kind,5,q,db)
        guard sqlite3_bind_int64(q,6,row.size)==SQLITE_OK,sqlite3_bind_double(q,7,row.modifiedAt)==SQLITE_OK else { throw fail(db) }
        if let stamp=row.changeStamp { try bind(stamp,8,q,db) }
        else { guard sqlite3_bind_null(q,8)==SQLITE_OK else { throw fail(db) } }
        let rc=sqlite3_step(q)
        if rc==SQLITE_DONE { return nil }
        guard rc==SQLITE_ROW else { throw fail(db) }
        let id=sqlite3_column_int64(q,0)
        let next=sqlite3_step(q)
        if next==SQLITE_ROW { return nil }
        guard next==SQLITE_DONE else { throw fail(db) }
        guard try !rootUncertain(db,root:root) else { return nil }
        return id
    }

    static func markRestoredUpload(_ db:OpaquePointer,id:Int64,path:String,job:Int64)throws {
        let q=try prepare(db,"UPDATE selective_restore_proof SET restore_job=? WHERE exception_id=? AND path=? AND restore_job IS NULL;")
        defer { sqlite3_finalize(q) }
        guard sqlite3_bind_int64(q,1,job)==SQLITE_OK,sqlite3_bind_int64(q,2,id)==SQLITE_OK else { throw fail(db) }
        try bind(path,3,q,db)
        guard sqlite3_step(q)==SQLITE_DONE,sqlite3_changes(db)==1 else { throw SourceNameLineageStore.Failure.stale }
    }

    static func hasRestoredJob(_ db:OpaquePointer,job:Int64)throws->Bool {
        guard try installed(db),try restorationInstalled(db) else { return false }
        let q=try prepare(db,"SELECT 1 FROM selective_restore_proof WHERE restore_job=?;")
        defer { sqlite3_finalize(q) }
        guard sqlite3_bind_int64(q,1,job)==SQLITE_OK else { throw fail(db) }
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    // The worker has to prove an exact live source and an exact metadata
    // match on the already mounted destination before consuming this marker.
    // No blanket QUICK acknowledgment of source-monitor jobs.
    static func restoredUploadEligible(_ db:OpaquePointer,job:QueuedChange,source:String,target:String,
                                       identity:Data?=nil,fingerprint:SeedFileFingerprint?=nil)throws->Bool {
        guard try installed(db),try restorationInstalled(db) else { return false }
        // An older laboratory database without the new schema must take
        // the ordinary verification path until the next inventory migration.
        let schema=try prepare(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='selective_remount_hold';")
        defer { sqlite3_finalize(schema) }
        let state=sqlite3_step(schema)
        guard state==SQLITE_ROW || state==SQLITE_DONE else { throw fail(db) }
        guard state==SQLITE_ROW else { return false }
        let q=try prepare(db,"""
            SELECT d.identity,d.kind,d.file_size,d.modified_at,d.change_stamp
            FROM selective_restore_proof p
            JOIN selective_name_exception e ON e.id=p.exception_id
            JOIN selective_name_detached d ON d.exception_id=p.exception_id AND d.relative_path=p.path
            JOIN change_queue c ON c.id=p.restore_job AND c.root_id=e.root_id AND c.relative_path=p.path
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=p.path AND f.lineage_observed_identity=d.identity
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            WHERE c.id=?1 AND c.root_id=?2 AND c.relative_path=?3 AND c.completed=0 AND c.kind='upsert'
              AND c.origin='source_monitor' AND e.source_binding=?4 AND e.target_binding=?5
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND e.state='returned' AND e.current_path=e.original_path AND f.kind=d.kind
              AND (d.kind='directory' OR (f.file_size=d.file_size AND f.modified_at=d.modified_at AND f.change_stamp=d.change_stamp))
              AND NOT EXISTS(SELECT 1 FROM change_queue other WHERE other.root_id=?2 AND other.relative_path=?3
                    AND other.id<>c.id AND (other.completed=0 OR other.id>c.id))
              AND NOT EXISTS(SELECT 1 FROM blocked_name_jobs b WHERE b.job_id=c.id);
            """)
        defer { sqlite3_finalize(q) }
        guard sqlite3_bind_int64(q,1,job.id)==SQLITE_OK else { throw fail(db) }
        try bind(job.rootID,2,q,db);try bind(job.relativePath,3,q,db);try bind(source,4,q,db);try bind(target,5,q,db)
        let rc=sqlite3_step(q)
        if rc==SQLITE_DONE { return false }
        guard rc==SQLITE_ROW,sqlite3_column_bytes(q,0)==33,let p=sqlite3_column_blob(q,0) else { throw fail(db) }
        if let identity,let fingerprint {
            guard Data(bytes:p,count:33)==identity else { return false }
            let kind=try string(q,1)
            if kind=="file" {
                guard fingerprint.size==sqlite3_column_int64(q,2),
                      abs(fingerprint.modifiedAt-sqlite3_column_double(q,3))<0.002,
                      try string(q,4)=="\(fingerprint.inode):\(fingerprint.ctimeSeconds):\(fingerprint.ctimeNanos)" else { return false }
            }
        }
        let next=sqlite3_step(q)
        if next==SQLITE_ROW { return false }
        guard next==SQLITE_DONE else { throw fail(db) }
        return try !rootUncertain(db,root:job.rootID)
    }

    private static func installSpeculativeJobs(_ db:OpaquePointer)throws {
        try exec(db,"""
            CREATE TABLE IF NOT EXISTS selective_invalid_upload(
                job_id INTEGER PRIMARY KEY,root_id TEXT NOT NULL,source_binding TEXT NOT NULL,
                target_binding TEXT NOT NULL,path TEXT NOT NULL,
                identity BLOB NOT NULL CHECK(length(identity)=33)
            );
            -- Coalescing an exact job cannot carry its never-published
            -- evidence forward to a different job. Remove only obsolete
            -- markers, not active exception/guard/detached records.
            CREATE TRIGGER IF NOT EXISTS selective_invalid_job_removed
            AFTER DELETE ON change_queue
            BEGIN
                DELETE FROM selective_invalid_upload WHERE job_id=OLD.id;
            END;
            """)
    }

    static func retainedProofQueuePredicate(_ db:OpaquePointer)throws->String {
        guard try installed(db),try restorationInstalled(db) else { return "" }
        return "AND NOT EXISTS(SELECT 1 FROM selective_restore_proof p WHERE p.restore_job=q.id OR p.delete_job=q.id)"
    }

    // A clean, matching archive checkpoint preceding this scan proves the
    // newly observed path was not part of the synchronized source baseline.
    // It does not prove a hidden literal server object is absent.
    static func hasCurrentCleanCertificate(_ db:OpaquePointer,root:String,source:String)throws->Bool {
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        let q=try prepare(db,"""
            SELECT 1 FROM selective_clean_baseline b
            JOIN watched_roots w ON w.root_id=b.root_id
            JOIN directory_bindings t ON t.root_id=b.root_id AND t.role='target' AND t.stamp=b.target_binding
            WHERE b.root_id=?1 AND b.source_binding=?2
              AND b.scan=CAST(w.last_scan_at AS TEXT) AND b.event=COALESCE(w.last_event_id,'')
              AND b.sequence=COALESCE((SELECT seq FROM sqlite_sequence WHERE name='change_queue'),0)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=?1 AND c.completed=0);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(source,2,q,db)
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        guard rc==SQLITE_ROW else { return false }
        return try !rootUncertain(db,root:root)
    }


    /// A directory can arrive in a different watched root with its invalid
    /// spelling and full identity intact. Its birth time predates that root's
    /// last scan. Accept only the peer's independently proven exact invalid
    /// episode, never just a matching inode, basename, or empty queue.
    /// This is local job provenance, NOT proof of remote absence. Existing
    /// per-path history and publication checks still apply to the receiving
    /// root and retirement still installs literal SMB quarantine.
    private static func incomingInvalidDirectoryProof(_ db:OpaquePointer,root:String,source:String,
                                                       path:String,identity:Data)throws->Bool {
        guard try !rootUncertain(db,root:root) else {return false}
        let q=try prepare(db,"""
            SELECT e.root_id,e.source_binding,0 FROM selective_retired_invalid r
            JOIN selective_name_exception e ON e.id=r.exception_id
            JOIN watched_roots w ON w.root_id=e.root_id
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            JOIN directory_bindings target ON target.root_id=?1 AND target.role='target' AND target.stamp<>t.stamp
            WHERE e.root_id<>?1 AND e.source_binding<>?2 AND e.kind='directory'
              AND e.state='missing' AND e.current_path IS NULL
              AND e.identity=?4 AND r.identity=?4 AND r.path=?3
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=r.path)
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM file_inventory f WHERE f.root_id=e.root_id AND f.lineage_observed_identity=?4)
            UNION
            SELECT x.root_id,x.source_binding,1 FROM selective_invalid_upload x
            JOIN watched_roots w ON w.root_id=x.root_id
            JOIN directory_bindings s ON s.root_id=x.root_id AND s.role='source' AND s.stamp=x.source_binding
            JOIN directory_bindings t ON t.root_id=x.root_id AND t.role='target' AND t.stamp=x.target_binding
            JOIN directory_bindings target ON target.root_id=?1 AND target.role='target' AND target.stamp<>t.stamp
            JOIN file_inventory f ON f.root_id=x.root_id AND f.relative_path=x.path
              AND f.kind='directory' AND f.lineage_observed_identity=x.identity
            WHERE x.root_id<>?1 AND x.source_binding<>?2 AND x.path=?3 AND x.identity=?4
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h JOIN selective_name_exception e ON e.id=h.exception_id
                 WHERE e.root_id=x.root_id AND e.identity=x.identity);
            """)
        defer {sqlite3_finalize(q)}
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(path,3,q,db);try bind(identity,4,q,db)
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
        guard rc==SQLITE_ROW else {return false}
        let peer=try string(q,0),peerSource=try string(q,1),pending=sqlite3_column_int(q,2)==1
        let next=sqlite3_step(q)
        guard next==SQLITE_ROW || next==SQLITE_DONE else {throw fail(db)}
        guard next==SQLITE_DONE,try !rootUncertain(db,root:peer) else {return false}
        if pending {
            var old=TrackedItem(relativePath:path,kind:"directory",size:0,modifiedAt:0)
            old.storedLineageIdentity=identity
            return try speculativeJob(db,root:peer,source:peerSource,old:old) != nil
        }
        return true
    }

    // Only the very first source-monitor upload of a new, unpublishable
    // spelling can receive this provenance. Not proof of remote absence.
    static func canMarkSpeculative(_ db:OpaquePointer,root:String,source:String,row:TrackedItem,departingPath:String?=nil,cleanCheckpoint:Bool=false)throws->Bool {
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        guard !WindowsPathSafety.validRelativePath(row.relativePath),
              let identity=row.sourceLineageIdentity else { return false }
        let birth=Double(identity.birthSeconds)+Double(identity.birthNanos)/1_000_000_000
        let bytes=try SourceNameLineageStore.identityBytes(identity)
        // Nested changes can alter both the directory prefix and leaf.
        // Discover the proof only from a currently pending, independently
        // proven invalid ancestor. The marker must still pass the original
        // strict retirement predicate; a stale or uncertain marker is not
        // authority. No remote absence or compatible-path proof is inferred.
        var nestedProof=false
        // New incoming directory only: no same-root departure may borrow
        // peer provenance. Children use the existing exact parent proof.
        if row.kind=="directory",departingPath==nil {
            nestedProof=try incomingInvalidDirectoryProof(db,root:root,source:source,
                path:row.relativePath,identity:bytes)
        }
        // A uniquely departing, independently proven invalid child may
        // change its literal spelling again even when its new parent is
        // compatible. This is still only local never-published job proof.
        if !nestedProof,let departingPath,!WindowsPathSafety.validRelativePath(departingPath),
           try !rootUncertain(db,root:root) {
            var previous=TrackedItem(relativePath:departingPath,kind:row.kind,size:0,modifiedAt:0)
            previous.storedLineageIdentity=bytes
            nestedProof=try speculativeJob(db,root:root,source:source,old:previous) != nil
        }
        if !nestedProof,row.relativePath.contains("/"),try !rootUncertain(db,root:root) {
            let parents=try prepare(db,"""
                SELECT f.relative_path,f.kind,f.lineage_observed_identity
                FROM selective_invalid_upload x
                JOIN file_inventory f ON f.root_id=x.root_id AND f.relative_path=x.path
                    AND f.kind='directory' AND f.lineage_observed_identity=x.identity
                JOIN directory_bindings t ON t.root_id=x.root_id AND t.role='target' AND t.stamp=x.target_binding
                WHERE x.root_id=?1 AND x.source_binding=?2 AND instr(?3,x.path||'/')=1
                  AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h JOIN selective_name_exception e ON e.id=h.exception_id
                    WHERE e.root_id=x.root_id AND (e.original_path=x.path OR e.current_path=x.path))
                ORDER BY length(x.path) DESC;
                """)
            defer {sqlite3_finalize(parents)}
            try bind(root,1,parents,db);try bind(source,2,parents,db);try bind(row.relativePath,3,parents,db)
            // The nearest directory can be a proven child but have no
            // detached scope of its own. Search other exact ancestors too.
            var rc=sqlite3_step(parents)
            while rc==SQLITE_ROW && !nestedProof {
                defer {rc=sqlite3_step(parents)}
                guard sqlite3_column_bytes(parents,2)==33,let pointer=sqlite3_column_blob(parents,2) else {continue}
                let parent=try string(parents,0)
                var item=TrackedItem(relativePath:parent,kind:"directory",size:0,modifiedAt:0)
                item.storedLineageIdentity=Data(bytes:pointer,count:33)
                if try speculativeJob(db,root:root,source:source,old:item) != nil {
                    if departingPath==nil {
                        // This path is newly observed in this reconciliation.
                        // The independently proven invalid ancestor could
                        // not have published a compatible child by this name.
                        nestedProof=true
                    } else if let departingPath {
                        // A simultaneous nested rename must be the same
                        // captured identity under this ancestor's original
                        // scope, or an exact previously proven invalid child.
                        let captured=try prepare(db,"""
                            SELECT 1 FROM selective_name_exception e
                            JOIN selective_name_detached d ON d.exception_id=e.id
                            WHERE e.root_id=?1 AND e.source_binding=?2
                              AND e.current_path=?3 AND e.identity=?4 AND e.kind='directory'
                              AND e.state='incompatible'
                              AND d.relative_path=?5 AND d.identity=?6
                              AND instr(d.relative_path,e.original_path||'/')=1
                              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id);
                            """)
                        defer {sqlite3_finalize(captured)}
                        try bind(root,1,captured,db);try bind(source,2,captured,db);try bind(parent,3,captured,db)
                        try bind(item.storedLineageIdentity,4,captured,db);try bind(departingPath,5,captured,db);try bind(bytes,6,captured,db)
                        let step=sqlite3_step(captured)
                        guard step==SQLITE_ROW || step==SQLITE_DONE else {throw fail(db)}
                        nestedProof=step==SQLITE_ROW
                        if !nestedProof,Data(departingPath.utf8).starts(with:Data((parent+"/").utf8)) {
                            var previous=TrackedItem(relativePath:departingPath,kind:row.kind,size:0,modifiedAt:0)
                            previous.storedLineageIdentity=bytes
                            nestedProof=try speculativeJob(db,root:root,source:source,old:previous) != nil
                        }
                    }
                }
            }
            guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
        }
        let q=try prepare(db,"""
            SELECT 1 FROM watched_roots w
            JOIN directory_bindings s ON s.root_id=w.root_id AND s.role='source' AND s.stamp=?2
            JOIN directory_bindings t ON t.root_id=w.root_id AND t.role='target' AND length(t.stamp)>0
            WHERE w.root_id=?1 AND
              (?8=1 OR ((w.last_scan_at<?5 OR ?7=1)
                AND NOT EXISTS(SELECT 1 FROM selective_name_detached d JOIN selective_name_exception e ON e.id=d.exception_id
                    WHERE e.root_id=?1 AND d.identity=?4))
               OR EXISTS(SELECT 1 FROM selective_name_detached d JOIN selective_name_exception e ON e.id=d.exception_id
                    WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=t.stamp
                      AND d.identity=?4 AND e.state='incompatible' AND e.current_path IS NOT NULL
                      AND (d.relative_path=e.original_path OR instr(d.relative_path,e.original_path||'/')=1)
                      AND ?3=e.current_path||substr(d.relative_path,length(e.original_path)+1)))
              -- Earlier closed DELETEs under an existing literal quarantine
              -- are not evidence of publication in this new episode.
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=?1 AND c.relative_path=?3
                AND (c.completed=0 OR c.kind<>'delete' OR NOT EXISTS(
                  SELECT 1 FROM selective_smb_quarantine h WHERE h.root_id=c.root_id
                    AND (h.path=c.relative_path OR instr(c.relative_path,h.path||'/')=1))))
              AND NOT EXISTS(SELECT 1 FROM file_inventory f WHERE f.root_id=?1 AND f.lineage_observed_identity=?4
                  AND (?6 IS NULL OR f.relative_path<>?6))
              AND (?6 IS NULL OR ?8=1 OR EXISTS(SELECT 1 FROM selective_name_detached d
                JOIN selective_name_exception e ON e.id=d.exception_id
                WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=t.stamp
                  AND d.identity=?4 AND d.relative_path=?6 AND e.state='incompatible'
                  AND e.current_path IS NOT NULL
                  AND (d.relative_path=e.original_path OR instr(d.relative_path,e.original_path||'/')=1)
                  AND ?3=e.current_path||substr(d.relative_path,length(e.original_path)+1)))
              AND NOT EXISTS(SELECT 1 FROM publication_intents p WHERE p.root_id=?1 AND p.relative_path=?3)
              AND NOT EXISTS(SELECT 1 FROM transfer_recovery r WHERE r.root_id=?1 AND r.relative_path=?3)
              AND NOT EXISTS(SELECT 1 FROM upload_retry r WHERE r.root_id=?1 AND r.scope='root');
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(row.relativePath,3,q,db)
        try bind(try SourceNameLineageStore.identityBytes(identity),4,q,db)
        guard sqlite3_bind_double(q,5,birth)==SQLITE_OK else { throw fail(db) }
        if let departingPath { try bind(departingPath,6,q,db) }
        else { guard sqlite3_bind_null(q,6)==SQLITE_OK else { throw fail(db) } }
        guard sqlite3_bind_int(q,7,cleanCheckpoint ? 1:0)==SQLITE_OK,
              sqlite3_bind_int(q,8,nestedProof ? 1:0)==SQLITE_OK else { throw fail(db) }
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    static func markSpeculative(_ db:OpaquePointer,root:String,source:String,row:TrackedItem,job:Int64)throws {
        guard sqlite3_get_autocommit(db)==0,let identity=row.sourceLineageIdentity else { throw SourceNameLineageStore.Failure.invalid }
        let q=try prepare(db,"""
            INSERT INTO selective_invalid_upload(job_id,root_id,source_binding,target_binding,path,identity)
            SELECT ?1,?2,?3,t.stamp,?4,?5 FROM directory_bindings t
            WHERE t.root_id=?2 AND t.role='target';
            """)
        defer { sqlite3_finalize(q) }
        guard sqlite3_bind_int64(q,1,job)==SQLITE_OK else { throw fail(db) }
        try bind(root,2,q,db);try bind(source,3,q,db);try bind(row.relativePath,4,q,db)
        try bind(try SourceNameLineageStore.identityBytes(identity),5,q,db)
        guard sqlite3_step(q)==SQLITE_DONE,sqlite3_changes(db)==1 else { throw fail(db) }
    }

    /// Retire the exact speculative UPSERT, not an existing DELETE. A
    /// possible legacy target object remains protected and independently
    /// discoverable by archive maintenance. Never infer remote absence.
    private static func speculativeJob(_ db:OpaquePointer,root:String,source:String,old:TrackedItem)throws->Int64? {
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        guard !WindowsPathSafety.validRelativePath(old.relativePath),
              let identity=old.storedLineageIdentity else { return nil }
        let q=try prepare(db,"""
            SELECT c.id FROM selective_invalid_upload x
            JOIN directory_bindings t ON t.root_id=x.root_id AND t.role='target' AND t.stamp=x.target_binding
            JOIN change_queue c ON c.id=x.job_id AND c.root_id=x.root_id AND c.relative_path=x.path
            WHERE x.root_id=?1 AND x.source_binding=?2 AND x.path=?3 AND x.identity=?4
              AND c.completed=0 AND c.kind='upsert' AND c.origin='source_monitor'
              AND NOT EXISTS(SELECT 1 FROM change_queue other WHERE other.root_id=?1 AND other.relative_path=?3 AND other.id<>c.id
                AND (other.completed=0 OR other.kind<>'delete' OR other.id>=c.id OR NOT EXISTS(
                  SELECT 1 FROM selective_smb_quarantine h WHERE h.root_id=other.root_id
                    AND (h.path=other.relative_path OR instr(other.relative_path,h.path||'/')=1))))
              AND NOT EXISTS(SELECT 1 FROM publication_intents p WHERE p.root_id=?1 AND p.relative_path=?3)
              AND NOT EXISTS(SELECT 1 FROM transfer_recovery r WHERE r.root_id=?1 AND r.relative_path=?3)
              AND NOT EXISTS(SELECT 1 FROM upload_retry r WHERE r.root_id=?1 AND (r.scope='root' OR r.job_id=c.id))
              AND NOT EXISTS(SELECT 1 FROM retired_publication_evidence r WHERE r.job_id=c.id)
              AND NOT EXISTS(SELECT 1 FROM retired_delete_evidence r WHERE r.job_id=c.id)
              AND NOT EXISTS(SELECT 1 FROM name_rectification_monitor_links r WHERE r.job_id=c.id)
              AND NOT EXISTS(SELECT 1 FROM mirror_attempts r WHERE r.job_id=c.id);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(old.relativePath,3,q,db);try bind(identity,4,q,db)
        let rc=sqlite3_step(q)
        if rc==SQLITE_DONE { return nil }
        guard rc==SQLITE_ROW else { throw fail(db) }
        let job=sqlite3_column_int64(q,0)
        let next=sqlite3_step(q)
        if next==SQLITE_ROW { return nil }
        guard next==SQLITE_DONE else { throw fail(db) }
        return job
    }

    /// Keep the exact, still unpublishable pending job if only its file
    /// contents/metadata changed. The inventory is updated normally; no
    /// publication, deletion, or new receipt is inferred from this check.
    /// A different identity, spelling, or uncertain job uses normal queueing.
    static func retainsUnpublishableJob(_ db:OpaquePointer,root:String,source:String,
                                       old:TrackedItem,row:TrackedItem)throws->Bool {
        guard old.kind=="file",row.kind=="file",exact(old.relativePath,row.relativePath),
              let identity=row.sourceLineageIdentity,
              try SourceNameLineageStore.identityBytes(identity)==old.storedLineageIdentity else {return false}
        return try speculativeJob(db,root:root,source:source,old:old) != nil
    }

    static func retireSpeculative(_ db:OpaquePointer,root:String,source:String,old:TrackedItem)throws->Bool {
        guard let job=try speculativeJob(db,root:root,source:source,old:old),
              let identity=old.storedLineageIdentity else {return false}
        // Remember only the root spelling of an exception whose exact
        // speculative job was retired. This is local-only provenance,
        // never evidence that a legacy server-side object does not exist.
        let receipt=try prepare(db,"""
            INSERT OR IGNORE INTO selective_retired_invalid(exception_id,path,identity)
            SELECT e.id,g.path,e.identity FROM selective_name_exception e
            JOIN selective_name_guard g ON g.exception_id=e.id AND g.root_id=e.root_id
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            WHERE e.root_id=?1 AND e.source_binding=?2 AND g.path=?3 AND e.identity=?4;
            """)
        defer { sqlite3_finalize(receipt) }
        try bind(root,1,receipt,db);try bind(source,2,receipt,db)
        try bind(old.relativePath,3,receipt,db);try bind(identity,4,receipt,db)
        guard sqlite3_step(receipt)==SQLITE_DONE else { throw fail(db) }
        let quarantine=try prepare(db,"INSERT OR IGNORE INTO selective_smb_quarantine(root_id,path,folded) VALUES(?,?,?);")
        defer { sqlite3_finalize(quarantine) }
        try bind(root,1,quarantine,db);try bind(old.relativePath,2,quarantine,db);try bind(fold(old.relativePath),3,quarantine,db)
        guard sqlite3_step(quarantine)==SQLITE_DONE else { throw fail(db) }
        for sql in ["DELETE FROM blocked_name_jobs WHERE job_id=?;",
                    "DELETE FROM selective_invalid_upload WHERE job_id=?;",
                    "DELETE FROM change_queue WHERE id=? AND completed=0 AND kind='upsert' AND origin='source_monitor';"] {
            let remove=try prepare(db,sql)
            defer { sqlite3_finalize(remove) }
            guard sqlite3_bind_int64(remove,1,job)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else { throw fail(db) }
        }
        guard sqlite3_changes(db)==1 else { throw SourceNameLineageStore.Failure.stale }
        return true
    }

    /// Byte-exact and Windows-equivalent ancestry veto. This table is checked
    /// after restart irrespective of the lab installation switch. A veto
    /// protects ancestors as well as the entire descendant tree.
    static func protects(_ db:OpaquePointer,root:String,path:String)throws->Bool {
        guard try installed(db) else { return false }
        let q=try prepare(db,"""
            SELECT 1 FROM selective_name_guard WHERE root_id=?1 AND
              (path=?2 OR instr(path,?2||'/')=1 OR instr(?2,path||'/')=1
               OR folded=?3 OR instr(folded,?3||'/')=1 OR instr(?3,folded||'/')=1)
            LIMIT 1;
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(path,2,q,db);try bind(fold(path),3,q,db)
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        if rc==SQLITE_ROW { return true }
        // Never allow an exceptional literal deletion on the strength of
        // a resolved local rename. Valid paths still use the ordinary
        // mirror identity, collision, nonrecursive and authorization gates.
        guard !WindowsPathSafety.validRelativePath(path),try quarantineInstalled(db) else { return false }
        let held=try prepare(db,"""
            SELECT 1 FROM selective_smb_quarantine WHERE root_id=?1 AND
              (path=?2 OR instr(path,?2||'/')=1 OR instr(?2,path||'/')=1
               OR folded=?3 OR instr(folded,?3||'/')=1 OR instr(?3,folded||'/')=1)
            LIMIT 1;
            """)
        defer { sqlite3_finalize(held) }
        try bind(root,1,held,db);try bind(path,2,held,db);try bind(fold(path),3,held,db)
        let result=sqlite3_step(held)
        guard result==SQLITE_ROW || result==SQLITE_DONE else { throw fail(db) }
        return result==SQLITE_ROW
    }

    private static func quarantineInstalled(_ db:OpaquePointer)throws->Bool {
        let q=try prepare(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='selective_smb_quarantine';")
        defer { sqlite3_finalize(q) }
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    static func hasRollbackProtection(_ db:OpaquePointer)throws->Bool {
        if try hasExceptions(db) { return true }
        guard try quarantineInstalled(db) else { return false }
        let q=try prepare(db,"SELECT 1 FROM selective_smb_quarantine LIMIT 1;")
        defer { sqlite3_finalize(q) }
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    /// Verified same-object SMB remount only; invoked inside the existing
    /// atomic directory binding migration. A certificate is not portable.
    static func rebindVerifiedTarget(_ db:OpaquePointer,root:String,old:String,new:String)throws {
        guard try installed(db) else { return }
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        try install(db)
        let conflict=try prepare(db,"SELECT 1 FROM selective_name_exception WHERE root_id=?1 AND target_binding=?2 LIMIT 1;")
        defer { sqlite3_finalize(conflict) }
        try bind(root,1,conflict,db);try bind(new,2,conflict,db)
        let rc=sqlite3_step(conflict)
        if rc==SQLITE_ROW { throw SourceNameLineageStore.Failure.invalid }
        guard rc==SQLITE_DONE else { throw fail(db) }
        for table in ["selective_name_exception","selective_invalid_upload"] {
            let update=try prepare(db,"UPDATE "+table+" SET target_binding=?1 WHERE root_id=?2 AND target_binding=?3;")
            defer { sqlite3_finalize(update) }
            try bind(new,1,update,db);try bind(root,2,update,db);try bind(old,3,update,db)
            guard sqlite3_step(update)==SQLITE_DONE else { throw fail(db) }
        }
        // Keep original delete provenance and exact restored-job links.
        // The metadata-only worker shortcut must not survive a remount.
        // Existing ordinary verification/publication can still complete
        // the restored job; a fresh matching audit may release the veto.
        let hold=try prepare(db,"INSERT OR IGNORE INTO selective_remount_hold(exception_id) SELECT id FROM selective_name_exception WHERE root_id=?;")
        defer { sqlite3_finalize(hold) }
        try bind(root,1,hold,db)
        guard sqlite3_step(hold)==SQLITE_DONE else { throw fail(db) }
        try invalidateCertificate(db,root:root)
    }

    private struct Entry {
        let id:Int64
        let original:String
        let current:String?
        let kind:String
    }
    private final class Writer {
        let db:OpaquePointer
        let root:String
        let source:String
        let target:String
        private let byIdentity:OpaquePointer
        private let byPath:OpaquePointer
        private let liveIdentity:OpaquePointer
        private let insert:OpaquePointer
        private let guardInsert:OpaquePointer
        private let detach:OpaquePointer
        private let stateUpdate:OpaquePointer

        init(_ db:OpaquePointer,root:String,source:String,target:String)throws {
            self.db=db;self.root=root;self.source=source;self.target=target
            var prepared:[OpaquePointer]=[]
            func stmt(_ sql:String)throws->OpaquePointer {
                let q=try SelectiveNameExceptionStore.prepare(db,sql)
                prepared.append(q);return q
            }
            do {
                byIdentity=try stmt("""
                    SELECT id,original_path,current_path,kind FROM selective_name_exception
                    WHERE root_id=?1 AND source_binding=?2 AND target_binding=?3 AND identity=?4;
                    """)
                byPath=try stmt("""
                    SELECT e.id,e.original_path,e.current_path,e.kind FROM selective_name_exception e
                    WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=?3
                      AND e.identity IS ?4
                      AND (e.original_path=?5 OR e.current_path=?5 OR EXISTS(
                        SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id
                         AND g.root_id=e.root_id AND g.path=?5));
                    """)
                liveIdentity=try stmt("""
                    SELECT relative_path,kind FROM file_inventory
                    WHERE root_id=?1 AND lineage_observed_identity=?2;
                    """)
                insert=try stmt("""
                    INSERT INTO selective_name_exception(root_id,source_binding,target_binding,identity,original_path,current_path,kind,state,observed_sequence)
                    VALUES(?1,?2,?3,?4,?5,?6,?7,?8,COALESCE((SELECT seq FROM sqlite_sequence WHERE name='change_queue'),0));
                    """)
                guardInsert=try stmt("INSERT OR IGNORE INTO selective_name_guard(exception_id,root_id,path,folded) VALUES(?,?,?,?);")
                detach=try stmt("""
                    INSERT OR IGNORE INTO selective_name_detached
                    SELECT ?1,relative_path,kind,file_size,modified_at,change_stamp,lineage_observed_identity
                      FROM file_inventory WHERE root_id=?2 AND
                        (relative_path=?3 OR (?4=1 AND relative_path>=?5 AND relative_path<?6));
                    """)
                stateUpdate=try stmt("UPDATE selective_name_exception SET current_path=?,state=? WHERE id=?;")
            } catch {
                for q in prepared { sqlite3_finalize(q) }
                throw error
            }
        }
        deinit {
            for q in [byIdentity,byPath,liveIdentity,insert,guardInsert,detach,stateUpdate] { sqlite3_finalize(q) }
        }
        private func reset(_ q:OpaquePointer) { sqlite3_reset(q);sqlite3_clear_bindings(q) }
        private func scope(_ q:OpaquePointer,_ identity:Data?)throws {
            try bind(root,1,q,db);try bind(source,2,q,db);try bind(target,3,q,db);try bind(identity,4,q,db)
        }
        private func entries(_ q:OpaquePointer)throws->[Entry] {
            var values:[Entry]=[]
            var rc=sqlite3_step(q)
            while rc==SQLITE_ROW {
                values.append(Entry(id:sqlite3_column_int64(q,0),original:try string(q,1),
                    current:sqlite3_column_type(q,2)==SQLITE_NULL ? nil : try string(q,2),kind:try string(q,3)))
                rc=sqlite3_step(q)
            }
            guard rc==SQLITE_DONE else { throw fail(db) }
            return values
        }
        func matches(_ identity:Data)throws->[Entry] {
            reset(byIdentity);defer { reset(byIdentity) }
            try scope(byIdentity,identity)
            return try entries(byIdentity)
        }
        func exactEntries(_ identity:Data?,path:String)throws->[Entry] {
            reset(byPath);defer { reset(byPath) }
            try scope(byPath,identity);try bind(path,5,byPath,db)
            return try entries(byPath)
        }
        func livePaths(_ identity:Data)throws->[(String,String)] {
            reset(liveIdentity);defer { reset(liveIdentity) }
            try bind(root,1,liveIdentity,db);try bind(identity,2,liveIdentity,db)
            var found:[(String,String)]=[]
            var rc=sqlite3_step(liveIdentity)
            while rc==SQLITE_ROW {
                found.append((try string(liveIdentity,0),try string(liveIdentity,1)))
                rc=sqlite3_step(liveIdentity)
            }
            guard rc==SQLITE_DONE else { throw fail(db) }
            return found
        }
        func protect(_ id:Int64,_ path:String)throws {
            reset(guardInsert);defer { reset(guardInsert) }
            guard sqlite3_bind_int64(guardInsert,1,id)==SQLITE_OK else { throw fail(db) }
            try bind(root,2,guardInsert,db);try bind(path,3,guardInsert,db);try bind(fold(path),4,guardInsert,db)
            guard sqlite3_step(guardInsert)==SQLITE_DONE else { throw fail(db) }
        }
        func update(_ entry:Entry,current:String?,state:String)throws {
            reset(stateUpdate);defer { reset(stateUpdate) }
            if let current { try bind(current,1,stateUpdate,db);try protect(entry.id,current) }
            else { guard sqlite3_bind_null(stateUpdate,1)==SQLITE_OK else { throw fail(db) } }
            try bind(state,2,stateUpdate,db)
            guard sqlite3_bind_int64(stateUpdate,3,entry.id)==SQLITE_OK,
                  sqlite3_step(stateUpdate)==SQLITE_DONE,sqlite3_changes(db)==1 else { throw fail(db) }
        }
        func create(path:String,identity:Data?,kind:String,current:String?,state:String,capture:Bool)throws->Entry {
            reset(insert);defer { reset(insert) }
            try scope(insert,identity);try bind(path,5,insert,db)
            if let current { try bind(current,6,insert,db) }
            else { guard sqlite3_bind_null(insert,6)==SQLITE_OK else { throw fail(db) } }
            try bind(kind,7,insert,db);try bind(state,8,insert,db)
            guard sqlite3_step(insert)==SQLITE_DONE else { throw fail(db) }
            let id=sqlite3_last_insert_rowid(db)
            try protect(id,path)
            if let current { try protect(id,current) }
            if capture {
                // Capture metadata only for the affected subtree, not a
                // separate archive-wide history of all its descendants.
                reset(detach);defer { reset(detach) }
                guard sqlite3_bind_int64(detach,1,id)==SQLITE_OK,
                      sqlite3_bind_int(detach,4,kind=="directory" ? 1:0)==SQLITE_OK else { throw fail(db) }
                try bind(root,2,detach,db);try bind(path,3,detach,db)
                try bind(path+"/",5,detach,db);try bind(path+"0",6,detach,db)
                guard sqlite3_step(detach)==SQLITE_DONE else { throw fail(db) }
                try captureRestoreProof(db,id:id,root:root,source:source,target:target)
            }
            return Entry(id:id,original:path,current:current,kind:kind)
        }
        func missing(path:String,identity:Data?,kind:String)throws->[Entry] {
            let exactMatches=try exactEntries(identity,path:path)
            if !exactMatches.isEmpty {
                // A late disappearance of ANY previously guarded spelling
                // cannot reset the newer observation or fork the identity.
                // Match exact path AND full identity in the same binding.
                for entry in exactMatches {
                    try protect(entry.id,path)
                    let disappearingCurrent=entry.current.map{exact($0,path)} == true
                    if exactMatches.count>1 {
                        try update(entry,current:disappearingCurrent ? nil:entry.current,state:"ambiguous")
                    } else if disappearingCurrent {
                        try update(entry,current:nil,state:"missing")
                    }
                }
                return exactMatches
            }
            return [try create(path:path,identity:identity,kind:kind,current:nil,state:"missing",capture:true)]
        }
        func observed(path:String,identity:Data?,kind:String,compatible:Bool,lookForMove:Bool)throws->Bool {
            if let identity,lookForMove {
                let entries=try matches(identity)
                if entries.count==1,let entry=entries.first {
                    try update(entry,current:path,state:compatible ? (exact(entry.original,path) ? "returned":"moved"):"incompatible")
                    return true
                }
                if entries.count>1 {
                    for entry in entries { try update(entry,current:path,state:"ambiguous") }
                    return true
                }
                let old=try livePaths(identity).filter{!exact($0.0,path)}
                if !old.isEmpty {
                    for (previous,previousKind) in old {
                        let entries=try missing(path:previous,identity:identity,kind:previousKind)
                        for entry in entries {
                            try update(entry,current:path,state:old.count>1 || entries.count>1 ? "ambiguous":(compatible ? "moved":"incompatible"))
                        }
                    }
                    return true
                }
            }
            if !compatible {
                let entries=try exactEntries(identity,path:path)
                if entries.isEmpty {
                    _=try create(path:path,identity:identity,kind:kind,current:path,state:"incompatible",capture:false)
                } else {
                    for entry in entries {
                        try update(entry,current:path,state:entries.count==1 ? "incompatible":"ambiguous")
                    }
                }
                return true
            }
            return false
        }
    }

    /// Called under the same BEGIN IMMEDIATE as inventory and queue writes,
    /// BEFORE any old row is overwritten/deleted or delete job is inserted.
    static func observe(_ db:OpaquePointer,root:String,source:String,
                        before:[String:TrackedItem],rows:[TrackedItem],pristine:Bool,
                        ignoreDSStore:Bool,existingSeen:[String:TrackedItem]?=nil,shouldContinue:()->Bool)throws {
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        let stamp=try prepare(db,"SELECT stamp FROM directory_bindings WHERE root_id=? AND role='target';")
        defer { sqlite3_finalize(stamp) }
        try bind(root,1,stamp,db)
        let rc=sqlite3_step(stamp)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        let target=rc==SQLITE_ROW ? try string(stamp,0):""
        let writer=try Writer(db,root:root,source:source,target:target)
        let seen=existingSeen ?? Dictionary(uniqueKeysWithValues:rows.map{($0.relativePath,$0)})
        // Only changed/new objects and disappearances participate. The
        // initial scan needs to check incompatible paths, not publish history.
        var missing:[TrackedItem]=[]
        var candidates:[(TrackedItem,Data?)]=[]
        var validation=WindowsPathSafety.ComponentValidationCache()
        for (path,old) in before {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            guard !FileExclusionPolicy.excludes(path,enabled:ignoreDSStore) else { continue }
            if seen[path]==nil { missing.append(old) }
        }
        for row in rows {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            // A truly pristine inventory has no previous identities to
            // resolve. Only incompatible names can create exceptions.
            if pristine && validation.validPath(row.relativePath) { continue }
            let old=before[row.relativePath]
            let identity=try row.sourceLineageIdentity.map{try SourceNameLineageStore.identityBytes($0)}
            if old == nil || old?.storedLineageIdentity != identity {
                candidates.append((row,identity))
                // Same-spelling replacement cannot inherit prior evidence.
                if let old,old.storedLineageIdentity != nil,old.storedLineageIdentity != identity {
                    missing.append(old)
                }
            }
        }
        var coveredMissing=Set<Data>()
        for old in missing.sorted(by:{$0.relativePath.utf8.count<$1.relativePath.utf8.count}) {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            if ancestors(old.relativePath).contains(where:{coveredMissing.contains(Data($0.utf8))}) { continue }
            _=try writer.missing(path:old.relativePath,identity:old.storedLineageIdentity,kind:old.kind)
            if old.kind=="directory" { coveredMissing.insert(Data(old.relativePath.utf8)) }
        }
        var coveredNew=Set<Data>()
        // Do not link an identity that appeared more than once in this scan.
        var counts:[Data:Int]=[:]
        for (_,identity) in candidates {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            if let identity { counts[identity,default:0]+=1 }
        }
        for (row,identity) in candidates.sorted(by:{$0.0.relativePath.utf8.count<$1.0.relativePath.utf8.count}) {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            if ancestors(row.relativePath).contains(where:{coveredNew.contains(Data($0.utf8))}) { continue }
            let compatible=validation.validPath(row.relativePath)
            let unique=identity.flatMap{counts[$0]==1 ? $0:nil}
            if try writer.observed(path:row.relativePath,identity:unique,kind:row.kind,
                compatible:compatible,lookForMove:!pristine && unique != nil),row.kind=="directory" {
                coveredNew.insert(Data(row.relativePath.utf8))
            }
        }
    }

    /// Local comparison of a restored subtree with the captured pre-rename
    /// inventory. NOT a publication proof: the destination may have been
    /// seeded manually or have pending writes. Do not retire a job/guard
    /// using this summary alone. No filesystem or remote read.
    struct RestorationSummary: Equatable, Sendable {
        let capturedFiles:Int
        let unchangedMetadata:Int
        let changedOrReplaced:Int
        let absent:Int
        let newFiles:Int
    }
    static func restorationSummary(_ db:OpaquePointer,root:String,originalPath:String)throws->RestorationSummary? {
        guard try installed(db) else { return nil }
        let q=try prepare(db,"""
            SELECT e.id,e.kind FROM selective_name_exception e
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.original_path
              AND f.lineage_observed_identity=e.identity AND f.kind=e.kind
            WHERE e.root_id=?1 AND e.original_path=?2 AND e.state='returned'
              AND e.current_path=e.original_path AND e.identity IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other
                WHERE other.root_id=e.root_id AND other.source_binding=e.source_binding
                  AND other.target_binding=e.target_binding AND other.identity=e.identity AND other.id<>e.id);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(originalPath,2,q,db)
        let rc=sqlite3_step(q)
        if rc==SQLITE_DONE { return nil }
        guard rc==SQLITE_ROW else { throw fail(db) }
        let id=sqlite3_column_int64(q,0),kind=try string(q,1)
        let next=sqlite3_step(q)
        if next==SQLITE_ROW { return nil }
        guard next==SQLITE_DONE else { throw fail(db) }
        // Read a single consistent SQLite snapshot. Callers must enclose
        // this method in their read/write transaction if used for decisions.
        let compare=try prepare(db,"""
            SELECT COUNT(*),
              COALESCE(SUM(CASE WHEN f.relative_path IS NOT NULL AND f.kind='file'
                AND d.identity IS NOT NULL AND f.lineage_observed_identity=d.identity
                AND d.change_stamp IS NOT NULL AND f.change_stamp=d.change_stamp
                AND f.file_size=d.file_size AND f.modified_at=d.modified_at THEN 1 ELSE 0 END),0),
              COALESCE(SUM(CASE WHEN f.relative_path IS NULL THEN 1 ELSE 0 END),0)
            FROM selective_name_detached d LEFT JOIN file_inventory f
              ON f.root_id=?2 AND f.relative_path=d.relative_path
            WHERE d.exception_id=?1 AND d.kind='file';
            """)
        defer { sqlite3_finalize(compare) }
        guard sqlite3_bind_int64(compare,1,id)==SQLITE_OK else { throw fail(db) }
        try bind(root,2,compare,db)
        guard sqlite3_step(compare)==SQLITE_ROW else { throw fail(db) }
        let captured=Int(sqlite3_column_int64(compare,0))
        let unchanged=Int(sqlite3_column_int64(compare,1))
        let absent=Int(sqlite3_column_int64(compare,2))
        guard sqlite3_step(compare)==SQLITE_DONE else { throw fail(db) }
        let additions=try prepare(db,"""
            SELECT COUNT(*) FROM file_inventory f
            WHERE f.root_id=?2 AND f.kind='file'
              AND (f.relative_path=?3 OR (?4=1 AND f.relative_path>=?5 AND f.relative_path<?6))
              AND NOT EXISTS(SELECT 1 FROM selective_name_detached d
                WHERE d.exception_id=?1 AND d.relative_path=f.relative_path AND d.kind='file');
            """)
        defer { sqlite3_finalize(additions) }
        guard sqlite3_bind_int64(additions,1,id)==SQLITE_OK,
              sqlite3_bind_int(additions,4,kind=="directory" ? 1:0)==SQLITE_OK else { throw fail(db) }
        try bind(root,2,additions,db);try bind(originalPath,3,additions,db)
        try bind(originalPath+"/",5,additions,db);try bind(originalPath+"0",6,additions,db)
        guard sqlite3_step(additions)==SQLITE_ROW else { throw fail(db) }
        let newFiles=Int(sqlite3_column_int64(additions,0))
        guard sqlite3_step(additions)==SQLITE_DONE else { throw fail(db) }
        return RestorationSummary(capturedFiles:captured,unchangedMetadata:unchanged,
            changedOrReplaced:captured-unchanged-absent,absent:absent,newFiles:newFiles)
    }

    /// Release only a simple, compatible disappearance after the existing
    /// complete local mirror scan and its durable sequence/event checkpoint.
    /// No alias, replacement, independent descendant move, unknown identity
    /// or unresolved publication can count as proof of absence.
    static func resolveSimpleDisappearances(_ db:OpaquePointer,root:String,rows:[TrackedItem],
                                           verifiedTarget:String?=nil,onlyOriginalPaths:Set<String>?=nil,shouldContinue:()->Bool)throws {
        guard try installed(db) else { return }
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        try installRestorationProof(db)
        let q=try prepare(db,"""
            SELECT e.id,e.original_path FROM selective_name_exception e
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            LEFT JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target'
            WHERE e.root_id=?1 AND (t.stamp=e.target_binding OR (e.target_binding='' AND ?2<>'' AND (t.stamp IS NULL OR t.stamp=?2)))
              AND e.state='missing' AND e.current_path IS NULL AND e.identity IS NOT NULL
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=e.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path
                AND NOT EXISTS(SELECT 1 FROM selective_retired_invalid r WHERE r.exception_id=e.id AND r.path=g.path AND r.identity=e.identity))
              AND EXISTS(SELECT 1 FROM selective_name_detached d WHERE d.exception_id=e.id AND d.relative_path=e.original_path AND d.identity=e.identity)
              AND NOT EXISTS(SELECT 1 FROM selective_name_detached d WHERE d.exception_id=e.id AND d.identity IS NULL)
              AND NOT EXISTS(SELECT 1 FROM file_inventory f WHERE f.root_id=e.root_id
                  AND (f.relative_path=e.original_path OR instr(f.relative_path,e.original_path||'/')=1))
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other WHERE other.id<>e.id AND other.root_id=e.root_id AND other.identity=e.identity)
              AND NOT EXISTS(SELECT 1 FROM publication_intents p WHERE p.root_id=e.root_id)
              AND NOT EXISTS(SELECT 1 FROM transfer_recovery r WHERE r.root_id=e.root_id)
              AND NOT EXISTS(SELECT 1 FROM upload_retry r WHERE r.root_id=e.root_id)
              AND NOT EXISTS(SELECT 1 FROM retired_publication_evidence r JOIN change_queue c ON c.id=r.job_id WHERE c.root_id=e.root_id)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0 AND c.kind='upsert'
                  AND (c.relative_path=e.original_path OR instr(c.relative_path,e.original_path||'/')=1 OR instr(e.original_path,c.relative_path||'/')=1));
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(verifiedTarget ?? "",2,q,db)
        var candidates:[(Int64,String)]=[]
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            let path=try string(q,1)
            if WindowsPathSafety.validRelativePath(path),onlyOriginalPaths?.contains(path) != false {
                candidates.append((sqlite3_column_int64(q,0),path))
            }
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        guard !candidates.isEmpty else { return }
        // Only a complete, unambiguous scan can exclude an identity. Compare
        // device+inode even for hard links and reused inodes; conservative.
        var live=Set<Data>()
        var livePaths=Set<String>()
        for row in rows {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            guard row.kind != "symlink",let f=row.verificationFingerprint else { return }
            var key=Data(capacity:16)
            for value in [f.device,f.inode] {
                var word=value.bigEndian
                withUnsafeBytes(of:&word){key.append(contentsOf:$0)}
            }
            live.insert(key)
            livePaths.insert(fold(row.relativePath))
        }
        let detached=try prepare(db,"SELECT identity FROM selective_name_detached WHERE exception_id=?;")
        defer { sqlite3_finalize(detached) }
        let guards=try prepare(db,"SELECT path FROM selective_name_guard WHERE exception_id=?;")
        defer { sqlite3_finalize(guards) }
        let quarantine=try prepare(db,"INSERT OR IGNORE INTO selective_smb_quarantine(root_id,path,folded) VALUES(?,?,?);")
        defer { sqlite3_finalize(quarantine) }
        for (id,path) in candidates {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            let folded=fold(path)
            // A live spelling/descendant alias means the disappearance is
            // not unambiguous, even if its inode differs.
            if livePaths.contains(where:{$0==folded || $0.hasPrefix(folded+"/")}) { continue }
            sqlite3_reset(detached);sqlite3_clear_bindings(detached)
            guard sqlite3_bind_int64(detached,1,id)==SQLITE_OK else { throw fail(db) }
            var absent=true, count=0
            var step=sqlite3_step(detached)
            while step==SQLITE_ROW {
                guard shouldContinue() else { throw SeedVerificationError.cancelled }
                guard sqlite3_column_bytes(detached,0)==33,let p=sqlite3_column_blob(detached,0) else { throw SourceNameLineageStore.Failure.invalid }
                count+=1
                if live.contains(Data(bytes:p,count:16)) { absent=false }
                step=sqlite3_step(detached)
            }
            guard step==SQLITE_DONE else { throw fail(db) }
            guard absent,count>0 else { continue }
            sqlite3_reset(guards);sqlite3_clear_bindings(guards)
            guard sqlite3_bind_int64(guards,1,id)==SQLITE_OK else { throw fail(db) }
            var literals:[String]=[],allAbsent=true
            step=sqlite3_step(guards)
            while step==SQLITE_ROW {
                guard shouldContinue() else { throw SeedVerificationError.cancelled }
                let spelling=try string(guards,0)
                if !exact(spelling,path) {
                    let alias=fold(spelling)
                    // The SQL receipt proves only the exact old job was
                    // never published. Retain the literal veto separately.
                    if WindowsPathSafety.validRelativePath(spelling) ||
                       livePaths.contains(where:{$0==alias || $0.hasPrefix(alias+"/")}) { allAbsent=false }
                    else { literals.append(spelling) }
                }
                step=sqlite3_step(guards)
            }
            guard step==SQLITE_DONE else { throw fail(db) }
            guard allAbsent else { continue }
            for literal in literals {
                sqlite3_reset(quarantine);sqlite3_clear_bindings(quarantine)
                try bind(root,1,quarantine,db);try bind(literal,2,quarantine,db);try bind(fold(literal),3,quarantine,db)
                guard sqlite3_step(quarantine)==SQLITE_DONE else { throw fail(db) }
            }
            // Remove ONLY this exception's veto. Normal mirror rules,
            // copy-first, current job validation and other guards still apply.
            for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                let column=table=="selective_name_exception" ? "id":"exception_id"
                let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                defer { sqlite3_finalize(remove) }
                guard sqlite3_bind_int64(remove,1,id)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else { throw fail(db) }
            }
        }
    }



    /// A vanished directory identity may have been replaced at exactly the
    /// same compatible path. Reuse the complete *existing* mirror source
    /// scan, not a new scan. Release only if every captured device/inode
    /// is absent, the replacement's whole live scope was freshly published,
    /// and any outstanding deletes are exact captured, absent old members.
    /// No DELETE completion or filesystem mutation here.
    static func resolveRecreatedDirectories(_ db:OpaquePointer,root:String,rows:[TrackedItem],
        verifiedTarget:String,throughID:Int64,shouldContinue:()->Bool)throws {
        guard try installed(db),try restorationInstalled(db),sqlite3_get_autocommit(db)==0,
              try !rootUncertain(db,root:root) else {return}
        let q=try prepare(db,"""
            SELECT e.id,e.original_path,e.observed_sequence FROM selective_name_exception e
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.original_path
              AND f.kind='directory' AND f.lineage_observed_identity IS NOT NULL
              AND substr(f.lineage_observed_identity,1,16)<>substr(e.identity,1,16)
            WHERE e.root_id=?1 AND t.stamp=?2 AND e.kind='directory'
              AND e.state='missing' AND e.current_path IS NULL AND e.identity IS NOT NULL
              AND e.observed_sequence IS NOT NULL AND e.observed_sequence<?3
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=e.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other WHERE other.root_id=e.root_id AND other.id<>e.id AND other.identity=e.identity)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.completed=0 AND c.kind='upsert')
              AND EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0 AND c.kind='delete'
                AND instr(c.relative_path,e.original_path||'/')=1)
            ORDER BY e.id;
            """)
        defer {sqlite3_finalize(q)}
        try bind(root,1,q,db);try bind(verifiedTarget,2,q,db)
        guard sqlite3_bind_int64(q,3,throughID)==SQLITE_OK else {throw fail(db)}
        var candidates:[(Int64,String,Int64)]=[]
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            let path=try string(q,1)
            if WindowsPathSafety.validRelativePath(path) {candidates.append((sqlite3_column_int64(q,0),path,sqlite3_column_int64(q,2)))}
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else {throw fail(db)}
        guard !candidates.isEmpty else {return}
        // Same complete scan already required by mirror for disappearances.
        // Any unreadable identity or alias remains a conservative veto.
        var live=Set<Data>(),exactRows:[Data:TrackedItem]=[:],foldCounts:[String:Int]=[:]
        func inode(_ row:TrackedItem)->Data? {
            guard let f=row.verificationFingerprint else {return nil}
            var key=Data(capacity:16)
            for value in [f.device,f.inode] {
                var word=value.bigEndian
                withUnsafeBytes(of:&word){key.append(contentsOf:$0)}
            }
            return key
        }
        for row in rows {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            guard row.kind != "symlink",let key=inode(row),
                  exactRows.updateValue(row,forKey:Data(row.relativePath.utf8))==nil else {return}
            live.insert(key);foldCounts[fold(row.relativePath),default:0]+=1
        }
        let overlap=try prepare(db,"""
            SELECT 1 FROM selective_name_guard g WHERE g.root_id=?1 AND g.exception_id<>?2
              AND (g.folded=?3 OR instr(g.folded,?3||'/')=1 OR instr(?3,g.folded||'/')=1) LIMIT 1;
            """)
        defer {sqlite3_finalize(overlap)}
        let detached=try prepare(db,"""
            SELECT d.relative_path,d.kind,d.identity,
              EXISTS(SELECT 1 FROM watched_roots w JOIN file_inventory f ON f.root_id=w.root_id
                AND f.lineage_observed_identity=d.identity WHERE w.root_id<>?2)
            FROM selective_name_detached d WHERE d.exception_id=?1;
            """)
        defer {sqlite3_finalize(detached)}
        let current=try prepare(db,"""
            SELECT f.kind,f.file_size,f.modified_at,f.change_stamp,substr(f.lineage_observed_identity,1,16)
            FROM file_inventory f WHERE f.root_id=?1 AND f.relative_path=?2
              AND EXISTS(SELECT 1 FROM change_queue c JOIN queue_completion_ledger l ON l.job_id=c.id
                WHERE c.root_id=f.root_id AND c.relative_path=f.relative_path
                  AND c.id>?3 AND c.id<=?4 AND c.kind='upsert' AND c.completed=1 AND c.origin='source_monitor'
                  AND NOT EXISTS(SELECT 1 FROM change_queue newer WHERE newer.root_id=c.root_id
                    AND newer.relative_path=c.relative_path AND newer.id>c.id));
            """)
        defer {sqlite3_finalize(current)}
        let pending=try prepare(db,"""
            SELECT c.id,c.relative_path,c.kind,c.origin,
              EXISTS(SELECT 1 FROM mirror_attempts m WHERE m.job_id=c.id),
              EXISTS(SELECT 1 FROM retired_delete_evidence r WHERE r.job_id=c.id)
            FROM change_queue c WHERE c.root_id=?1 AND c.completed=0
              AND (c.relative_path=?2 OR instr(c.relative_path,?2||'/')=1 OR instr(?2,c.relative_path||'/')=1);
            """)
        defer {sqlite3_finalize(pending)}
        for (id,path,floor) in candidates {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            let key=Data(path.utf8),prefix=key+Data([47]),folded=fold(path)
            guard let replacement=exactRows[key],replacement.kind=="directory",foldCounts[folded]==1 else {continue}
            sqlite3_reset(overlap);sqlite3_clear_bindings(overlap)
            try bind(root,1,overlap,db);try bind(folded,3,overlap,db)
            guard sqlite3_bind_int64(overlap,2,id)==SQLITE_OK else {throw fail(db)}
            let orc=sqlite3_step(overlap)
            guard orc==SQLITE_ROW || orc==SQLITE_DONE else {throw fail(db)}
            guard orc==SQLITE_DONE else {continue}
            sqlite3_reset(detached);sqlite3_clear_bindings(detached)
            guard sqlite3_bind_int64(detached,1,id)==SQLITE_OK else {throw fail(db)}
            try bind(root,2,detached,db)
            var captured=Set<Data>(),safe=true,rootSeen=false
            var step=sqlite3_step(detached)
            while step==SQLITE_ROW {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                let old=try string(detached,0),oldKey=Data(old.utf8)
                if oldKey==key {rootSeen=true}
                if !(oldKey==key || oldKey.starts(with:prefix)) ||
                    !WindowsPathSafety.validRelativePath(old) ||
                    sqlite3_column_bytes(detached,2) != 33 || sqlite3_column_int(detached,3) != 0 {
                    safe=false
                } else if let pointer=sqlite3_column_blob(detached,2) {
                    if live.contains(Data(bytes:pointer,count:16)) {safe=false}
                    captured.insert(oldKey)
                } else {safe=false}
                step=sqlite3_step(detached)
            }
            guard step==SQLITE_DONE else {throw fail(db)}
            guard safe,rootSeen,!captured.isEmpty else {continue}
            // Verify every current object below the reused name, including
            // the replacement directory itself, against current inventory
            // and its own fresh publication ledger, not the old identity.
            for (p,row) in exactRows where p==key || p.starts(with:prefix) {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                guard WindowsPathSafety.validRelativePath(row.relativePath),
                      foldCounts[fold(row.relativePath)]==1,let identityPrefix=inode(row) else {safe=false;break}
                sqlite3_reset(current);sqlite3_clear_bindings(current)
                try bind(root,1,current,db);try bind(row.relativePath,2,current,db)
                guard sqlite3_bind_int64(current,3,floor)==SQLITE_OK,sqlite3_bind_int64(current,4,throughID)==SQLITE_OK else {throw fail(db)}
                let found=sqlite3_step(current)
                guard found==SQLITE_ROW || found==SQLITE_DONE else {throw fail(db)}
                guard found==SQLITE_ROW,try string(current,0)==row.kind,
                      sqlite3_column_bytes(current,4)==16,let p=sqlite3_column_blob(current,4),
                      Data(bytes:p,count:16)==identityPrefix else {safe=false;break}
                if row.kind != "directory" {
                    guard row.kind=="file",sqlite3_column_int64(current,1)==row.size,
                          abs(sqlite3_column_double(current,2)-row.modifiedAt)<0.002,
                          row.changeStamp != nil,sqlite3_column_type(current,3) != SQLITE_NULL,
                          try string(current,3)==row.changeStamp else {safe=false;break}
                }
            }
            sqlite3_reset(current)
            guard safe else {continue}
            sqlite3_reset(pending);sqlite3_clear_bindings(pending)
            try bind(root,1,pending,db);try bind(path,2,pending,db)
            var count=0
            step=sqlite3_step(pending)
            while step==SQLITE_ROW {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                let job=sqlite3_column_int64(pending,0),old=try string(pending,1),p=Data(old.utf8)
                let kind=try string(pending,2),origin=try string(pending,3)
                if job<=floor || job>throughID || kind != "delete" ||
                   origin != "source_monitor" || p==key || !captured.contains(p) ||
                   exactRows[p] != nil || foldCounts[fold(old)] != nil ||
                   sqlite3_column_int(pending,4) != 0 || sqlite3_column_int(pending,5) != 0 {safe=false}
                count+=1
                step=sqlite3_step(pending)
            }
            guard step==SQLITE_DONE else {throw fail(db)}
            guard safe,count>0,shouldContinue() else {continue}
            // Only remove this exact obsolete exception. The mirror worker
            // still checks authorization, current absence, alias and target
            // object immediately before every actual deletion.
            for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                let column=table=="selective_name_exception" ? "id":"exception_id"
                let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                defer {sqlite3_finalize(remove)}
                guard sqlite3_bind_int64(remove,1,id)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else {throw fail(db)}
            }
        }
    }


    /// A compatible directory returned from an invalid excursion, but a
    /// captured file was genuinely removed during the excursion. Resolve
    /// only this group of literal receipts after the existing mirror scan
    /// and exact targeted destination comparison. Never acknowledge a
    /// DELETE or perform a filesystem mutation here.
    static func resolveReturnedMembership(_ db:OpaquePointer,root:String,sourceRows:[TrackedItem],
        targetRows:[String:[TrackedItem]],verifiedTarget:String,throughID:Int64,
        shouldContinue:()->Bool)throws {
        guard try installed(db),try restorationInstalled(db),sqlite3_get_autocommit(db)==0,
              !targetRows.isEmpty,try !rootUncertain(db,root:root) else {return}
        let candidates=try prepare(db,"""
            SELECT e.id,e.original_path,g.path,e.observed_sequence
            FROM selective_name_exception e
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.original_path
                AND f.kind='directory' AND f.lineage_observed_identity=e.identity
            JOIN selective_name_guard g ON g.exception_id=e.id AND g.path<>e.original_path
            JOIN selective_retired_invalid r ON r.exception_id=e.id AND r.path=g.path AND r.identity=e.identity
            JOIN selective_smb_quarantine h ON h.root_id=e.root_id AND h.path=g.path
            WHERE e.root_id=?1 AND t.stamp=?2 AND e.kind='directory'
              AND e.state='returned' AND e.current_path=e.original_path
              AND e.observed_sequence IS NOT NULL AND e.observed_sequence<?3
              AND EXISTS(SELECT 1 FROM selective_name_guard x WHERE x.exception_id=e.id AND x.path=e.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard x WHERE x.exception_id=e.id
                 AND x.path<>e.original_path AND x.path<>g.path)
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold x WHERE x.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception x WHERE x.root_id=e.root_id AND x.id<>e.id AND x.identity=e.identity)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.completed=0 AND c.kind='upsert')
              AND EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0 AND c.kind='delete'
                 AND instr(c.relative_path,e.original_path||'/')=1)
            ORDER BY e.id LIMIT 32;
            """)
        defer {sqlite3_finalize(candidates)}
        try bind(root,1,candidates,db);try bind(verifiedTarget,2,candidates,db)
        guard sqlite3_bind_int64(candidates,3,throughID)==SQLITE_OK else {throw fail(db)}
        var entries:[(Int64,String,String,Int64)]=[]
        var rc=sqlite3_step(candidates)
        while rc==SQLITE_ROW {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            let path=try string(candidates,1),literal=try string(candidates,2)
            if WindowsPathSafety.validRelativePath(path),!WindowsPathSafety.validRelativePath(literal),
               exact((path as NSString).deletingLastPathComponent,(literal as NSString).deletingLastPathComponent),
               NameRectification.proposedName((literal as NSString).lastPathComponent).map({exact($0,(path as NSString).lastPathComponent)})==true,
               targetRows[path] != nil {
                entries.append((sqlite3_column_int64(candidates,0),path,literal,sqlite3_column_int64(candidates,3)))
            }
            rc=sqlite3_step(candidates)
        }
        guard rc==SQLITE_DONE else {throw fail(db)}
        guard !entries.isEmpty else {return}
        var live:[Data:TrackedItem]=[:],foldCounts:[String:Int]=[:],inodeCounts:[Data:Int]=[:]
        func inode(_ row:TrackedItem)->Data? {
            guard let f=row.verificationFingerprint else {return nil}
            var key=Data(capacity:16)
            for value in [f.device,f.inode] {
                var word=value.bigEndian
                withUnsafeBytes(of:&word){key.append(contentsOf:$0)}
            }
            return key
        }
        for row in sourceRows {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            guard row.kind != "symlink",let key=inode(row),
                  live.updateValue(row,forKey:Data(row.relativePath.utf8))==nil else {return}
            inodeCounts[key,default:0]+=1
            foldCounts[fold(row.relativePath),default:0]+=1
        }
        let current=try prepare(db,"""
            SELECT 1 FROM file_inventory f
            WHERE f.root_id=?1 AND f.relative_path=?2 AND f.lineage_observed_identity=?3 AND f.kind=?4
              AND (f.kind='directory' OR (f.file_size=?5 AND f.modified_at=?6 AND f.change_stamp=?7))
              AND EXISTS(SELECT 1 FROM change_queue c JOIN queue_completion_ledger l ON l.job_id=c.id
                 WHERE c.root_id=f.root_id AND c.relative_path=f.relative_path
                   AND c.id>?8 AND c.id<=?9 AND c.kind='upsert' AND c.completed=1 AND c.origin='source_monitor'
                   AND NOT EXISTS(SELECT 1 FROM change_queue newer WHERE newer.root_id=c.root_id
                      AND newer.relative_path=c.relative_path AND newer.id>c.id));
            """)
        defer {sqlite3_finalize(current)}
        func freshlyPublished(_ row:TrackedItem,_ floor:Int64)throws->Bool {
            guard let identity=row.sourceLineageIdentity else {return false}
            sqlite3_reset(current);sqlite3_clear_bindings(current)
            defer {sqlite3_reset(current)}
            try bind(root,1,current,db);try bind(row.relativePath,2,current,db)
            try bind(try SourceNameLineageStore.identityBytes(identity),3,current,db)
            try bind(row.kind,4,current,db)
            guard sqlite3_bind_int64(current,5,row.size)==SQLITE_OK,sqlite3_bind_double(current,6,row.modifiedAt)==SQLITE_OK,
                  sqlite3_bind_int64(current,8,floor)==SQLITE_OK,sqlite3_bind_int64(current,9,throughID)==SQLITE_OK else {throw fail(db)}
            try bind(row.changeStamp ?? "",7,current,db)
            let rc=sqlite3_step(current)
            guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
            return rc==SQLITE_ROW
        }
        let captured=try prepare(db,"SELECT relative_path,kind,identity FROM selective_name_detached WHERE exception_id=?;")
        defer {sqlite3_finalize(captured)}
        // Search the existing indexed identity ranges of other roots,
        // including changed birth timestamps, without reading those trees.
        let peer=try prepare(db,"""
            SELECT 1 FROM watched_roots w JOIN file_inventory f ON f.root_id=w.root_id
            WHERE w.root_id<>?1 AND f.lineage_observed_identity>=?2 AND f.lineage_observed_identity<=?3 LIMIT 1;
            """)
        defer {sqlite3_finalize(peer)}
        func absentEverywhere(_ identity:Data)throws->Bool {
            let prefix=Data(identity.prefix(16))
            guard inodeCounts[prefix]==nil else {return false}
            sqlite3_reset(peer);sqlite3_clear_bindings(peer)
            defer {sqlite3_reset(peer)}
            try bind(root,1,peer,db)
            try bind(prefix+Data(repeating:0,count:17),2,peer,db)
            try bind(prefix+Data(repeating:255,count:17),3,peer,db)
            let rc=sqlite3_step(peer)
            guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
            return rc==SQLITE_DONE
        }
        let pending=try prepare(db,"""
            SELECT c.id,c.relative_path,c.kind,c.origin,
              EXISTS(SELECT 1 FROM mirror_attempts m WHERE m.job_id=c.id),
              EXISTS(SELECT 1 FROM retired_delete_evidence r WHERE r.job_id=c.id),
              EXISTS(SELECT 1 FROM change_queue newer WHERE newer.root_id=c.root_id
                AND newer.relative_path=c.relative_path AND newer.id>c.id)
            FROM change_queue c WHERE c.root_id=?1 AND c.completed=0
              AND (c.relative_path=?2 OR instr(c.relative_path,?2||'/')=1 OR instr(?2,c.relative_path||'/')=1
                   OR c.relative_path=?3 OR instr(c.relative_path,?3||'/')=1);
            """)
        defer {sqlite3_finalize(pending)}
        let overlaps=try prepare(db,"""
            SELECT DISTINCT exception_id FROM selective_name_guard WHERE root_id=?1 AND exception_id<>?2
              AND (folded=?3 OR instr(folded,?3||'/')=1 OR instr(?3,folded||'/')=1
                OR folded=?4 OR instr(folded,?4||'/')=1 OR instr(?4,folded||'/')=1);
            """)
        defer {sqlite3_finalize(overlaps)}
        let child=try prepare(db,"""
            SELECT e.original_path,e.identity,e.observed_sequence,e.state
            FROM selective_name_exception e JOIN selective_name_exception p ON p.id=?1
            JOIN selective_retired_invalid r ON r.exception_id=e.id AND r.path=e.original_path AND r.identity=e.identity
            JOIN selective_smb_quarantine h ON h.root_id=e.root_id AND h.path=e.original_path
            WHERE e.id=?2 AND e.root_id=p.root_id AND e.source_binding=p.source_binding AND e.target_binding=p.target_binding
              AND e.kind='file' AND e.observed_sequence>=p.observed_sequence AND e.observed_sequence<?3
              AND ((e.state='missing' AND e.current_path IS NULL) OR
                   (e.state='incompatible' AND e.current_path=e.original_path))
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=e.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM selective_name_detached d WHERE d.exception_id=e.id
                 AND (d.relative_path<>e.original_path OR d.kind<>'file' OR d.identity IS NOT e.identity))
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception x WHERE x.id<>e.id AND x.root_id=e.root_id AND x.identity=e.identity);
            """)
        defer {sqlite3_finalize(child)}
        for (id,path,literal,floor) in entries {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            let key=Data(path.utf8),prefix=key+Data([47]),oldKey=Data(literal.utf8),oldPrefix=oldKey+Data([47])
            guard live[key]?.kind=="directory",foldCounts[fold(path)]==1,live[oldKey]==nil,
                  !live.keys.contains(where:{$0.starts(with:oldPrefix)}),let remoteRows=targetRows[path] else {continue}
            var remote:[Data:TrackedItem]=[:],remoteFolds=Set<String>(),safe=true
            for row in remoteRows {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                let p=Data(row.relativePath.utf8)
                guard p==key || p.starts(with:prefix),WindowsPathSafety.validRelativePath(row.relativePath),
                      remote.updateValue(row,forKey:p)==nil,remoteFolds.insert(fold(row.relativePath)).inserted else {safe=false;break}
            }
            guard safe else {continue}
            var removed:[Data:Data]=[:],rootSeen=false
            sqlite3_reset(captured);sqlite3_clear_bindings(captured)
            guard sqlite3_bind_int64(captured,1,id)==SQLITE_OK else {throw fail(db)}
            var step=sqlite3_step(captured)
            while step==SQLITE_ROW {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                let old=try string(captured,0),kind=try string(captured,1),p=Data(old.utf8)
                guard (p==key || p.starts(with:prefix)),WindowsPathSafety.validRelativePath(old),
                      sqlite3_column_bytes(captured,2)==33,let pointer=sqlite3_column_blob(captured,2) else {safe=false;break}
                let identity=Data(bytes:pointer,count:33)
                if p==key {rootSeen=true}
                if let row=live[p] {
                    guard row.kind==kind,let actual=row.sourceLineageIdentity,
                          try SourceNameLineageStore.identityBytes(actual)==identity else {safe=false;break}
                } else {
                    guard p != key,kind=="file",foldCounts[fold(old)]==nil,
                          try absentEverywhere(identity) else {safe=false;break}
                    removed[p]=identity
                }
                step=sqlite3_step(captured)
            }
            sqlite3_reset(captured)
            guard safe,step==SQLITE_DONE,rootSeen,!removed.isEmpty else {continue}
            // All live members (including additions) must have a fresh
            // completed upload and the same exact current destination.
            for (p,row) in live where p==key || p.starts(with:prefix) {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                guard WindowsPathSafety.validRelativePath(row.relativePath),foldCounts[fold(row.relativePath)]==1,
                      let dst=remote[p],row.kind==dst.kind,
                      (row.kind=="directory" || (row.kind=="file" && row.size==dst.size && abs(row.modifiedAt-dst.modifiedAt)<=2)),
                      try freshlyPublished(row,floor) else {safe=false;break}
            }
            guard safe,remote.keys.allSatisfy({live[$0] != nil || (removed[$0] != nil && remote[$0]?.kind=="file")}) else {continue}
            // Every absent captured file must have exactly one current
            // ordinary source-monitor DELETE. Nothing is acknowledged.
            sqlite3_reset(pending);sqlite3_clear_bindings(pending)
            try bind(root,1,pending,db);try bind(path,2,pending,db);try bind(literal,3,pending,db)
            var seen=Set<Data>()
            step=sqlite3_step(pending)
            while step==SQLITE_ROW {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                let job=sqlite3_column_int64(pending,0),p=Data(try string(pending,1).utf8)
                let kind=try string(pending,2),origin=try string(pending,3)
                guard job>floor,job<=throughID,kind=="delete",origin=="source_monitor",removed[p] != nil,
                      seen.insert(p).inserted,(4...6).allSatisfy({sqlite3_column_int(pending,Int32($0))==0}) else {safe=false;break}
                step=sqlite3_step(pending)
            }
            sqlite3_reset(pending)
            guard safe,step==SQLITE_DONE,seen==Set(removed.keys) else {continue}
            // Every overlapping child owner must be an exact retired
            // literal file from this excursion, not an independent move.
            sqlite3_reset(overlaps);sqlite3_clear_bindings(overlaps)
            try bind(root,1,overlaps,db);try bind(fold(path),3,overlaps,db);try bind(fold(literal),4,overlaps,db)
            guard sqlite3_bind_int64(overlaps,2,id)==SQLITE_OK else {throw fail(db)}
            var owners=Set<Int64>()
            step=sqlite3_step(overlaps)
            while step==SQLITE_ROW {
                owners.insert(sqlite3_column_int64(overlaps,0));step=sqlite3_step(overlaps)
            }
            sqlite3_reset(overlaps)
            guard step==SQLITE_DONE,owners.count<=32 else {continue}
            for owner in owners {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                sqlite3_reset(child);sqlite3_clear_bindings(child)
                guard sqlite3_bind_int64(child,1,id)==SQLITE_OK,sqlite3_bind_int64(child,2,owner)==SQLITE_OK,
                      sqlite3_bind_int64(child,3,throughID)==SQLITE_OK else {throw fail(db)}
                let rc=sqlite3_step(child)
                guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
                guard rc==SQLITE_ROW,sqlite3_column_bytes(child,1)==33,let pointer=sqlite3_column_blob(child,1) else {safe=false;break}
                let old=try string(child,0),p=Data(old.utf8),identity=Data(bytes:pointer,count:33)
                let childFloor=sqlite3_column_int64(child,2),state=try string(child,3)
                guard p.starts(with:oldPrefix),!WindowsPathSafety.validRelativePath(old),live[p]==nil,
                      let fixed=String(data:key+Data(p.dropFirst(oldKey.count)),encoding:.utf8),
                      WindowsPathSafety.validRelativePath(fixed) else {safe=false;break}
                let fixedKey=Data(fixed.utf8)
                if let row=live[fixedKey] {
                    guard state=="incompatible",row.kind=="file",let actual=row.sourceLineageIdentity,
                          try SourceNameLineageStore.identityBytes(actual)==identity,
                          inodeCounts[Data(identity.prefix(16))]==1,try freshlyPublished(row,childFloor) else {safe=false;break}
                } else {
                    guard state=="missing",removed[fixedKey]==identity else {safe=false;break}
                }
                guard sqlite3_step(child)==SQLITE_DONE else {throw fail(db)}
            }
            sqlite3_reset(child)
            guard safe,shouldContinue() else {continue}
            // Receipts and quarantine were checked for EVERY invalid
            // spelling. Keep the durable literal veto. Release only this
            // group; normal mirror still verifies each actual deletion.
            for owner in owners.union([id]).sorted() {
                for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                    let column=table=="selective_name_exception" ? "id":"exception_id"
                    let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                    defer {sqlite3_finalize(remove)}
                    guard sqlite3_bind_int64(remove,1,owner)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else {throw fail(db)}
                }
            }
        }
    }

    // Compatible moves use the existing copy-first mirror cycle.
    // An intermediate spelling requires an exact retired-invalid receipt;
    // remount, ambiguous alias, missing identity and old records remain held.
    // The returned paths are only candidates for read-only targeted metadata.
    static func ordinaryMoveTargets(_ db:OpaquePointer,root:String)throws->[String] {
        guard try installed(db) else { return [] }
        let columns=try prepare(db,"PRAGMA table_info(selective_name_exception);")
        defer { sqlite3_finalize(columns) }
        var found=false, rc=sqlite3_step(columns)
        while rc==SQLITE_ROW {
            if try string(columns,1)=="observed_sequence" { found=true }
            rc=sqlite3_step(columns)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        guard found else { return [] }
        let q=try prepare(db,"""
            SELECT DISTINCT e.current_path FROM selective_name_exception e
            WHERE e.root_id=?1 AND e.current_path IS NOT NULL AND e.observed_sequence IS NOT NULL
              AND (e.state='moved' OR (e.state='returned' AND e.kind='directory' AND e.current_path=e.original_path
                 AND EXISTS(SELECT 1 FROM selective_name_guard g JOIN selective_retired_invalid r
                    ON r.exception_id=g.exception_id AND r.path=g.path AND r.identity=e.identity
                    WHERE g.exception_id=e.id AND g.path<>e.original_path)
                 AND EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0
                    AND c.kind='delete' AND instr(c.relative_path,e.original_path||'/')=1)))
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path AND g.path<>e.current_path
                AND NOT EXISTS(SELECT 1 FROM selective_retired_invalid r WHERE r.exception_id=e.id AND r.path=g.path AND r.identity=e.identity))
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db)
        var paths:[String]=[]
        rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            let path=try string(q,0)
            if WindowsPathSafety.validRelativePath(path) { paths.append(path) }
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        return paths
    }

    // APFS may change birth time when an application sets an earlier mtime.
    // The device/inode prefix is a discovery hint only, not lineage proof.
    // Restrict discovery to a single compatible file disappearance with
    // no recorded alternate spelling, no remount and a known queue floor.
    static func birthChangeHints(_ db:OpaquePointer,root:String)throws->[Data] {
        guard try installed(db) else { return [] }
        let columns=try prepare(db,"PRAGMA table_info(selective_name_exception);")
        var available=false, step=sqlite3_step(columns)
        while step==SQLITE_ROW {
            if let name=sqlite3_column_text(columns,1),String(cString:name)=="observed_sequence" { available=true }
            step=sqlite3_step(columns)
        }
        sqlite3_finalize(columns)
        guard step==SQLITE_DONE else { throw fail(db) }
        guard available else { return [] }
        let q=try prepare(db,"""
            SELECT e.identity FROM selective_name_exception e
            WHERE e.root_id=?1 AND e.kind='file' AND e.state='missing' AND e.current_path IS NULL
              AND e.identity IS NOT NULL AND e.observed_sequence IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db)
        var hints:[Data]=[],rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            guard sqlite3_column_bytes(q,0)==33,let p=sqlite3_column_blob(q,0) else { throw SourceNameLineageStore.Failure.invalid }
            hints.append(Data(bytes:p,count:33))
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        return hints
    }

    /// The caller has already checked copy priority, exact root identity,
    /// full current local scan and targeted new-path destination metadata.
    /// No remote reads or filesystem mutation in this SQLite transaction.
    static func resolveOrdinaryMoves(_ db:OpaquePointer,root:String,sourceRows:[TrackedItem],
                                    targetRows:[String:[TrackedItem]],verifiedTarget:String,
                                    verifiedBirthChangePaths:Set<String>=[],shouldContinue:()->Bool)throws {
        guard try installed(db),!targetRows.isEmpty,sqlite3_get_autocommit(db)==0,
              try !rootUncertain(db,root:root) else { return }
        let q=try prepare(db,"""
            SELECT e.id,e.original_path,e.current_path,e.observed_sequence FROM selective_name_exception e
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            LEFT JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target'
            WHERE e.root_id=?1 AND e.state='moved' AND e.identity IS NOT NULL AND e.current_path IS NOT NULL
              AND e.observed_sequence IS NOT NULL
              AND (t.stamp=e.target_binding AND t.stamp=?2 OR e.target_binding='' AND (t.stamp IS NULL OR t.stamp=?2))
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path AND g.path<>e.current_path
                AND NOT EXISTS(SELECT 1 FROM selective_retired_invalid r WHERE r.exception_id=e.id AND r.path=g.path AND r.identity=e.identity))
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0 AND c.kind='upsert');
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(verifiedTarget,2,q,db)
        var entries:[(Int64,String,String,Int64,Bool)]=[]
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            entries.append((sqlite3_column_int64(q,0),try string(q,1),try string(q,2),sqlite3_column_int64(q,3),false))
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        // Only paths separately verified byte-for-byte outside the writer
        // transaction can resolve a changed birth timestamp. Never update
        // the stored historical identity or issue restoration evidence.
        if !verifiedBirthChangePaths.isEmpty {
            let alternate=try prepare(db,"""
                SELECT e.id,e.original_path,e.observed_sequence
                FROM file_inventory f JOIN selective_name_exception e ON e.root_id=f.root_id
                JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
                LEFT JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target'
                WHERE f.root_id=?1 AND f.relative_path=?2 AND f.kind='file'
                  AND e.kind='file' AND e.state='missing' AND e.current_path IS NULL AND e.observed_sequence IS NOT NULL
                  AND substr(e.identity,1,16)=substr(f.lineage_observed_identity,1,16)
                  AND e.identity<>f.lineage_observed_identity
                  AND (t.stamp=e.target_binding AND t.stamp=?3 OR e.target_binding='' AND (t.stamp IS NULL OR t.stamp=?3))
                  AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path)
                  AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
                  AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0 AND c.kind='upsert');
                """)
            defer { sqlite3_finalize(alternate) }
            for path in verifiedBirthChangePaths {
                guard shouldContinue() else { throw SeedVerificationError.cancelled }
                sqlite3_reset(alternate);sqlite3_clear_bindings(alternate)
                try bind(root,1,alternate,db);try bind(path,2,alternate,db);try bind(verifiedTarget,3,alternate,db)
                let first=sqlite3_step(alternate)
                guard first==SQLITE_ROW || first==SQLITE_DONE else { throw fail(db) }
                if first==SQLITE_ROW {
                    let entry=(sqlite3_column_int64(alternate,0),try string(alternate,1),path,sqlite3_column_int64(alternate,2),true)
                    let second=sqlite3_step(alternate)
                    guard second==SQLITE_ROW || second==SQLITE_DONE else { throw fail(db) }
                    if second==SQLITE_DONE { entries.append(entry) }
                }
            }
        }
        guard !entries.isEmpty else { return }
        var live:[Data:TrackedItem]=[:],foldCounts:[String:Int]=[:],identities:[Data:Int]=[:],inodeCounts:[Data:Int]=[:]
        var liveByIdentity:[Data:TrackedItem]=[:]
        for row in sourceRows {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            guard live.updateValue(row,forKey:Data(row.relativePath.utf8))==nil else { return }
            foldCounts[fold(row.relativePath),default:0]+=1
            if let identity=row.sourceLineageIdentity {
                let key=try SourceNameLineageStore.identityBytes(identity)
                identities[key,default:0]+=1
                liveByIdentity[key]=row
            }
            if let fingerprint=row.verificationFingerprint {
                var prefix=Data(capacity:16)
                for value in [fingerprint.device,fingerprint.inode] {
                    var word=value.bigEndian
                    withUnsafeBytes(of:&word){prefix.append(contentsOf:$0)}
                }
                inodeCounts[prefix,default:0]+=1
            }
        }
        let captured=try prepare(db,"SELECT relative_path,kind,identity FROM selective_name_detached WHERE exception_id=?;")
        defer { sqlite3_finalize(captured) }
        let proof=try prepare(db,"""
            SELECT 1 FROM file_inventory f
            WHERE f.root_id=?1 AND f.relative_path=?2 AND f.lineage_observed_identity=?3
              AND f.kind=?4 AND (f.kind='directory' OR (f.file_size=?5 AND f.modified_at=?6 AND f.change_stamp=?7))
              AND EXISTS(SELECT 1 FROM change_queue old WHERE old.root_id=?1 AND old.relative_path=?8
                AND old.id>?9 AND old.kind='delete' AND old.completed=0 AND old.origin='source_monitor'
                AND NOT EXISTS(SELECT 1 FROM change_queue later WHERE later.root_id=old.root_id AND later.relative_path=old.relative_path AND later.id>old.id)
                AND NOT EXISTS(SELECT 1 FROM retired_delete_evidence r WHERE r.job_id=old.id))
              AND EXISTS(SELECT 1 FROM change_queue fresh JOIN queue_completion_ledger l ON l.job_id=fresh.id
                WHERE fresh.root_id=?1 AND fresh.relative_path=?2 AND fresh.id>?9 AND fresh.kind='upsert'
                  AND fresh.completed=1 AND fresh.origin='source_monitor'
                  AND NOT EXISTS(SELECT 1 FROM change_queue later WHERE later.root_id=fresh.root_id AND later.relative_path=fresh.relative_path AND later.id>fresh.id));
            """)
        defer { sqlite3_finalize(proof) }
        for (id,original,current,floor,birthChanged) in entries {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            let oldFold=fold(original),newFold=fold(current)
            guard WindowsPathSafety.validRelativePath(original),WindowsPathSafety.validRelativePath(current),
                  oldFold != newFold,!oldFold.hasPrefix(newFold+"/"),!newFold.hasPrefix(oldFold+"/"),
                  !foldCounts.keys.contains(where:{$0==oldFold || $0.hasPrefix(oldFold+"/")}),
                  let remoteRows=targetRows[current] else { continue }
            // Collect overlapping owners, but never ignore their veto.
            // A nested leaf may be resolved as part of this SAME proof only
            // after every captured parent member has independently matched.
            let overlap=try prepare(db,"""
                SELECT DISTINCT g.exception_id FROM selective_name_guard g WHERE g.root_id=?1 AND g.exception_id<>?2
                  AND (g.folded=?3 OR instr(g.folded,?3||'/')=1 OR instr(?3,g.folded||'/')=1
                    OR g.folded=?4 OR instr(g.folded,?4||'/')=1 OR instr(?4,g.folded||'/')=1);
                """)
            defer { sqlite3_finalize(overlap) }
            try bind(root,1,overlap,db)
            guard sqlite3_bind_int64(overlap,2,id)==SQLITE_OK else { throw fail(db) }
            try bind(oldFold,3,overlap,db);try bind(newFold,4,overlap,db)
            var owners=Set<Int64>(),overlapResult=sqlite3_step(overlap)
            while overlapResult==SQLITE_ROW {
                owners.insert(sqlite3_column_int64(overlap,0));overlapResult=sqlite3_step(overlap)
            }
            guard overlapResult==SQLITE_DONE else { throw fail(db) }
            guard owners.count<=32,!birthChanged || owners.isEmpty else {continue}
            var remote:[Data:TrackedItem]=[:],remoteFolds:[String:Int]=[:]
            var safe=true
            for row in remoteRows {
                guard shouldContinue() else { throw SeedVerificationError.cancelled }
                if remote.updateValue(row,forKey:Data(row.relativePath.utf8)) != nil { safe=false }
                remoteFolds[fold(row.relativePath),default:0]+=1
            }
            guard safe else { continue }
            let oldKey=Data(original.utf8),newKey=Data(current.utf8)
            sqlite3_reset(captured);sqlite3_clear_bindings(captured)
            guard sqlite3_bind_int64(captured,1,id)==SQLITE_OK else { throw fail(db) }
            var count=0,rootSeen=false,step=sqlite3_step(captured)
            var matchedPaths=Set<Data>()
            while step==SQLITE_ROW {
                guard shouldContinue() else { throw SeedVerificationError.cancelled }
                let old=try string(captured,0),kind=try string(captured,1),key=Data(old.utf8)
                if key==oldKey { rootSeen=true }
                // A nested leaf may have been rectified while the containing
                // directory moved. Resolve only by full unique identity and
                // only within the exact expected new parent. Never match
                // by basename, size, inode prefix or a different directory.
                var candidatePath=String(data:newKey+Data(key.dropFirst(oldKey.count)),encoding:.utf8)
                if !birthChanged,kind=="file",key != oldKey,key.starts(with:oldKey+Data([47])),
                   sqlite3_column_bytes(captured,2)==33,let p=sqlite3_column_blob(captured,2),
                   let expected=candidatePath,live[Data(expected.utf8)]==nil {
                    let capturedID=Data(bytes:p,count:33)
                    if identities[capturedID]==1,let item=liveByIdentity[capturedID],item.kind=="file",
                       Data(item.relativePath.utf8).starts(with:newKey+Data([47])),
                       exact((item.relativePath as NSString).deletingLastPathComponent,
                             (expected as NSString).deletingLastPathComponent) {
                        candidatePath=item.relativePath
                    }
                }
                if (key==oldKey || key.starts(with:oldKey+Data([47]))),
                   sqlite3_column_bytes(captured,2)==33,let pointer=sqlite3_column_blob(captured,2),
                   let nextPath=candidatePath,matchedPaths.insert(Data(nextPath.utf8)).inserted,
                   WindowsPathSafety.validRelativePath(old),WindowsPathSafety.validRelativePath(nextPath),
                   let next=live[Data(nextPath.utf8)],let dst=remote[Data(nextPath.utf8)],
                   let identity=next.sourceLineageIdentity,next.kind==kind,dst.kind==kind,
                   foldCounts[fold(nextPath)]==1,remoteFolds[fold(nextPath)]==1,
                   (kind=="directory" || (kind=="file" && next.size==dst.size && abs(next.modifiedAt-dst.modifiedAt)<=2)),
                   let nextIdentity=try? SourceNameLineageStore.identityBytes(identity),
                   (!birthChanged ? nextIdentity==Data(bytes:pointer,count:33) :
                     (kind=="file" && key==oldKey && nextIdentity != Data(bytes:pointer,count:33) &&
                      nextIdentity.prefix(16)==Data(bytes:pointer,count:16) && inodeCounts[Data(bytes:pointer,count:16)]==1)),
                   identities[nextIdentity]==1 {
                    sqlite3_reset(proof);sqlite3_clear_bindings(proof)
                    try bind(root,1,proof,db);try bind(nextPath,2,proof,db)
                    try bind(nextIdentity,3,proof,db);try bind(kind,4,proof,db)
                    guard sqlite3_bind_int64(proof,5,next.size)==SQLITE_OK,sqlite3_bind_double(proof,6,next.modifiedAt)==SQLITE_OK,
                          sqlite3_bind_int64(proof,9,floor)==SQLITE_OK else { throw fail(db) }
                    try bind(next.changeStamp ?? "",7,proof,db);try bind(old,8,proof,db)
                    let result=sqlite3_step(proof)
                    guard result==SQLITE_ROW || result==SQLITE_DONE else { throw fail(db) }
                    if result != SQLITE_ROW { safe=false }
                    count+=1
                } else { safe=false }
                step=sqlite3_step(captured)
            }
            guard step==SQLITE_DONE else { throw fail(db) }
            sqlite3_reset(proof);sqlite3_reset(captured)
            guard safe,rootSeen,count>0,(!birthChanged || count==1) else { continue }
            // An independently recorded, rectified child of this moved
            // directory can otherwise deadlock with the parent's guard.
            // Every allowed child must be one of the ALREADY matched full
            // identities, with its own later publication and exact receipt.
            // Any other owner keeps the entire group held.
            if !owners.isEmpty {
                guard live[newKey]?.kind=="directory" else {continue}
                let child=try prepare(db,"""
                    SELECT e.original_path,e.current_path,e.identity
                    FROM selective_name_exception e
                    JOIN selective_name_exception parent ON parent.id=?1
                    JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
                    JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
                    JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.current_path
                        AND f.kind='file' AND f.lineage_observed_identity=e.identity
                    JOIN selective_retired_invalid r ON r.exception_id=e.id AND r.path=e.original_path AND r.identity=e.identity
                    JOIN selective_smb_quarantine h ON h.root_id=e.root_id AND h.path=r.path
                    WHERE e.id=?2 AND e.root_id=parent.root_id AND e.source_binding=parent.source_binding
                      AND e.target_binding=parent.target_binding AND t.stamp=?3
                      AND e.kind='file' AND e.state='moved' AND e.observed_sequence IS NOT NULL
                      AND e.observed_sequence>=parent.observed_sequence
                      AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
                      AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=e.original_path)
                      AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=e.current_path)
                      AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id
                         AND g.path<>e.original_path AND g.path<>e.current_path)
                      AND NOT EXISTS(SELECT 1 FROM selective_name_detached d WHERE d.exception_id=e.id
                         AND (d.relative_path<>e.original_path OR d.kind<>'file' OR d.identity IS NOT e.identity))
                      AND NOT EXISTS(SELECT 1 FROM selective_name_exception x WHERE x.root_id=e.root_id
                         AND x.id<>e.id AND x.identity=e.identity)
                      AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0
                         AND (c.relative_path=e.original_path OR c.relative_path=e.current_path))
                      AND EXISTS(SELECT 1 FROM change_queue c JOIN queue_completion_ledger l ON l.job_id=c.id
                         WHERE c.root_id=e.root_id AND c.relative_path=e.current_path AND c.id>e.observed_sequence
                           AND c.completed=1 AND c.kind='upsert' AND c.origin='source_monitor'
                           AND NOT EXISTS(SELECT 1 FROM change_queue later WHERE later.root_id=c.root_id
                              AND later.relative_path=c.relative_path AND later.id>c.id));
                    """)
                defer {sqlite3_finalize(child)}
                for owner in owners {
                    guard shouldContinue() else {throw SeedVerificationError.cancelled}
                    sqlite3_reset(child);sqlite3_clear_bindings(child)
                    guard sqlite3_bind_int64(child,1,id)==SQLITE_OK,sqlite3_bind_int64(child,2,owner)==SQLITE_OK else {throw fail(db)}
                    try bind(verifiedTarget,3,child,db)
                    let rc=sqlite3_step(child)
                    guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
                    guard rc==SQLITE_ROW else {safe=false;break}
                    let literal=try string(child,0),fixed=try string(child,1)
                    let fixedKey=Data(fixed.utf8),literalKey=Data(literal.utf8)
                    guard literalKey.starts(with:newKey+Data([47])),fixedKey.starts(with:newKey+Data([47])),
                          !WindowsPathSafety.validRelativePath(literal),WindowsPathSafety.validRelativePath(fixed),
                          matchedPaths.contains(fixedKey),live[literalKey]==nil,
                          exact((literal as NSString).deletingLastPathComponent,(fixed as NSString).deletingLastPathComponent),
                          NameRectification.proposedName((literal as NSString).lastPathComponent).map({exact($0,(fixed as NSString).lastPathComponent)})==true,
                          sqlite3_column_bytes(child,2)==33,let pointer=sqlite3_column_blob(child,2),
                          let liveItem=live[fixedKey],let identity=liveItem.sourceLineageIdentity,
                          try SourceNameLineageStore.identityBytes(identity)==Data(bytes:pointer,count:33)
                    else {safe=false;break}
                    guard sqlite3_step(child)==SQLITE_DONE else {throw fail(db)}
                }
                guard safe else {continue}
            }

            // Preserve each intermediate literal veto independently. This
            // does not establish literal absence on the SMB server.
            let literals=try prepare(db,"SELECT path FROM selective_name_guard WHERE exception_id=?1 AND path<>?2 AND path<>?3;")
            defer { sqlite3_finalize(literals) }
            guard sqlite3_bind_int64(literals,1,id)==SQLITE_OK else { throw fail(db) }
            try bind(original,2,literals,db);try bind(current,3,literals,db)
            var heldPaths:[String]=[],literalStep=sqlite3_step(literals)
            while literalStep==SQLITE_ROW {
                guard shouldContinue() else { throw SeedVerificationError.cancelled }
                heldPaths.append(try string(literals,0))
                literalStep=sqlite3_step(literals)
            }
            guard literalStep==SQLITE_DONE else { throw fail(db) }
            guard heldPaths.allSatisfy({!WindowsPathSafety.validRelativePath($0)}) else { continue }
            let quarantine=try prepare(db,"INSERT OR IGNORE INTO selective_smb_quarantine(root_id,path,folded) VALUES(?,?,?);")
            defer { sqlite3_finalize(quarantine) }
            for literal in heldPaths {
                sqlite3_reset(quarantine);sqlite3_clear_bindings(quarantine)
                try bind(root,1,quarantine,db);try bind(literal,2,quarantine,db);try bind(fold(literal),3,quarantine,db)
                guard sqlite3_step(quarantine)==SQLITE_DONE else { throw fail(db) }
            }
            // Remove only the selective veto. The ordinary mirror still
            // independently checks every old path, current job and authorization.
            for owner in owners.union([id]).sorted() {
                for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                    let column=table=="selective_name_exception" ? "id":"exception_id"
                    let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                    defer { sqlite3_finalize(remove) }
                    guard sqlite3_bind_int64(remove,1,owner)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else { throw fail(db) }
                }
            }
        }
    }

    static func hasMovedExceptions(_ db:OpaquePointer,root:String)throws->Bool {
        guard try installed(db) else { return false }
        let q=try prepare(db,"SELECT 1 FROM selective_name_exception WHERE root_id=? AND state='moved' LIMIT 1;")
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db)
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    /// The original published subtree may contain the only good copy.
    /// A reused spelling must not overwrite it while a moved/incompatible
    /// identity still depends on it. New, unrelated objects are not held.
    /// Check the exact captured identity, never only size/date.
    static func uploadConflictsWithRetainedOriginal(_ db:OpaquePointer,root:String,path:String)throws->Bool {
        guard try installed(db) else { return false }
        let q=try prepare(db,"""
            SELECT e.original_path,e.id,g.folded,e.state,
              EXISTS(SELECT 1 FROM file_inventory f WHERE f.root_id=e.root_id AND f.relative_path=e.original_path
                AND f.lineage_observed_identity=e.identity)
            FROM selective_name_exception e
            JOIN selective_name_guard g ON g.exception_id=e.id AND g.path=e.original_path
            WHERE e.root_id=?1
              AND (g.folded=?2 OR instr(?2,g.folded||'/')=1)
              AND EXISTS(SELECT 1 FROM selective_name_detached d WHERE d.exception_id=e.id AND d.relative_path=e.original_path)
              AND EXISTS(SELECT 1 FROM selective_name_guard h WHERE h.exception_id=e.id AND h.path<>e.original_path);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(fold(path),2,q,db)
        let same=try prepare(db,"""
            SELECT 1 FROM selective_name_detached d
            JOIN file_inventory f ON f.root_id=?1 AND f.relative_path=d.relative_path
              AND f.lineage_observed_identity=d.identity AND f.kind=d.kind
            WHERE d.exception_id=?2 AND d.relative_path=?3 AND d.identity IS NOT NULL;
            """)
        defer { sqlite3_finalize(same) }
        let existed=try prepare(db,"SELECT 1 FROM selective_name_detached WHERE exception_id=?1 AND relative_path=?2;")
        defer { sqlite3_finalize(existed) }
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            let original=try string(q,0)
            if WindowsPathSafety.validRelativePath(original) {
                guard exact(path,original) || Data(path.utf8).starts(with:Data((original+"/").utf8)) else { return true }
                sqlite3_reset(same);sqlite3_clear_bindings(same)
                try bind(root,1,same,db)
                guard sqlite3_bind_int64(same,2,sqlite3_column_int64(q,1))==SQLITE_OK else { throw fail(db) }
                try bind(path,3,same,db)
                let result=sqlite3_step(same)
                guard result==SQLITE_ROW || result==SQLITE_DONE else { throw fail(db) }
                if result==SQLITE_DONE {
                    // New descendants of the demonstrably returned root
                    // may be ordinary additions, not reuse of an old path.
                    guard try string(q,3)=="returned",sqlite3_column_int(q,4)==1 else { return true }
                    sqlite3_reset(existed);sqlite3_clear_bindings(existed)
                    guard sqlite3_bind_int64(existed,1,sqlite3_column_int64(q,1))==SQLITE_OK else { throw fail(db) }
                    try bind(path,2,existed,db)
                    let prior=sqlite3_step(existed)
                    guard prior==SQLITE_ROW || prior==SQLITE_DONE else { throw fail(db) }
                    if prior==SQLITE_ROW { return true }
                }
            }
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        return false
    }

    /// Move to a DIFFERENT compatible spelling: consume no queue jobs and
    /// mutate no filesystem objects. The previous good copy is released only
    /// after every captured object is still identified at the mapped new path,
    /// its newer upload completed, and the same complete audit matches the
    /// new tree. Keep uncertain/independently moved/replaced descendants held.
    static func resolveAuditedMoves(_ db:OpaquePointer,root:String,source:String,target:String,
                    sourceRows:[TrackedItem],targetRows:[TrackedItem],nativeTarget:Bool,
                    shouldContinue:()->Bool)throws {
        guard try installed(db),try restorationInstalled(db),sqlite3_get_autocommit(db)==0,
              try !rootUncertain(db,root:root) else { return }
        let q=try prepare(db,"""
            SELECT e.id,e.original_path,e.current_path FROM selective_name_exception e
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.current_path
              AND f.lineage_observed_identity=e.identity AND f.kind=e.kind
            WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=?3
              AND e.state='moved' AND e.identity IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other WHERE other.id<>e.id AND other.root_id=e.root_id AND other.identity=e.identity);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(target,3,q,db)
        var entries:[(Int64,String,String)]=[]
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            entries.append((sqlite3_column_int64(q,0),try string(q,1),try string(q,2)))
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        guard !entries.isEmpty else { return }
        // Only exceptional roots need these indices; ordinary audits never
        // write a new archive-wide history. Raw UTF-8 keeps literal names.
        var live:[Data:TrackedItem]=[:],remote:[Data:TrackedItem]=[:]
        for row in sourceRows {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            guard live.updateValue(row,forKey:Data(row.relativePath.utf8))==nil else { return }
        }
        for row in targetRows {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            guard remote.updateValue(row,forKey:Data(row.relativePath.utf8))==nil else { return }
        }
        func within(_ path:Data,_ root:Data)->Bool {
            path==root || path.starts(with:root+Data([47]))
        }
        let captured=try prepare(db,"""
            SELECT d.relative_path,d.kind,d.identity,d.file_size,d.modified_at,p.delete_job
            FROM selective_name_detached d
            LEFT JOIN selective_restore_proof p ON p.exception_id=d.exception_id AND p.path=d.relative_path
            WHERE d.exception_id=?1;
            """)
        defer { sqlite3_finalize(captured) }
        let completed=try prepare(db,"""
            SELECT 1 FROM change_queue old
            WHERE old.id=?1 AND old.root_id=?2 AND old.relative_path=?3
              AND old.id>COALESCE((SELECT sequence FROM selective_move_floor WHERE exception_id=?5),old.id-1)
              AND old.kind='delete' AND old.completed=0 AND old.origin='source_monitor'
              AND NOT EXISTS(SELECT 1 FROM mirror_attempts m WHERE m.job_id=old.id)
              AND NOT EXISTS(SELECT 1 FROM retired_delete_evidence r WHERE r.job_id=old.id)
              AND EXISTS(SELECT 1 FROM change_queue fresh
                WHERE fresh.root_id=?2 AND fresh.relative_path=?4
                  AND fresh.id>COALESCE((SELECT sequence FROM selective_move_floor WHERE exception_id=?5),old.id)
                  AND fresh.kind='upsert' AND fresh.completed=1 AND fresh.origin='source_monitor'
                  AND NOT EXISTS(SELECT 1 FROM change_queue later WHERE later.root_id=fresh.root_id
                    AND later.relative_path=fresh.relative_path AND later.id>fresh.id));
            """)
        defer { sqlite3_finalize(completed) }
        let guards=try prepare(db,"""
            SELECT g.path,EXISTS(SELECT 1 FROM selective_retired_invalid i
                JOIN selective_name_exception e ON e.id=i.exception_id
                WHERE i.exception_id=g.exception_id AND i.path=g.path AND i.identity=e.identity)
            FROM selective_name_guard g WHERE g.exception_id=?;
            """)
        defer { sqlite3_finalize(guards) }
        let quarantine=try prepare(db,"INSERT OR IGNORE INTO selective_smb_quarantine(root_id,path,folded) VALUES(?,?,?);")
        defer { sqlite3_finalize(quarantine) }
        for (id,original,current) in entries {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            guard WindowsPathSafety.validRelativePath(original),WindowsPathSafety.validRelativePath(current),
                  fold(original) != fold(current),
                  !fold(original).hasPrefix(fold(current)+"/"),!fold(current).hasPrefix(fold(original)+"/") else { continue }
            let oldKey=Data(original.utf8),newKey=Data(current.utf8)
            guard live[newKey] != nil,remote[newKey] != nil,remote[oldKey] != nil,
                  !live.keys.contains(where:{within($0,oldKey)}) else { continue }
            // A second active exception can still need either subtree.
            // Conservatively do not resolve overlapping identities.
            let overlaps=try prepare(db,"""
                SELECT 1 FROM selective_name_guard g
                WHERE g.root_id=?1 AND g.exception_id<>?2 AND
                  (g.folded=?3 OR instr(g.folded,?3||'/')=1 OR instr(?3,g.folded||'/')=1
                   OR g.folded=?4 OR instr(g.folded,?4||'/')=1 OR instr(?4,g.folded||'/')=1) LIMIT 1;
                """)
            defer { sqlite3_finalize(overlaps) }
            try bind(root,1,overlaps,db)
            guard sqlite3_bind_int64(overlaps,2,id)==SQLITE_OK else { throw fail(db) }
            try bind(fold(original),3,overlaps,db);try bind(fold(current),4,overlaps,db)
            let overlap=sqlite3_step(overlaps)
            guard overlap==SQLITE_ROW || overlap==SQLITE_DONE else { throw fail(db) }
            guard overlap==SQLITE_DONE else { continue }
            sqlite3_reset(captured);sqlite3_clear_bindings(captured)
            guard sqlite3_bind_int64(captured,1,id)==SQLITE_OK else { throw fail(db) }
            var paths=Set<Data>(),safe=true
            var step=sqlite3_step(captured)
            while step==SQLITE_ROW {
                guard shouldContinue() else { throw SeedVerificationError.cancelled }
                let old=try string(captured,0),kind=try string(captured,1),key=Data(old.utf8)
                if !within(key,oldKey) || sqlite3_column_bytes(captured,2) != 33 ||
                   sqlite3_column_type(captured,5)==SQLITE_NULL {
                    safe=false
                } else if let pointer=sqlite3_column_blob(captured,2),
                          let prior=remote[key],
                          let nextPath=String(data:newKey+Data(key.dropFirst(oldKey.count)),encoding:.utf8),
                          let next=live[Data(nextPath.utf8)],let dst=remote[Data(nextPath.utf8)],
                          let identity=next.sourceLineageIdentity,
                          try identityBytesEqual(identity,Data(bytes:pointer,count:33)),
                          prior.kind==kind,next.kind==kind,dst.kind==kind,
                          (kind=="directory" || (kind=="file" && prior.size==sqlite3_column_int64(captured,3) &&
                              abs(prior.modifiedAt-sqlite3_column_double(captured,4))<=2 &&
                              next.size==dst.size && abs(next.modifiedAt-dst.modifiedAt)<=2)) {
                    paths.insert(key)
                    sqlite3_reset(completed);sqlite3_clear_bindings(completed)
                    guard sqlite3_bind_int64(completed,1,sqlite3_column_int64(captured,5))==SQLITE_OK else { throw fail(db) }
                    try bind(root,2,completed,db);try bind(old,3,completed,db);try bind(nextPath,4,completed,db)
                    guard sqlite3_bind_int64(completed,5,id)==SQLITE_OK else { throw fail(db) }
                    let proof=sqlite3_step(completed)
                    guard proof==SQLITE_ROW || proof==SQLITE_DONE else { throw fail(db) }
                    if proof != SQLITE_ROW { safe=false }
                } else { safe=false }
                step=sqlite3_step(captured)
            }
            guard step==SQLITE_DONE else { throw fail(db) }
            // Unknown old remote descendants must never be treated as ours.
            guard safe,paths.contains(oldKey),
                  !remote.keys.contains(where:{within($0,oldKey) && !paths.contains($0)}) else { continue }
            sqlite3_reset(guards);sqlite3_clear_bindings(guards)
            guard sqlite3_bind_int64(guards,1,id)==SQLITE_OK else { throw fail(db) }
            var literalPaths:[String]=[]
            step=sqlite3_step(guards)
            while step==SQLITE_ROW {
                let path=try string(guards,0)
                if !exact(path,original) && !exact(path,current) {
                    let key=Data(path.utf8)
                    if WindowsPathSafety.validRelativePath(path) ||
                       live.keys.contains(where:{within($0,key)}) ||
                       remote.keys.contains(where:{within($0,key)}) ||
                       (!nativeTarget && sqlite3_column_int(guards,1) != 1) { safe=false }
                    else if !nativeTarget { literalPaths.append(path) }
                }
                step=sqlite3_step(guards)
            }
            guard step==SQLITE_DONE else { throw fail(db) }
            guard safe else { continue }
            for path in literalPaths {
                sqlite3_reset(quarantine);sqlite3_clear_bindings(quarantine)
                try bind(root,1,quarantine,db);try bind(path,2,quarantine,db);try bind(fold(path),3,quarantine,db)
                guard sqlite3_step(quarantine)==SQLITE_DONE else { throw fail(db) }
            }
            // Only release our veto; actual deletion remains governed by
            // Mirror, exact path/identity checks and authorization.
            for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                let column=table=="selective_name_exception" ? "id":"exception_id"
                let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                defer { sqlite3_finalize(remove) }
                guard sqlite3_bind_int64(remove,1,id)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else { throw fail(db) }
            }
        }
    }

    private static func identityBytesEqual(_ identity:SourceNameLineage.Identity,_ bytes:Data)throws->Bool {
        try SourceNameLineageStore.identityBytes(identity)==bytes
    }

    /// Sparse candidates only; no archive-wide filesystem enumeration.
    struct InvalidMoveCandidate {
        let id:Int64
        let old:String
        let new:String
    }

    // Cheap SQLite gate: ordinary cycles without a moved exception or
    // a current-episode returned receipt perform no new filesystem reads.
    static func hasRectifiedCycleExceptions(_ db:OpaquePointer,root:String)throws->Bool {
        guard try installed(db),try restorationInstalled(db) else {return false}
        let q=try prepare(db,"""
            SELECT 1 FROM selective_name_exception e WHERE e.root_id=?1 AND
              (e.state='moved' OR (e.state='returned' AND EXISTS(
                 SELECT 1 FROM selective_retired_invalid r WHERE r.exception_id=e.id AND r.identity=e.identity)))
              LIMIT 1;
            """)
        defer {sqlite3_finalize(q)}
        try bind(root,1,q,db)
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
        return rc==SQLITE_ROW
    }


    /// A reused compatible original may be blocked by its own moved
    /// identity even after every captured object was published elsewhere.
    /// Discover only these exact conflicts, not arbitrary name exceptions.
    /// No pending DELETE is acknowledged and no remote file is removed.

    struct ReciprocalSwap:Equatable {
        let first:Int64
        let second:Int64
        let rootA:String
        let rootB:String
        let path:String
    }

    /// Both missing directory identities must now occupy each other's
    /// exact compatible original spelling, never just a matching basename.
    static func reciprocalSwapCandidates(_ db:OpaquePointer,throughID:Int64)throws->[ReciprocalSwap] {
        guard try installed(db),try restorationInstalled(db) else {return []}
        let q=try prepare(db,"""
            SELECT a.id,b.id,a.root_id,b.root_id,a.original_path
            FROM selective_name_exception a
            JOIN selective_name_exception b ON a.id<b.id AND a.root_id<>b.root_id
                AND a.original_path=b.original_path
                AND a.source_binding<>b.source_binding AND a.target_binding<>b.target_binding
            JOIN file_inventory x ON x.root_id=a.root_id AND x.relative_path=a.original_path
                AND x.kind='directory' AND x.lineage_observed_identity=b.identity
            JOIN file_inventory y ON y.root_id=b.root_id AND y.relative_path=b.original_path
                AND y.kind='directory' AND y.lineage_observed_identity=a.identity
            JOIN directory_bindings sa ON sa.root_id=a.root_id AND sa.role='source' AND sa.stamp=a.source_binding
            JOIN directory_bindings sb ON sb.root_id=b.root_id AND sb.role='source' AND sb.stamp=b.source_binding
            JOIN directory_bindings ta ON ta.root_id=a.root_id AND ta.role='target' AND ta.stamp=a.target_binding
            JOIN directory_bindings tb ON tb.root_id=b.root_id AND tb.role='target' AND tb.stamp=b.target_binding
            WHERE a.kind='directory' AND b.kind='directory' AND a.state='missing' AND b.state='missing'
              AND a.current_path IS NULL AND b.current_path IS NULL
              AND a.identity<>b.identity AND length(a.identity)=33 AND length(b.identity)=33
              AND a.observed_sequence IS NOT NULL AND b.observed_sequence IS NOT NULL
              AND a.observed_sequence<?1 AND b.observed_sequence<?1
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id IN (a.id,b.id))
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception e WHERE e.id NOT IN (a.id,b.id)
                    AND e.identity IN (a.identity,b.identity))
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=a.id AND g.path=a.original_path)
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=b.id AND g.path=b.original_path)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE
                  (g.exception_id=a.id AND g.path<>a.original_path) OR
                  (g.exception_id=b.id AND g.path<>b.original_path))
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.completed=0 AND
                  (c.kind='upsert' OR c.root_id IN (a.root_id,b.root_id)))
            ORDER BY a.id,b.id LIMIT 32;
            """)
        defer {sqlite3_finalize(q)}
        guard sqlite3_bind_int64(q,1,throughID)==SQLITE_OK else {throw fail(db)}
        var out:[ReciprocalSwap]=[],rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            let a=try string(q,2),b=try string(q,3),path=try string(q,4)
            if WindowsPathSafety.validRelativePath(path),try !rootUncertain(db,root:a),
               try !rootUncertain(db,root:b) {
                out.append(.init(first:sqlite3_column_int64(q,0),second:sqlite3_column_int64(q,1),
                    rootA:a,rootB:b,path:path))
            }
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else {throw fail(db)}
        return out
    }

    /// Both scopes were independently staged and checked against the
    /// exact current inventories. Release BOTH vetoes atomically or neither.
    /// No DELETE completion, remote rename or filesystem mutation.
    static func releaseReciprocalSwap(_ db:OpaquePointer,candidate:ReciprocalSwap,
        throughID:Int64,countA:Int,countB:Int,shouldContinue:()->Bool)throws->Bool {
        guard sqlite3_get_autocommit(db)==0,shouldContinue(),
              try reciprocalSwapCandidates(db,throughID:throughID).contains(candidate) else {return false}
        let overlap=try prepare(db,"""
            SELECT 1 FROM selective_name_guard g WHERE g.root_id IN (?1,?2)
              AND g.exception_id NOT IN (?3,?4)
              AND (g.folded=?5 OR instr(g.folded,?5||'/')=1 OR instr(?5,g.folded||'/')=1) LIMIT 1;
            """)
        defer {sqlite3_finalize(overlap)}
        try bind(candidate.rootA,1,overlap,db);try bind(candidate.rootB,2,overlap,db)
        guard sqlite3_bind_int64(overlap,3,candidate.first)==SQLITE_OK,
              sqlite3_bind_int64(overlap,4,candidate.second)==SQLITE_OK else {throw fail(db)}
        try bind(fold(candidate.path),5,overlap,db)
        let rc=sqlite3_step(overlap)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
        guard rc==SQLITE_DONE else {return false}
        // Every old captured identity uniquely exists on the other source
        // at the exact same path, with a fresh publication on THAT receiving
        // root after its own observation floor.
        let q=try prepare(db,"""
            SELECT d.relative_path,
              d.identity IS NOT NULL AND length(d.identity)=33 AND p.identity=d.identity AND p.kind=d.kind
              AND (SELECT COUNT(*) FROM watched_roots w JOIN file_inventory f
                   ON f.root_id=w.root_id AND f.lineage_observed_identity=d.identity)=1
              AND EXISTS(SELECT 1 FROM change_queue c JOIN queue_completion_ledger l ON l.job_id=c.id
                 WHERE c.root_id=receiver.root_id AND c.relative_path=p.path
                   AND c.id>receiver.observed_sequence AND c.id<=?4
                   AND c.kind='upsert' AND c.completed=1 AND c.origin='source_monitor'
                   AND NOT EXISTS(SELECT 1 FROM change_queue later WHERE later.root_id=c.root_id
                       AND later.relative_path=c.relative_path AND later.id>c.id))
            FROM selective_name_detached d
            JOIN selective_name_exception receiver ON receiver.id=?2
            LEFT JOIN temp.rectified_cycle_probe p ON p.side=?3 AND p.path=d.relative_path
            WHERE d.exception_id=?1;
            """)
        defer {sqlite3_finalize(q)}
        for (old,receiver,side,count) in [(candidate.first,candidate.second,Int32(2),countB),
                                          (candidate.second,candidate.first,Int32(0),countA)] {
            sqlite3_reset(q);sqlite3_clear_bindings(q)
            guard sqlite3_bind_int64(q,1,old)==SQLITE_OK,sqlite3_bind_int64(q,2,receiver)==SQLITE_OK,
                  sqlite3_bind_int(q,3,side)==SQLITE_OK,sqlite3_bind_int64(q,4,throughID)==SQLITE_OK else {throw fail(db)}
            var matched=0,rootSeen=false,step=sqlite3_step(q)
            while step==SQLITE_ROW {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                let path=try string(q,0)
                guard sqlite3_column_int(q,1)==1,
                      exact(path,candidate.path) || Data(path.utf8).starts(with:Data((candidate.path+"/").utf8))
                      else {return false}
                if exact(path,candidate.path) {rootSeen=true}
                matched+=1
                step=sqlite3_step(q)
            }
            guard step==SQLITE_DONE else {throw fail(db)}
            guard rootSeen,matched==count,count>0 else {return false}
        }
        for owner in [candidate.first,candidate.second] {
            for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                let column=table=="selective_name_exception" ? "id":"exception_id"
                let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                defer {sqlite3_finalize(remove)}
                guard sqlite3_bind_int64(remove,1,owner)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else {throw fail(db)}
            }
        }
        return true
    }

    static func reusedMoveCandidates(_ db:OpaquePointer,root:String,source:String,target:String,throughID:Int64)throws->[InvalidMoveCandidate] {
        guard try installed(db),try restorationInstalled(db),try !rootUncertain(db,root:root) else {return []}
        let q=try prepare(db,"""
            SELECT e.id,e.original_path,e.current_path FROM selective_name_exception e
            JOIN file_inventory old ON old.root_id=e.root_id AND old.relative_path=e.original_path
              AND old.lineage_observed_identity IS NOT NULL AND old.lineage_observed_identity<>e.identity
            JOIN file_inventory live ON live.root_id=e.root_id AND live.relative_path=e.current_path
              AND live.lineage_observed_identity=e.identity AND live.kind=e.kind
            WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=?3
              AND e.state='moved' AND e.identity IS NOT NULL AND e.observed_sequence IS NOT NULL
              AND e.observed_sequence<?4
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other WHERE other.root_id=e.root_id AND other.id<>e.id AND other.identity=e.identity)
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=e.original_path)
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=e.current_path)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>e.original_path AND g.path<>e.current_path)
              AND EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.relative_path=e.original_path
                AND c.id>e.observed_sequence AND c.id<=?4 AND c.completed=0 AND c.kind='upsert' AND c.origin='source_monitor')
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0
                AND (c.relative_path=e.current_path OR instr(c.relative_path,e.current_path||'/')=1 OR instr(e.current_path,c.relative_path||'/')=1))
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0
                AND (c.relative_path=e.original_path OR instr(c.relative_path,e.original_path||'/')=1 OR instr(e.original_path,c.relative_path||'/')=1)
                AND (c.kind<>'upsert' OR c.origin<>'source_monitor' OR c.id<=e.observed_sequence OR c.id>?4))
            ORDER BY e.id LIMIT 32;
            """)
        defer {sqlite3_finalize(q)}
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(target,3,q,db)
        guard sqlite3_bind_int64(q,4,throughID)==SQLITE_OK else {throw fail(db)}
        var out:[InvalidMoveCandidate]=[]
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            let old=try string(q,1),new=try string(q,2),a=fold(old),b=fold(new)
            if WindowsPathSafety.validRelativePath(old),WindowsPathSafety.validRelativePath(new),
               a != b,!a.hasPrefix(b+"/"),!b.hasPrefix(a+"/") {
                out.append(.init(id:sqlite3_column_int64(q,0),old:old,new:new))
            }
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else {throw fail(db)}
        return out
    }

    /// The caller has staged a complete exact, matching NEW subtree and
    /// checked its inventory and monitor checkpoint in this transaction.
    /// Require every captured original identity and a current fresh
    /// completion-ledger entry at the corresponding new path. This narrow
    /// version deliberately excludes edited membership and nested renames.
    static func releaseReusedMove(_ db:OpaquePointer,root:String,source:String,target:String,
                                  candidate:InvalidMoveCandidate,throughID:Int64,count:Int,
                                  shouldContinue:()->Bool)throws->Bool {
        guard sqlite3_get_autocommit(db)==0,shouldContinue(),
              try reusedMoveCandidates(db,root:root,source:source,target:target,throughID:throughID)
                .contains(where:{$0.id==candidate.id && exact($0.old,candidate.old) && exact($0.new,candidate.new)}) else {return false}
        let overlap=try prepare(db,"""
            SELECT 1 FROM selective_name_guard g WHERE g.root_id=?1 AND g.exception_id<>?2
              AND (g.folded=?3 OR instr(g.folded,?3||'/')=1 OR instr(?3,g.folded||'/')=1
                OR g.folded=?4 OR instr(g.folded,?4||'/')=1 OR instr(?4,g.folded||'/')=1) LIMIT 1;
            """)
        defer {sqlite3_finalize(overlap)}
        try bind(root,1,overlap,db)
        guard sqlite3_bind_int64(overlap,2,candidate.id)==SQLITE_OK else {throw fail(db)}
        try bind(fold(candidate.old),3,overlap,db);try bind(fold(candidate.new),4,overlap,db)
        let rc=sqlite3_step(overlap)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
        guard rc==SQLITE_DONE else {return false}
        let q=try prepare(db,"""
            SELECT d.relative_path,
              d.identity IS NOT NULL AND p.identity=d.identity AND p.kind=d.kind
              AND (SELECT COUNT(*) FROM file_inventory f WHERE f.root_id=e.root_id
                    AND f.lineage_observed_identity=d.identity)=1
              AND EXISTS(SELECT 1 FROM change_queue c JOIN queue_completion_ledger l ON l.job_id=c.id
                WHERE c.root_id=e.root_id AND c.relative_path=p.path AND c.id>e.observed_sequence AND c.id<=?2
                  AND c.kind='upsert' AND c.completed=1 AND c.origin='source_monitor'
                  AND NOT EXISTS(SELECT 1 FROM change_queue newer WHERE newer.root_id=c.root_id
                    AND newer.relative_path=c.relative_path AND newer.id>c.id))
            FROM selective_name_detached d JOIN selective_name_exception e ON e.id=d.exception_id
            LEFT JOIN temp.rectified_cycle_probe p ON p.side=0
              AND p.path=e.current_path||substr(d.relative_path,length(e.original_path)+1)
            WHERE d.exception_id=?1;
            """)
        defer {sqlite3_finalize(q)}
        guard sqlite3_bind_int64(q,1,candidate.id)==SQLITE_OK,sqlite3_bind_int64(q,2,throughID)==SQLITE_OK else {throw fail(db)}
        var rootSeen=false,matched=0
        var step=sqlite3_step(q)
        while step==SQLITE_ROW {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            let old=try string(q,0)
            guard sqlite3_column_int(q,1)==1,
                  exact(old,candidate.old) || Data(old.utf8).starts(with:Data((candidate.old+"/").utf8)) else {return false}
            if exact(old,candidate.old) {rootSeen=true}
            matched+=1
            step=sqlite3_step(q)
        }
        guard step==SQLITE_DONE else {throw fail(db)}
        guard rootSeen,matched==count,count>0,shouldContinue() else {return false}
        // No queue rows are retired. The copy worker must still revalidate
        // and publish the new object at the reused spelling normally.
        for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
            let column=table=="selective_name_exception" ? "id":"exception_id"
            let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
            defer {sqlite3_finalize(remove)}
            guard sqlite3_bind_int64(remove,1,candidate.id)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else {throw fail(db)}
        }
        return true
    }

    static func invalidMoveCandidates(_ db:OpaquePointer,root:String,source:String,target:String,throughID:Int64)throws->[InvalidMoveCandidate] {
        guard try installed(db),try restorationInstalled(db),try !rootUncertain(db,root:root) else {return []}
        let q=try prepare(db,"""
            SELECT e.id,e.original_path,e.current_path FROM selective_name_exception e
            WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=?3
              AND e.state='moved' AND e.identity IS NOT NULL AND e.observed_sequence IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND (EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.kind='delete'
                AND c.completed=0 AND c.id<=?4 AND (c.relative_path=e.original_path OR
                    (c.relative_path>=e.original_path||'/' AND c.relative_path<e.original_path||'0')))
                OR EXISTS(SELECT 1 FROM selective_retired_invalid r WHERE r.exception_id=e.id
                    AND r.path=e.original_path AND r.identity=e.identity))
            UNION ALL
            SELECT e.id,g.path,e.current_path FROM selective_name_exception e
            JOIN selective_name_guard g ON g.exception_id=e.id AND g.path<>e.original_path
            JOIN selective_retired_invalid r ON r.exception_id=e.id AND r.path=g.path AND r.identity=e.identity
            WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=?3
              AND e.state='returned' AND e.current_path=e.original_path AND e.identity IS NOT NULL
              AND e.observed_sequence IS NOT NULL AND e.observed_sequence<?4
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard other WHERE other.exception_id=e.id
                AND other.path<>e.original_path AND other.path<>g.path)
            ORDER BY 1;
            """)
        defer {sqlite3_finalize(q)}
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(target,3,q,db)
        guard sqlite3_bind_int64(q,4,throughID)==SQLITE_OK else {throw fail(db)}
        var result:[InvalidMoveCandidate]=[]
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            let old=try string(q,1),new=try string(q,2)
            // This fast path is deliberately limited to a rectified leaf
            // under the same compatible parent, not an arbitrary move.
            let oldParts=old.split(separator:"/"),newParts=new.split(separator:"/")
            if let leaf=oldParts.last,let fixed=newParts.last,
               !WindowsPathSafety.validRelativePath(old),WindowsPathSafety.validRelativePath(new),
               exact(oldParts.dropLast().joined(separator:"/"),newParts.dropLast().joined(separator:"/")),
               NameRectification.proposedName(String(leaf)).map({exact($0,String(fixed))})==true {
                result.append(.init(id:sqlite3_column_int64(q,0),old:old,new:new))
            }
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else {throw fail(db)}
        return result
    }

    /// Resolve only obsolete source-monitor DELETE jobs for an invalid
    /// original spelling after a complete, stable, exactly matching audit.
    /// This is queue retirement, NOT a filesystem deletion or an assertion
    /// that SMB can enumerate every literal name. Keep a literal-only veto.
    /// A visible legacy original, unrelated exception, uncertain publication,
    /// or newer event must leave the entire group untouched.
    static func retireAuditedInvalidMoves(_ db:OpaquePointer,root:String,source:String,target:String,
        sourceRows:[TrackedItem],targetRows:[TrackedItem],onlyExceptionID:Int64?=nil,
        throughID:Int64=Int64.max,streamedProof:((String)throws->Bool)?=nil,
        shouldContinue:()->Bool)throws->Int {
        guard try installed(db),try restorationInstalled(db),sqlite3_get_autocommit(db)==0,
              try !rootUncertain(db,root:root) else {return 0}
        let candidates=try prepare(db,"""
            SELECT e.id,e.original_path,e.current_path,e.observed_sequence
            FROM selective_name_exception e
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.current_path
                AND f.kind=e.kind AND f.lineage_observed_identity=e.identity
            WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=?3
              AND e.state='moved' AND e.identity IS NOT NULL AND e.observed_sequence IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.kind='upsert' AND c.completed=0);
            """)
        defer {sqlite3_finalize(candidates)}
        try bind(root,1,candidates,db);try bind(source,2,candidates,db);try bind(target,3,candidates,db)
        var entries:[(Int64,String,String,Int64)]=[]
        var rc=sqlite3_step(candidates)
        while rc==SQLITE_ROW {
            let old=try string(candidates,1),new=try string(candidates,2)
            let id=sqlite3_column_int64(candidates,0)
            if (onlyExceptionID==nil || onlyExceptionID==id),!WindowsPathSafety.validRelativePath(old),WindowsPathSafety.validRelativePath(new) {
                entries.append((id,old,new,sqlite3_column_int64(candidates,3)))
            }
            rc=sqlite3_step(candidates)
        }
        guard rc==SQLITE_DONE else {throw fail(db)}
        guard !entries.isEmpty else {return 0}
        // Both actual snapshots, not their folded comparison keys. A single
        // visible incompatible path is enough to defer this narrow repair.
        var live:[Data:TrackedItem]=[:],remote:[Data:TrackedItem]=[:]
        if streamedProof == nil {
            var validation=WindowsPathSafety.ComponentValidationCache()
            for row in sourceRows {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                guard validation.validPath(row.relativePath),live.updateValue(row,forKey:Data(row.relativePath.utf8))==nil else {return 0}
            }
            for row in targetRows {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                guard validation.validPath(row.relativePath),remote.updateValue(row,forKey:Data(row.relativePath.utf8))==nil else {return 0}
            }
            guard live.count==remote.count else {return 0}
            for (path,row) in live {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                guard let dst=remote[path],row.kind==dst.kind,
                      row.kind=="directory" || (row.kind=="file" && row.size==dst.size && abs(row.modifiedAt-dst.modifiedAt)<=2) else {return 0}
            }
        } else {
            // The caller has verified the full staged subtree and inventory
            // under this writer transaction. Never mix array and staged proof.
            guard onlyExceptionID != nil,sourceRows.isEmpty,targetRows.isEmpty else {return 0}
        }
        func matched(_ path:String)throws->Bool {
            if let streamedProof {return try streamedProof(path)}
            let key=Data(path.utf8)
            return live[key] != nil && remote[key] != nil
        }
        // A pre-binding initial observation can coexist with the bound move.
        // Accept only an inert twin of the same identity and literal path;
        // never merge independent identities, remount holds or other scopes.
        let twins=try prepare(db,"""
            SELECT other.id FROM selective_name_exception other
            JOIN selective_name_exception e ON e.id=?1
            WHERE other.id<>e.id AND other.root_id=e.root_id AND other.source_binding=e.source_binding
              AND other.target_binding='' AND other.identity=e.identity AND other.kind=e.kind
              AND other.original_path=e.original_path AND other.current_path=e.original_path
              AND other.state='incompatible'
              AND NOT EXISTS(SELECT 1 FROM selective_name_detached d WHERE d.exception_id=other.id)
              AND NOT EXISTS(SELECT 1 FROM selective_restore_proof p WHERE p.exception_id=other.id)
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=other.id)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=other.id AND g.path<>e.original_path);
            """)
        defer {sqlite3_finalize(twins)}
        let overlaps=try prepare(db,"""
            SELECT exception_id,path FROM selective_name_guard WHERE root_id=?1 AND
              (folded=?2 OR instr(folded,?2||'/')=1 OR instr(?2,folded||'/')=1
               OR folded=?3 OR instr(folded,?3||'/')=1 OR instr(?3,folded||'/')=1);
            """)
        defer {sqlite3_finalize(overlaps)}
        let pending=try prepare(db,"""
            SELECT q.id,q.relative_path,q.origin,
              EXISTS(SELECT 1 FROM change_queue other WHERE other.root_id=q.root_id AND other.relative_path=q.relative_path
                  AND other.id<>q.id AND (other.completed=0 OR other.id>q.id OR other.kind='upsert' AND other.completed=1)),
              EXISTS(SELECT 1 FROM mirror_attempts m WHERE m.job_id=q.id),
              EXISTS(SELECT 1 FROM retired_delete_evidence r WHERE r.job_id=q.id),
              EXISTS(SELECT 1 FROM publication_intents p WHERE p.root_id=q.root_id AND p.relative_path=q.relative_path),
              EXISTS(SELECT 1 FROM transfer_recovery p WHERE p.root_id=q.root_id AND p.relative_path=q.relative_path)
            FROM change_queue q
            WHERE q.root_id=?1 AND q.completed=0 AND q.kind='delete'
              AND (q.relative_path=?2 OR (q.relative_path>=?3 AND q.relative_path<?4));
            """)
        defer {sqlite3_finalize(pending)}
        let fresh=try prepare(db,"""
            SELECT 1 FROM change_queue q JOIN queue_completion_ledger l ON l.job_id=q.id
            WHERE q.root_id=?1 AND q.relative_path=?2 AND q.kind='upsert' AND q.completed=1
              AND q.id>?3 AND q.origin IN ('source_monitor','archive_audit')
              AND NOT EXISTS(SELECT 1 FROM change_queue later WHERE later.root_id=q.root_id
                AND later.relative_path=q.relative_path AND later.id>q.id);
            """)
        defer {sqlite3_finalize(fresh)}
        // A completely prevented DELETE set can leave an active exception.
        // Release it only after the same stable subtree proof, with an exact
        // retired-invalid root receipt, existing literal quarantine, no
        // pending old-prefix jobs and a current completed new-root upload.
        let prevented=try prepare(db,"""
            SELECT 1 FROM selective_name_exception e
            JOIN selective_retired_invalid r ON r.exception_id=e.id AND r.path=e.original_path AND r.identity=e.identity
            JOIN selective_smb_quarantine h ON h.root_id=e.root_id AND h.path=e.original_path
            WHERE e.id=?1
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0
                AND (c.relative_path=e.original_path OR
                  (c.relative_path>=e.original_path||'/' AND c.relative_path<e.original_path||'0')))
              AND EXISTS(SELECT 1 FROM change_queue c JOIN queue_completion_ledger l ON l.job_id=c.id
                WHERE c.root_id=e.root_id AND c.relative_path=e.current_path
                  AND c.id>e.observed_sequence AND c.id<=?2 AND c.completed=1 AND c.kind='upsert'
                  AND c.origin IN ('source_monitor','archive_audit')
                  AND NOT EXISTS(SELECT 1 FROM change_queue newer WHERE newer.root_id=c.root_id
                    AND newer.relative_path=c.relative_path AND newer.id>c.id));
            """)
        defer {sqlite3_finalize(prevented)}
        let quarantine=try prepare(db,"INSERT OR IGNORE INTO selective_smb_quarantine(root_id,path,folded) VALUES(?,?,?);")
        defer {sqlite3_finalize(quarantine)}
        let acknowledge=try prepare(db,"UPDATE change_queue SET completed=1 WHERE id=? AND completed=0 AND kind='delete' AND origin='source_monitor';")
        defer {sqlite3_finalize(acknowledge)}
        var retired=0
        for (id,old,new,floor) in entries {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            let oldKey=Data(old.utf8),newKey=Data(new.utf8)
            guard try matched(new),
                  !newKey.starts(with:oldKey+Data([47])),!oldKey.starts(with:newKey+Data([47])) else {continue}
            // No other guard can be removed or weakened by this transaction.
            var group=Set([id])
            sqlite3_reset(twins);sqlite3_clear_bindings(twins)
            guard sqlite3_bind_int64(twins,1,id)==SQLITE_OK else {throw fail(db)}
            rc=sqlite3_step(twins)
            while rc==SQLITE_ROW {group.insert(sqlite3_column_int64(twins,0));rc=sqlite3_step(twins)}
            guard rc==SQLITE_DONE else {throw fail(db)}
            guard group.count<=2 else {continue}
            sqlite3_reset(overlaps);sqlite3_clear_bindings(overlaps)
            try bind(root,1,overlaps,db);try bind(fold(old),2,overlaps,db);try bind(fold(new),3,overlaps,db)
            var safe=true
            rc=sqlite3_step(overlaps)
            while rc==SQLITE_ROW {
                let owner=sqlite3_column_int64(overlaps,0),path=try string(overlaps,1)
                if !group.contains(owner) || (!exact(path,old) && !exact(path,new)) {safe=false}
                rc=sqlite3_step(overlaps)
            }
            guard rc==SQLITE_DONE else {throw fail(db)}
            // Also forbid additional, non-overlapping historical spellings.
            let extra=try prepare(db,"SELECT 1 FROM selective_name_guard WHERE exception_id=?1 AND path<>?2 AND path<>?3 LIMIT 1;")
            defer {sqlite3_finalize(extra)}
            guard sqlite3_bind_int64(extra,1,id)==SQLITE_OK else {throw fail(db)}
            try bind(old,2,extra,db);try bind(new,3,extra,db)
            let extraResult=sqlite3_step(extra)
            guard extraResult==SQLITE_ROW || extraResult==SQLITE_DONE else {throw fail(db)}
            guard safe,extraResult==SQLITE_DONE else {continue}
            sqlite3_reset(pending);sqlite3_clear_bindings(pending)
            try bind(root,1,pending,db);try bind(old,2,pending,db);try bind(old+"/",3,pending,db);try bind(old+"0",4,pending,db)
            var jobs:[Int64]=[]
            rc=sqlite3_step(pending)
            while rc==SQLITE_ROW {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                let job=sqlite3_column_int64(pending,0),path=try string(pending,1),key=Data(path.utf8)
                let origin=try string(pending,2)
                if job<=floor || job>throughID || origin != "source_monitor" ||
                    (3...7).contains(where:{sqlite3_column_int(pending,Int32($0)) != 0}) ||
                    !(key==oldKey || key.starts(with:oldKey+Data([47]))) {
                    safe=false
                } else if let next=String(data:newKey+Data(key.dropFirst(oldKey.count)),encoding:.utf8),
                          try matched(next) {
                    sqlite3_reset(fresh);sqlite3_clear_bindings(fresh)
                    try bind(root,1,fresh,db);try bind(next,2,fresh,db)
                    guard sqlite3_bind_int64(fresh,3,floor)==SQLITE_OK else {throw fail(db)}
                    let found=sqlite3_step(fresh)
                    guard found==SQLITE_ROW || found==SQLITE_DONE else {throw fail(db)}
                    if found==SQLITE_ROW {jobs.append(job)} else {safe=false}
                } else {safe=false}
                rc=sqlite3_step(pending)
            }
            guard rc==SQLITE_DONE else {throw fail(db)}
            sqlite3_reset(fresh)
            guard safe else {continue}
            if jobs.isEmpty {
                // A zero-job release is only needed when the scanner proved
                // the new exact subtree and prevention already quarantined
                // the old spelling. It must not consume unknown history.
                guard streamedProof != nil else {continue}
                sqlite3_reset(prevented);sqlite3_clear_bindings(prevented)
                guard sqlite3_bind_int64(prevented,1,id)==SQLITE_OK,
                      sqlite3_bind_int64(prevented,2,throughID)==SQLITE_OK else {throw fail(db)}
                let proof=sqlite3_step(prevented)
                guard proof==SQLITE_ROW || proof==SQLITE_DONE else {throw fail(db)}
                guard proof==SQLITE_ROW else {continue}
            }
            // Preserve a durable literal-only veto, even on local targets.
            // A hidden or subsequently reappearing legacy object must not
            // become eligible for removal just because the queue was closed.
            sqlite3_reset(quarantine);sqlite3_clear_bindings(quarantine)
            try bind(root,1,quarantine,db);try bind(old,2,quarantine,db);try bind(fold(old),3,quarantine,db)
            guard sqlite3_step(quarantine)==SQLITE_DONE else {throw fail(db)}
            for job in jobs {
                guard shouldContinue() else {throw SeedVerificationError.cancelled}
                sqlite3_reset(acknowledge);sqlite3_clear_bindings(acknowledge)
                guard sqlite3_bind_int64(acknowledge,1,job)==SQLITE_OK,
                      sqlite3_step(acknowledge)==SQLITE_DONE,sqlite3_changes(db)==1 else {throw SourceNameLineageStore.Failure.stale}
                retired+=1
            }
            for owner in group.sorted() {
                for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                    let column=table=="selective_name_exception" ? "id":"exception_id"
                    let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                    defer {sqlite3_finalize(remove)}
                    guard sqlite3_bind_int64(remove,1,owner)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else {throw fail(db)}
                }
            }
        }
        return retired
    }


    /// A valid original has returned after a locally proven invalid excursion.
    /// This path releases ONLY the active veto; it neither deletes anything
    /// nor completes a DELETE. The literal quarantine survives. The caller
    /// has already staged and matched the exact current subtree on both sides
    /// and revalidated the same inventory/queue checkpoint in its transaction.
    static func releaseReturnedAfterCycle(_ db:OpaquePointer,root:String,source:String,target:String,
        candidate:InvalidMoveCandidate,throughID:Int64,matched:(String)throws->Bool,
        shouldContinue:()->Bool)throws->Bool {
        guard sqlite3_get_autocommit(db)==0,shouldContinue(),
              !WindowsPathSafety.validRelativePath(candidate.old),
              WindowsPathSafety.validRelativePath(candidate.new),
              try !rootUncertain(db,root:root) else {return false}
        let q=try prepare(db,"""
            SELECT e.observed_sequence FROM selective_name_exception e
            JOIN directory_bindings s ON s.root_id=e.root_id AND s.role='source' AND s.stamp=e.source_binding
            JOIN directory_bindings t ON t.root_id=e.root_id AND t.role='target' AND t.stamp=e.target_binding
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.original_path
                 AND f.kind=e.kind AND f.lineage_observed_identity=e.identity
            JOIN selective_retired_invalid r ON r.exception_id=e.id AND r.path=?5 AND r.identity=e.identity
            JOIN selective_smb_quarantine h ON h.root_id=e.root_id AND h.path=r.path
            WHERE e.id=?1 AND e.root_id=?2 AND e.source_binding=?3 AND e.target_binding=?4
              AND e.state='returned' AND e.original_path=?6 AND e.current_path=e.original_path
              AND e.observed_sequence IS NOT NULL AND e.observed_sequence<?7
              AND NOT EXISTS(SELECT 1 FROM selective_remount_hold h WHERE h.exception_id=e.id)
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=?5)
              AND EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path=?6)
              AND NOT EXISTS(SELECT 1 FROM selective_name_guard g WHERE g.exception_id=e.id AND g.path<>?5 AND g.path<>?6)
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other WHERE other.id<>e.id AND other.root_id=e.root_id AND other.identity=e.identity)
              AND NOT EXISTS(SELECT 1 FROM change_queue c WHERE c.root_id=e.root_id AND c.completed=0
                 AND (c.kind='upsert' OR c.relative_path=?5 OR instr(c.relative_path,?5||'/')=1
                    OR instr(?5,c.relative_path||'/')=1 OR c.relative_path=?6
                    OR instr(c.relative_path,?6||'/')=1 OR instr(?6,c.relative_path||'/')=1));
            """)
        defer {sqlite3_finalize(q)}
        guard sqlite3_bind_int64(q,1,candidate.id)==SQLITE_OK else {throw fail(db)}
        try bind(root,2,q,db);try bind(source,3,q,db);try bind(target,4,q,db)
        try bind(candidate.old,5,q,db);try bind(candidate.new,6,q,db)
        guard sqlite3_bind_int64(q,7,throughID)==SQLITE_OK else {throw fail(db)}
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw fail(db)}
        guard rc==SQLITE_ROW else {return false}
        let floor=sqlite3_column_int64(q,0)
        sqlite3_reset(q)
        let overlap=try prepare(db,"""
            SELECT 1 FROM selective_name_guard g WHERE g.root_id=?1 AND g.exception_id<>?2
              AND (g.folded=?3 OR instr(g.folded,?3||'/')=1 OR instr(?3,g.folded||'/')=1
                OR g.folded=?4 OR instr(g.folded,?4||'/')=1 OR instr(?4,g.folded||'/')=1) LIMIT 1;
            """)
        defer {sqlite3_finalize(overlap)}
        try bind(root,1,overlap,db)
        guard sqlite3_bind_int64(overlap,2,candidate.id)==SQLITE_OK else {throw fail(db)}
        try bind(fold(candidate.old),3,overlap,db);try bind(fold(candidate.new),4,overlap,db)
        let overlapRC=sqlite3_step(overlap)
        guard overlapRC==SQLITE_ROW || overlapRC==SQLITE_DONE else {throw fail(db)}
        guard overlapRC==SQLITE_DONE else {return false}
        // Every detached object must still be the same identity and have a
        // fresh completed compatible publication, never an old ledger entry.
        // No shortcuts based on a globally empty queue or historical receipts.
        let captured=try prepare(db,"""
            SELECT d.relative_path, f.relative_path IS NOT NULL AND d.identity IS NOT NULL
              AND f.lineage_observed_identity=d.identity AND f.kind=d.kind
              AND EXISTS(SELECT 1 FROM change_queue c JOIN queue_completion_ledger l ON l.job_id=c.id
                WHERE c.root_id=?2 AND c.relative_path=d.relative_path AND c.id>?3 AND c.id<=?4
                  AND c.kind='upsert' AND c.completed=1 AND c.origin='source_monitor'
                  AND NOT EXISTS(SELECT 1 FROM change_queue later WHERE later.root_id=c.root_id
                      AND later.relative_path=c.relative_path AND later.id>c.id))
            FROM selective_name_detached d LEFT JOIN file_inventory f
              ON f.root_id=?2 AND f.relative_path=d.relative_path WHERE d.exception_id=?1;
            """)
        defer {sqlite3_finalize(captured)}
        guard sqlite3_bind_int64(captured,1,candidate.id)==SQLITE_OK else {throw fail(db)}
        try bind(root,2,captured,db)
        guard sqlite3_bind_int64(captured,3,floor)==SQLITE_OK,sqlite3_bind_int64(captured,4,throughID)==SQLITE_OK else {throw fail(db)}
        var rootSeen=false
        var step=sqlite3_step(captured)
        while step==SQLITE_ROW {
            guard shouldContinue() else {throw SeedVerificationError.cancelled}
            let path=try string(captured,0)
            guard sqlite3_column_int(captured,1)==1,
                  (exact(path,candidate.new) || Data(path.utf8).starts(with:Data((candidate.new+"/").utf8))),
                  try matched(path) else {return false}
            if exact(path,candidate.new) {rootSeen=true}
            step=sqlite3_step(captured)
        }
        guard step==SQLITE_DONE else {throw fail(db)}
        guard rootSeen,shouldContinue() else {return false}
        for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
            let column=table=="selective_name_exception" ? "id":"exception_id"
            let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
            defer {sqlite3_finalize(remove)}
            guard sqlite3_bind_int64(remove,1,candidate.id)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else {throw fail(db)}
        }
        return true
    }

    static func resolveAuditedRestorations(_ db:OpaquePointer,root:String,
                    source:String,target:String,sourceRows:[TrackedItem],targetRows:[TrackedItem],
                    nativeTarget:Bool,shouldContinue:()->Bool)throws {
        guard try installed(db),try restorationInstalled(db),sqlite3_get_autocommit(db)==0,
              try !rootUncertain(db,root:root) else { return }
        // Caller proved a fully matching, current audit, no pending jobs
        // and same bindings. Require exact root identity in live inventory.
        // On SMB, only a returned original with recorded local-only
        // excursions may release its valid path; literal names quarantine.
        let q=try prepare(db,"""
            SELECT e.id,e.original_path,e.current_path FROM selective_name_exception e
            JOIN file_inventory f ON f.root_id=e.root_id AND f.relative_path=e.current_path
              AND f.lineage_observed_identity=e.identity AND f.kind=e.kind
            WHERE e.root_id=?1 AND e.source_binding=?2 AND e.target_binding=?3
              AND e.state IN ('returned','moved') AND e.identity IS NOT NULL
              AND NOT EXISTS(SELECT 1 FROM selective_name_exception other WHERE other.id<>e.id AND other.root_id=e.root_id AND other.identity=e.identity);
            """)
        defer { sqlite3_finalize(q) }
        try bind(root,1,q,db);try bind(source,2,q,db);try bind(target,3,q,db)
        var entries:[(Int64,String,String)]=[]
        var rc=sqlite3_step(q)
        while rc==SQLITE_ROW {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            entries.append((sqlite3_column_int64(q,0),try string(q,1),try string(q,2)))
            rc=sqlite3_step(q)
        }
        guard rc==SQLITE_DONE else { throw fail(db) }
        guard !entries.isEmpty else { return }
        let sourcePaths=Set(sourceRows.map{Data($0.relativePath.utf8)})
        let targetPaths=Set(targetRows.map{Data($0.relativePath.utf8)})
        let guards=try prepare(db,"""
            SELECT g.path,EXISTS(SELECT 1 FROM selective_retired_invalid i
                JOIN selective_name_exception e ON e.id=i.exception_id
                WHERE i.exception_id=g.exception_id AND i.path=g.path AND i.identity=e.identity)
            FROM selective_name_guard g WHERE g.exception_id=?;
            """)
        defer { sqlite3_finalize(guards) }
        let originalProof=try prepare(db,"""
            SELECT 1 FROM selective_restore_proof p
            JOIN selective_name_exception e ON e.id=p.exception_id
            JOIN change_queue c ON c.id=p.restore_job AND c.root_id=e.root_id AND c.relative_path=p.path
            WHERE p.exception_id=?1 AND p.path=e.original_path AND c.completed=1 AND c.kind='upsert';
            """)
        defer { sqlite3_finalize(originalProof) }
        let quarantine=try prepare(db,"INSERT OR IGNORE INTO selective_smb_quarantine(root_id,path,folded) VALUES(?,?,?);")
        defer { sqlite3_finalize(quarantine) }
        for (id,original,current) in entries {
            guard shouldContinue() else { throw SeedVerificationError.cancelled }
            guard WindowsPathSafety.validRelativePath(current),
                  sourcePaths.contains(Data(current.utf8)),targetPaths.contains(Data(current.utf8)) else { continue }
            if !nativeTarget && WindowsPathSafety.validRelativePath(original) {
                guard exact(original,current) else { continue }
                sqlite3_reset(originalProof);sqlite3_clear_bindings(originalProof)
                guard sqlite3_bind_int64(originalProof,1,id)==SQLITE_OK else { throw fail(db) }
                let proof=sqlite3_step(originalProof)
                guard proof==SQLITE_ROW || proof==SQLITE_DONE else { throw fail(db) }
                guard proof==SQLITE_ROW else { continue }
                sqlite3_reset(originalProof)
            }
            sqlite3_reset(guards);sqlite3_clear_bindings(guards)
            guard sqlite3_bind_int64(guards,1,id)==SQLITE_OK else { throw fail(db) }
            var safe=true
            var literalPaths:[String]=[]
            var step=sqlite3_step(guards)
            while step==SQLITE_ROW {
                let path=try string(guards,0)
                if !exact(path,current) {
                    let prefix=Data((path+"/").utf8),key=Data(path.utf8)
                    if sourcePaths.contains(key) || targetPaths.contains(key) ||
                       sourcePaths.contains(where:{$0.starts(with:prefix)}) ||
                       targetPaths.contains(where:{$0.starts(with:prefix)}) { safe=false }
                    if !nativeTarget {
                        if WindowsPathSafety.validRelativePath(path) || sqlite3_column_int(guards,1) != 1 {
                            safe=false
                        } else { literalPaths.append(path) }
                    }
                }
                step=sqlite3_step(guards)
            }
            guard step==SQLITE_DONE else { throw fail(db) }
            guard safe else { continue }
            // A hidden literal target name is NOT proved absent by SMB.
            // Retain a separate veto for literal incompatible deletion,
            // without blocking the verified compatible original forever.
            for path in literalPaths {
                sqlite3_reset(quarantine);sqlite3_clear_bindings(quarantine)
                try bind(root,1,quarantine,db);try bind(path,2,quarantine,db);try bind(fold(path),3,quarantine,db)
                guard sqlite3_step(quarantine)==SQLITE_DONE else { throw fail(db) }
            }
            // Independent exceptions retain their own vetoes.
            for table in ["selective_move_floor","selective_remount_hold","selective_retired_invalid","selective_restore_proof","selective_name_detached","selective_name_guard","selective_name_exception"] {
                let column=table=="selective_name_exception" ? "id":"exception_id"
                let remove=try prepare(db,"DELETE FROM "+table+" WHERE "+column+"=?;")
                defer { sqlite3_finalize(remove) }
                guard sqlite3_bind_int64(remove,1,id)==SQLITE_OK,sqlite3_step(remove)==SQLITE_DONE else { throw fail(db) }
            }
        }
    }

    static func hasExceptions(_ db:OpaquePointer,root:String?=nil)throws->Bool {
        guard try installed(db) else { return false }
        let q=try prepare(db,root == nil ? "SELECT 1 FROM selective_name_exception LIMIT 1;" :
            "SELECT 1 FROM selective_name_exception WHERE root_id=? LIMIT 1;")
        defer { sqlite3_finalize(q) }
        if let root { try bind(root,1,q,db) }
        let rc=sqlite3_step(q)
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else { throw fail(db) }
        return rc==SQLITE_ROW
    }

    /// Existing signed rollback takes a verified backup before this method.
    /// The predecessor cannot enforce our vetoes: conservatively quarantine
    /// all delete jobs in affected roots and latch mirror before discarding
    /// derived records in the working database. Backup retains the evidence.
    static func prepareRollback(_ db:OpaquePointer,allowProtectedDeletions:Bool)throws {
        guard try installed(db) else { return }
        guard sqlite3_get_autocommit(db)==0 else { throw SourceNameLineageStore.Failure.transactionRequired }
        try installRestorationProof(db)
        if try hasRollbackProtection(db) {
            guard allowProtectedDeletions else { throw ApplicationRollback.Failure("Eccezioni di rinomina ancora protette.") }
            try exec(db,"""
                CREATE TABLE IF NOT EXISTS rollback_protected_deletions(
                    job_id INTEGER PRIMARY KEY,root_id TEXT NOT NULL,relative_path TEXT NOT NULL,
                    kind TEXT NOT NULL,recorded_at REAL NOT NULL,original_completed INTEGER NOT NULL,
                    origin TEXT NOT NULL,archived_at REAL NOT NULL
                );
                INSERT INTO rollback_protected_deletions
                SELECT q.id,q.root_id,q.relative_path,q.kind,q.recorded_at,q.completed,q.origin,
                       (julianday('now')-2440587.5)*86400.0
                FROM change_queue q WHERE q.kind='delete'
                  AND (q.completed=0 OR EXISTS(SELECT 1 FROM retired_delete_evidence e WHERE e.job_id=q.id))
                  AND (EXISTS(SELECT 1 FROM selective_name_exception e WHERE e.root_id=q.root_id)
                       OR EXISTS(SELECT 1 FROM selective_smb_quarantine h WHERE h.root_id=q.root_id));
                DELETE FROM retired_delete_evidence WHERE job_id IN (SELECT job_id FROM rollback_protected_deletions);
                DELETE FROM blocked_name_jobs WHERE job_id IN (SELECT job_id FROM rollback_protected_deletions);
                DELETE FROM change_queue WHERE id IN (SELECT job_id FROM rollback_protected_deletions);
                INSERT OR IGNORE INTO mirror_safety_lock(singleton,reason)
                   VALUES(1,'Rollback: eccezioni rinomina conservate nel backup; cancellazioni sospese per verifica.');
                """)
        }
        try exec(db,"DROP TRIGGER IF EXISTS selective_invalid_job_removed; DROP TABLE IF EXISTS selective_move_floor; DROP TABLE IF EXISTS selective_remount_hold; DROP TABLE IF EXISTS selective_smb_quarantine; DROP TABLE IF EXISTS selective_retired_invalid; DROP TABLE IF EXISTS selective_clean_baseline; DROP TABLE IF EXISTS selective_restore_proof; DROP TABLE IF EXISTS selective_invalid_upload; DROP TABLE selective_name_detached; DROP TABLE selective_name_guard; DROP TABLE selective_name_exception; DROP INDEX idx_selective_live_identity;")
    }
}
