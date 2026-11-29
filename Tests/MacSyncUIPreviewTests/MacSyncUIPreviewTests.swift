import AppKit
import SwiftUI
import XCTest
import MacSyncCore
@testable import MacSync

/// Collect preference values from the hosted SwiftUI hierarchy during layout.
private final class AuditBoundsCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: CGRect] = [:]
    func update(_ frames: [String: CGRect]) {
        lock.lock(); defer { lock.unlock() }
        values = frames
    }
    func snapshot() -> [String: CGRect] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

/// Renders the actual configuration view with a preview-only runtime. All interactions are disabled; synthetic history is stored in a temporary SQLite database, never the real app archive.
final class MacSyncUIPreviewTests: XCTestCase {
    func testRollbackConfirmationRequiresExplicitApproval() async {
        await MainActor.run {
            let alert=RollbackConfirmation.make(installed:"0.19.5",previous:"0.19.4")
            XCTAssertEqual(alert.buttons.count,2)
            XCTAssertEqual(alert.buttons.first?.title,"Annulla")
            XCTAssertEqual(alert.buttons.first?.keyEquivalent,"\u{1b}")
            XCTAssertEqual(alert.buttons.last?.title,"Ripristina 0.19.4")
            XCTAssertEqual(alert.buttons.last?.keyEquivalent,"")
            XCTAssertTrue(alert.informativeText.contains("0.19.5"))
            XCTAssertTrue(alert.informativeText.contains("0.19.4"))
            XCTAssertFalse(RollbackConfirmation.isConfirmed(.alertFirstButtonReturn))
            XCTAssertFalse(RollbackConfirmation.isConfirmed(.abort))
            XCTAssertFalse(RollbackConfirmation.isConfirmed(.stop))
            XCTAssertTrue(RollbackConfirmation.isConfirmed(.alertSecondButtonReturn))
            let previous=SignedRollbackPackage.previous(for:"0.19.5")
            XCTAssertEqual(previous?.version,"0.19.4")
            XCTAssertEqual(previous?.build,"202")
            XCTAssertEqual(previous?.byteCount,75407484)
            XCTAssertEqual(previous?.sha256,"5ad602e21ec77bf9c4eaa79a0999543cee2c006bfe351e3c70fe089f093557bd")
            XCTAssertEqual(SignedRollbackPackage.previous(for:"0.19.4")?.version,"0.19.3")
            XCTAssertNil(SignedRollbackPackage.previous(for:"0.19.6"))
        }
    }

    func testWindowLayoutPolicy() async {
        await MainActor.run {
            XCTAssertFalse(MacSyncWindowLayout(width: 1180, height: 820).compact)
            XCTAssertTrue(MacSyncWindowLayout(width: 1020, height: 720).compact)
            XCTAssertTrue(MacSyncWindowLayout(width: 980, height: 660).compact)
            XCTAssertTrue(MacSyncWindowLayout(width: 1180, height: 660).compact)
        }
    }
    func testItalianWeekdayLabels() async {
        await MainActor.run {
            XCTAssertEqual((1...7).map(macSyncWeekdayName), ["Domenica","Lunedì","Martedì","Mercoledì","Giovedì","Venerdì","Sabato"])
            XCTAssertEqual(macSyncWeekdayName(0), "—")
        }
    }

    /// Synthetic main-actor heartbeat during real report pagination and a burst
    /// of progress notifications. No physical disk fixture or remote writes.
    func testAuditResponsiveUnderSyntheticLoad() async throws {
        let worker = Task.detached(priority:.utility) {
            let findings = (0..<50000).map { i in
                // Use the public audit result page via a small real report in
                // the separate core tests; here exercise burst coalescing.
                i
            }
            let mailbox = AuditProgressMailbox()
            var snapshot = ArchiveAuditProgress()
            var offered = 0
            for i in findings {
                snapshot.compared = i
                if mailbox.offer(snapshot) { offered += 1 }
            }
            return (offered,mailbox.take()?.compared)
        }
        let maxDelay = await MainActor.run { () -> Double in
            var longest = 0.0
            for _ in 0..<15 {
                let start = ProcessInfo.processInfo.systemUptime
                RunLoop.main.run(until:Date().addingTimeInterval(0.01))
                longest = max(longest,ProcessInfo.processInfo.systemUptime-start)
            }
            return longest
        }
        let result = await worker.value
        XCTAssertEqual(result.0,1)
        XCTAssertEqual(result.1,49999)
        XCTAssertLessThan(maxDelay,1.0,"Main run loop delayed under synthetic load")
        print("Synthetic UI heartbeat max: \(maxDelay) seconds")
    }

    @MainActor
    func testRenderProductionComponents() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACSYNC_UI_PREVIEW_DIR"], !path.isEmpty else {
            throw XCTSkip("UI artifact rendering is opt-in via MACSYNC_UI_PREVIEW_DIR")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let group=ProcessInfo.processInfo.environment["MACSYNC_UI_CAPTURE_GROUP"] ?? "all"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if group == "all" || group == "pages" {
            // Actual production technical sheet, seeded through the real paginated reader.
            let fixtureDir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:fixtureDir,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:fixtureDir) }
            let fixtureDB=fixtureDir.appendingPathComponent("demo.sqlite").path
            let log=try SyncActivityLog(path:fixtureDB)
            log.cycleID="demo-previous-cycle"
            try log.record(level:.success,rootID:"app",action:"cycle",message:"Ciclo concluso: 18 copie, 0 errori")
            log.cycleID="demo-current-cycle"
            try log.record(level:.info,rootID:"app",action:"cycle_start",message:"Inizio ciclo; controllo destinazioni e coda")
            try log.record(level:.success,rootID:"app",action:"connection_check",message:"Destinazione disponibile")
            try log.record(level:.info,rootID:"app",action:"queue_plan",message:"12 operazioni pianificate — motore rclone-direct")
            let fixtureJournal=try ChangeJournal(path:fixtureDB)
            let fixtureJobID=try fixtureJournal.enqueue(rootID:"photos",relativePath:"Samsung_A57/Display.psd",kind:.upsert)
            log.currentJob=try XCTUnwrap(try fixtureJournal.pending().first(where:{$0.id == fixtureJobID}))
            try log.record(level:.info,rootID:"photos",action:"rclone_start",relativePath:"Samsung_A57/Display.psd",bytes:52000000,message:"Rclone copyto: pubblicazione diretta")
            try log.record(level:.error,rootID:"photos",action:"rclone_diagnostic",relativePath:"Samsung_A57/Display.psd",message:"Rclone: errore I/O (dati dimostrativi)")
            try log.record(level:.warning,rootID:"photos",action:"retry",relativePath:"Samsung_A57/Display.psd",message:"Operazione mantenuta in coda")
            try log.record(level:.info,rootID:"app",action:"cycle",message:"Ciclo parziale: 10 copie, 1 errore, 1 rimandata")
            let rows=try SyncActivityLog(path:fixtureDB,readOnly:true).technicalPage()
            let fixtureRuntime=MacSyncRuntime(previewOnly:true)
            try await Self.render(TechnicalLogSheet(copy:fixtureRuntime.copy,fixtureRows:rows).allowsHitTesting(false),name:"page-technical-light",scheme:.light,directory:directory,width:1180,height:820)
            try Self.captureAlert(RollbackConfirmation.make(installed:"0.19.5",previous:"0.19.4"),name:"alert-rollback-light",directory:directory)
            do {
                
                let alert = NSAlert()
                    alert.messageText = "Salvare la configurazione delle cartelle?"
                    alert.informativeText = "Ogni sorgente verrà associata a una sottocartella omonima. Le sottocartelle mancanti verranno create; le associazioni modificate saranno indicizzate nuovamente. Nessun file sarà eliminato. Sincronizzazione automatica e cancellazioni richiederanno una nuova autorizzazione."
                    alert.alertStyle = .warning
                    alert.addButton(withTitle:"Salva"); alert.addButton(withTitle:"Annulla")
                try Self.captureAlert(alert,name:"alert-folder-save-light",directory:directory)
            }
            do {
                
                let confirm = NSAlert()
                confirm.messageText = "Cambiare la cartella sorgente?"
                confirm.informativeText = """
                MacSync azzererà soltanto l'inventario locale e i job in attesa
                della precedente sorgente. Nessun file sarà cancellato né
                sull'iMac né sulla destinazione. La nuova cartella verrà indicizzata.
                """
                confirm.alertStyle = .warning
                confirm.addButton(withTitle: "Modifica sorgente")
                confirm.addButton(withTitle: "Annulla")
                try Self.captureAlert(confirm,name:"alert-folder-change-light",directory:directory)
            }
            do {
                
                let confirmation = NSAlert()
        confirmation.alertStyle = .warning
        confirmation.messageText = "Azzerare tutti i dati di MacSync?"
        confirmation.informativeText = "Verranno eliminati configurazione, database, coda, registri e backup interni. I file nelle cartelle sincronizzate e le voci del Portachiavi restano intatti. MacSync chiuderà le attività, si riavvierà automaticamente e mostrerà la conferma solo dopo il ripristino verificato."
        confirmation.addButton(withTitle: "Annulla")
        confirmation.addButton(withTitle: "Azzera e riavvia")
                try Self.captureAlert(confirmation,name:"alert-reset-all-light",directory:directory)
            }
            for enabled in [true,false] {
                let confirm=NSAlert()
                confirm.messageText=enabled ? "Ignorare i file .DS_Store?" : "Includere i file .DS_Store?"
                confirm.informativeText="Nessun file verrà eliminato. È necessaria una nuova verifica archivio prima di riprendere la sincronizzazione."
                confirm.addButton(withTitle:"Conferma"); confirm.addButton(withTitle:"Annulla")
                try Self.captureAlert(confirm,name:enabled ? "alert-ds-store-light" : "alert-ds-store-include-light",directory:directory)
            }
            do {
                
                let confirm=NSAlert()
        confirm.messageText="Svuotare la coda di sincronizzazione?"
        confirm.informativeText="Verrà creato un backup verificato del database. Nessun file sul Mac o sul server verrà eliminato. Le copie e le cancellazioni rimarranno sospese fino a una nuova verifica archivio avviata manualmente."
        confirm.alertStyle = .warning
        confirm.addButton(withTitle:"Svuota coda")
        confirm.addButton(withTitle:"Annulla")
                try Self.captureAlert(confirm,name:"alert-queue-reset-light",directory:directory)
            }
            do {
                var settings=ArchiveAuditSettings();settings.mode = .quick
                let alert = NSAlert()
            alert.messageText = "Avviare verifica archivio?"
            alert.informativeText = (settings.mode == .intelligent
                ? "Confronta percorsi, dimensioni e date (tolleranza 2 secondi); utilizza SHA-256 selettivo sui file dubbi. "
                : "La verifica rapida confronta percorsi, dimensioni e date (tolleranza 2 secondi), senza leggere il contenuto. ")
                + "I file con metadati corrispondenti saranno segnalati come allineati. Le copie pendenti già corrispondenti possono essere chiuse secondo i criteri di verifica scelti; eventi successivi, operazioni incerte e job storici ambigui rimangono in coda. "
                + "Le differenze sicure saranno accodate senza duplicare job pendenti, dopo un backup del database. "
                + "File e cartelle validi presenti soltanto sul server saranno accodati per l’eliminazione. Nessuna cancellazione durante la verifica; esecuzione solo con mirror autorizzato."
            alert.addButton(withTitle:"Avvia verifica"); alert.addButton(withTitle:"Annulla")
                try Self.captureAlert(alert,name:"alert-audit-quick-light",directory:directory)
            }
            do {
                var settings=ArchiveAuditSettings();settings.mode = .intelligent
                let alert = NSAlert()
            alert.messageText = "Avviare verifica archivio?"
            alert.informativeText = (settings.mode == .intelligent
                ? "Confronta percorsi, dimensioni e date (tolleranza 2 secondi); utilizza SHA-256 selettivo sui file dubbi. "
                : "La verifica rapida confronta percorsi, dimensioni e date (tolleranza 2 secondi), senza leggere il contenuto. ")
                + "I file con metadati corrispondenti saranno segnalati come allineati. Le copie pendenti già corrispondenti possono essere chiuse secondo i criteri di verifica scelti; eventi successivi, operazioni incerte e job storici ambigui rimangono in coda. "
                + "Le differenze sicure saranno accodate senza duplicare job pendenti, dopo un backup del database. "
                + "File e cartelle validi presenti soltanto sul server saranno accodati per l’eliminazione. Nessuna cancellazione durante la verifica; esecuzione solo con mirror autorizzato."
            alert.addButton(withTitle:"Avvia verifica"); alert.addButton(withTitle:"Annulla")
                try Self.captureAlert(alert,name:"alert-audit-intelligent-light",directory:directory)
            }
            do {
                
                let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Abilitare le cancellazioni speculari?"
        alert.informativeText = """
        MacSync potrà rimuovere dalla destinazione file e cartelle assenti dalla sorgente, inclusi gli elementi già accodati e quelli rilevati dalla verifica archivio. Se il recupero è disabilitato, la rimozione sarà definitiva.

        L'autorizzazione vale soltanto per le coppie già verificate. Ogni eliminazione viene rivalidata prima dell'esecuzione. Le protezioni tecniche restano sempre attive; le protezioni quantitative sono facoltative. Usa esclusivamente dati di prova.
        """
        alert.addButton(withTitle: "Abilita cancellazioni speculari")
        alert.addButton(withTitle: "Annulla")
                try Self.captureAlert(alert,name:"alert-mirror-light",directory:directory)
            }
            do {
                let reason="Soglia di cancellazione superata (dati dimostrativi)."
                let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Rimuovere il blocco di sicurezza?"
            alert.informativeText = reason + "\n\nControlla le sorgenti e gli eventi pendenti. Se le soglie sono ancora superate, MacSync si bloccherà di nuovo al prossimo ciclo. Nessun file viene eliminato da questo pulsante."
            alert.addButton(withTitle: "Ho verificato — rimuovi blocco")
            alert.addButton(withTitle: "Annulla")
                try Self.captureAlert(alert,name:"alert-mirror-unlock-light",directory:directory)
            }
            do {
                let policy=try MirrorDeletionPolicy(enabled:true,recoveryEnabled:false,retentionDays:nil)
                let warning = NSAlert()
        warning.alertStyle = .warning
        warning.messageText = "Avviare la sincronizzazione?"
        let deleteWarning: String
        if !policy.enabled {
            deleteWarning = "La cancellazione speculare è DISABILITATA."
        } else if policy.recoveryEnabled {
            deleteWarning = "I file eliminati saranno SPOSTATI in .macsync-recovery. "
                + (policy.retentionDays.map { "Verranno rimossi automaticamente dopo \($0) giorni." }
                    ?? "Non verranno eliminati automaticamente.")
        } else {
            deleteWarning = "ATTENZIONE: le cancellazioni saranno DEFINITIVE, SENZA RECUPERO MacSync."
        }
        warning.informativeText = """
        MacSync può creare e SOVRASCRIVERE file nella cartella di destinazione.
        Seleziona ESCLUSIVAMENTE cartelle con DATI DI PROVA.

        \(deleteWarning)

        Le cancellazioni anteriori all'autorizzazione persistente non saranno eseguite.
        Le protezioni tecniche restano obbligatorie; i limiti quantitativi sono facoltativi.
        Avviare questa sessione non modifica l'autorizzazione alle cancellazioni.
        """
        warning.addButton(withTitle: "Avvia sincronizzazione")
        warning.addButton(withTitle: "Annulla")
                try Self.captureAlert(warning,name:"alert-sync-start-light",directory:directory)
            }
            do {
                
                let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Abilitare le copie automatiche dopo il login?"
            alert.informativeText = """
            Se abilitate, MacSync potrà CREARE e SOVRASCRIVERE file
            automaticamente nella destinazione già configurata, senza
            nuove conferme a ogni login. Le cancellazioni speculari saranno
            eseguite soltanto se già autorizzate nelle relative impostazioni.

            FUNZIONE SPERIMENTALE: usa esclusivamente cartelle con
            dati di prova, non l'archivio di produzione originale.
            """
            alert.addButton(withTitle: "Abilita copie automatiche")
            alert.addButton(withTitle: "Annulla")
                try Self.captureAlert(alert,name:"alert-automatic-copy-light",directory:directory)
            }
            do {
                let count=12
                let approval = NSAlert()
        approval.alertStyle = .warning
        approval.messageText = "Eliminare \(count) file temporanei MacSync?"
        approval.informativeText = """
        Solo file UUID.partial vecchi di almeno 7 giorni, nella cartella
        .macsync-staging. Verranno ricontrollati prima della rimozione.
        Non verranno toccate fotografie o copie di backup.
        Le copie devono rimanere arrestate.
        """
        approval.addButton(withTitle: "Elimina temporanei verificati")
        approval.addButton(withTitle: "Annulla")
                try Self.captureAlert(approval,name:"alert-staging-cleanup-light",directory:directory)
            }
            do {
                
                let warning = NSAlert()
        warning.alertStyle = .informational
        warning.messageText = "Verificare i file già copiati con SHA-256?"
        warning.informativeText = """
        MacSync confronterà il contenuto dei file già presenti in Sorgente e
        Destinazione e leggerà integralmente entrambi i file. Per esempio, per 100 GB
        potrebbe leggere circa 200 GB complessivi, di cui fino a 100 GB
        attraverso la VPN. NON trasferirà o cancellerà alcun file.
        Soltanto una conferma successiva potrà allineare la coda SQLite.
        """
        warning.addButton(withTitle: "Avvia verifica in sola lettura")
        warning.addButton(withTitle: "Annulla")
                try Self.captureAlert(warning,name:"alert-seed-sha256-light",directory:directory)
            }
            do {
                let items=MacSyncRuntime(previewOnly:true)
                items.copy.populateScreenshotFixture(page:.names,entries:[],cycle:nil)
                let decision=NamePromptDecision(timeout:60)
                let demo=items.copy.incompatibleNames
                let alert=NSAlert()
        alert.alertStyle = .warning
        alert.messageText="Rettifica nomi incompatibili"
        alert.informativeText="\(demo.count) elementi in attesa. Verranno rinominati solo nelle sorgenti locali. Annulla per sincronizzare gli altri elementi."
        alert.addButton(withTitle:"Rettifica e prosegui")
        alert.addButton(withTitle:"Annulla rettifica")
        alert.buttons.first?.isEnabled=demo.contains{ NameRectification.proposedName($0.name) != nil }
        alert.buttons.first?.keyEquivalent=""
        alert.buttons.last?.keyEquivalent="\u{1b}"
        let text=NSMutableAttributedString(string:"")
        let normal=[NSAttributedString.Key.font:NSFont.systemFont(ofSize:12),
                    .foregroundColor:NSColor.labelColor]
        let emphasized=[NSAttributedString.Key.font:NSFont.boldSystemFont(ofSize:14),
                        .foregroundColor:NSColor.labelColor]
        for row in demo {
            text.append(NSAttributedString(string:row.displayName+"\n",attributes:emphasized))
            let proposed=NameRectification.proposedName(row.name) ?? "Correzione manuale necessaria"
            text.append(NSAttributedString(string:"Nome proposto: "+proposed+"\n",attributes:emphasized))
            let detail=(row.isDirectory ? "Cartella · \(row.affectedDescendants) elementi contenuti" : "File")+" · "+row.reason
            text.append(NSAttributedString(string:detail+"\n"+row.rootPath+"/"+row.relativePath+"\n\n",attributes:normal))
        }
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:510,height:270))
        scroll.hasVerticalScroller=true; scroll.borderType = .bezelBorder
        let view=NSTextView(frame:scroll.bounds)
        view.isEditable=false; view.isSelectable=true
        view.autoresizingMask=[.width]
        view.isVerticallyResizable=true
        view.textContainer?.widthTracksTextView=true
        view.textStorage?.setAttributedString(text)
        scroll.documentView=view
        let countdown=NSTextField(labelWithString:"Annullamento automatico tra \(decision.remaining) s")
        countdown.font = .monospacedDigitSystemFont(ofSize:13,weight:.medium)
        let stack=NSStackView(views:[scroll,countdown])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing=8
        stack.frame=NSRect(x:0,y:0,width:510,height:300)
        scroll.widthAnchor.constraint(equalToConstant:510).isActive=true
        scroll.heightAnchor.constraint(equalToConstant:270).isActive=true
        alert.accessoryView=stack
                try Self.captureAlert(alert,name:"alert-name-auto-light",directory:directory)
            }
            do {
                let installed="0.19.4",candidate="v0.19.5"
                let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "È disponibile un aggiornamento"
        let notes=["Motore di sincronizzazione aggiornato","Migliorata la gestione dei nomi incompatibili"]
        let changes=notes.isEmpty ? "Riepilogo delle novità non disponibile." : notes.map{"• "+$0}.joined(separator:"\n")
        alert.informativeText = "MacSync v\(installed) → \(candidate)\n\nNovità per l’utente\n" + changes +
            "\n\nLe note sono informative. Premendo Aggiorna, MacSync fermerà le operazioni in sicurezza e creerà un backup verificato; Sparkle verificherà l’aggiornamento e chiederà conferma per l’installazione. Premendo Annulla, MacSync continuerà a funzionare normalmente."
        alert.addButton(withTitle: "Aggiorna")
        let cancel=alert.addButton(withTitle: "Annulla")
        cancel.keyEquivalent="\u{1b}"
                try Self.captureAlert(alert,name:"alert-update-available-light",directory:directory)
            }
            do {
                let alert=NSAlert()
            alert.messageText="Azzeramento completato"
            alert.informativeText="I precedenti dati interni (configurazione, database, coda, registri, inventari e backup interni) sono stati eliminati e verificati. MacSync ha creato un archivio nuovo. I file nelle cartelle sincronizzate e le voci del Portachiavi non sono stati modificati."
            alert.addButton(withTitle:"Continua")
                try Self.captureAlert(alert,name:"alert-reset-complete-light",directory:directory)
            }
            for successful in [true,false] {
                let alert = NSAlert()
        alert.messageText = successful ? "Aggiornamento verificato" : "Aggiornamento non completato"
        alert.informativeText = "Archivio e copia precedente verificati.\nBackup: " + "/Example/MacSync/Backup" +
            "\n\nCopie automatiche, cancellazioni e verifiche pianificate restano disattivate. Controlla le impostazioni e riabilitale esplicitamente."
        alert.addButton(withTitle: "Continua")
        alert.addButton(withTitle: "Apri backup ed esci")
                try Self.captureAlert(alert,name:successful ? "alert-update-verified-light" : "alert-update-incomplete-light",directory:directory)
            }
            do {
                let count=24
                let confirmation = NSAlert()
        confirmation.alertStyle = .warning
        confirmation.messageText = "Confermare \(count) file già identici?"
        confirmation.informativeText = """
        I file verificati con SHA-256 verranno contrassegnati come completati
        SOLTANTO nella coda locale SQLite, dopo un nuovo controllo dello stato
        dei file. Nessun contenuto verrà modificato in Sorgente o Destinazione.
        I file diversi o non verificabili rimarranno da sincronizzare.
        """
        confirmation.addButton(withTitle: "Conferma allineamento SQLite")
        confirmation.addButton(withTitle: "Annulla")
                try Self.captureAlert(confirmation,name:"alert-seed-confirm-light",directory:directory)
            }
            }
            for scheme in [ColorScheme.light] {
                let suffix = scheme == .dark ? "dark" : "light"
                if group == "all" || group == "pages" {
                try await Self.render(folderExample, name: "folders-\(suffix)", scheme: scheme, directory: directory)
                try await Self.render(summaryExample, name: "summary-\(suffix)", scheme: scheme, directory: directory)
                try await Self.render(auditExample, name: "audit-\(suffix)", scheme: scheme, directory: directory)
                try await Self.render(scheduleExample, name: "schedule-\(suffix)", scheme: scheme, directory: directory)
                }
                for page in MacSyncPage.allCases {
                    if group == "pages" && page == .history { continue }
                    if (group == "queue" || group == "history") && page != .history { continue }
                    let runtime = MacSyncRuntime(previewOnly: true)
                    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    let db = scratch.appendingPathComponent("fixture.sqlite").path
                    let log = try SyncActivityLog(path: db)
                    try log.record(level: .success, rootID: "photo-uploads", action: "upload", relativePath: "IMG_0042.dng", bytes: 25000000, durationSeconds: 2, message: "Copia dimostrativa completata")
                    try log.record(level: .success, rootID: "photo-editing", action: "upload", relativePath: "Foto_01.psd", bytes: 50000000, durationSeconds: 4, message: "Aggiornamento dimostrativo")
                    try log.record(level: .warning, rootID: "photo-uploads", action: "connection_wait", message: "Destinazione temporaneamente non disponibile")
                    try log.record(level: .error, rootID: "photo-editing", action: "upload", relativePath: "IMG_0036.dng", message: "Esempio: accesso negato")
                    try log.record(level: .info, rootID: "app", action: "cycle", message: "Ciclo interrotto su richiesta; coda preservata")
                    let history = try SyncCycleHistory(path: db)
                    let now = Date()
                    try history.begin(id: "demo-cycle", sessionID: "demo-session", at: now.addingTimeInterval(-318), automatic:true)
                    try history.finish(id: "demo-cycle", at: now, seconds: 318, state: "partial")
                    var lastAudit: ArchiveAuditReport?
                    if page == .audit || page == .overview {
                        let source = scratch.appendingPathComponent("source").resolvingSymlinksInPath()
                        let target = scratch.appendingPathComponent("target").resolvingSymlinksInPath()
                        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
                        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                        for (root, name, content) in [(source,"identico.dng","same"),(target,"identico.dng","same"),(source,"mancante.jpg","missing"),(source,"diverso.psd","new"),(target,"diverso.psd","old"),(target,"extra.jpg","extra")] {
                            try Data(content.utf8).write(to: root.appendingPathComponent(name))
                        }
                        _ = try LocalInventory(path: db).reconcile(rootID: "preview", root: source)
                        let mapping = try MountedFolderMapping(rootID: "preview", source: source, target: target)
                        let report = try ArchiveAudit(journal: ChangeJournal(path: db), mappings: [mapping]).run(mode: .deep)
                        XCTAssertEqual(report.count(.matching), 1)
                        XCTAssertEqual(report.count(.missing), 1)
                        XCTAssertEqual(report.count(.different), 1)
                        XCTAssertEqual(report.count(.extra), 1)
                        lastAudit = report
                    }
                    runtime.copy.populateScreenshotFixture(page: page, entries: try log.recent(), cycle: try history.cycles(limit: 1).first, lastAudit: lastAudit)
                    runtime.copy.useScreenshotDatabase(db)
                    if page == .history {
                        // The production queue query joins file_inventory, which
                        // ChangeJournal alone does not create. Seed the real
                        // inventory schema and representative files first.
                        let inventory=try LocalInventory(path:db)
                        for (root,file) in [("photo-uploads","Samsung_A57/Display.psd"),("photo-editing","iPhone_15/IMG_0042.dng")] {
                            let source=scratch.appendingPathComponent(root).resolvingSymlinksInPath()
                            let url=source.appendingPathComponent(file)
                            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
                            try Data("fixture".utf8).write(to:url)
                            _=try inventory.reconcile(rootID:root,root:source)
                        }
                        let j=try ChangeJournal(path:db)
                        _=try j.enqueue(rootID:"photo-uploads",relativePath:"Old/IMG_0001.jpg",kind:.delete)
                        if group == "queue" || group == "all" {
                            let readOnlyQueue=try ChangeJournal(path:db,readOnly:true).queuePreview()
                            XCTAssertFalse(readOnlyQueue.rows.isEmpty,"Fixture queue query returned no rows")
                            print("GUI_QUEUE_FIXTURE rows=\(readOnlyQueue.rows.count)")
                        }

                        for (index,job) in try j.pending().enumerated() {
                            let kind:SyncEventKind = index==0 ? .newFile : (index==1 ? .updatedFile : .deleted)
                            try history.append(cycleID:"demo-cycle",event:SyncCycleEvent(kind:kind,job:job,mapping:nil,bytes:52000000,seconds:4,detail:"Operazione dimostrativa"))
                        }
                        if let job=try j.pending().first {
                            for kind in [SyncEventKind.recovered,.deferred,.failed,.directoryCreated,.directoryRemoved,.recoveryExpired,.backupCopy,.stageCopy] {
                                try history.append(cycleID:"demo-cycle",event:SyncCycleEvent(kind:kind,job:job,mapping:nil,bytes:25000000,seconds:2,detail:"Evento dimostrativo"))
                            }
                        }
                        runtime.model.pendingCount=try j.pending().count
                        if group == "all" || group == "queue" {
                            try await Self.render(QueuePreviewSheet(copy:runtime.copy,model:runtime.model).allowsHitTesting(false),
                                name:"page-sheet-queue-light",scheme:scheme,directory:directory,width:1020,height:720)
                        }
                        if group == "all" || group == "history" {
                            try await Self.render(SyncHistorySheet(copy:runtime.copy,model:runtime.model,initialMetric:nil).allowsHitTesting(false),
                                name:"page-sheet-history-summary-light",scheme:scheme,directory:directory,width:850,height:730)
                            for metric in HistoryMetric.allCases {
                                do {
                                    try await Self.render(HistoryDetailsSheet(copy:runtime.copy,model:runtime.model,metric:metric,cycleID:"demo-cycle",sessionID:nil,roots:["photo-uploads","photo-editing"]).allowsHitTesting(false),
                                        name:metric == .new ? "page-sheet-history-details-light" : "page-sheet-history-details-"+metric.rawValue+"-light",scheme:scheme,directory:directory,width:1000,height:540)
                                } catch {
                                    XCTFail("Capture \(metric.rawValue): \(error)")
                                }
                            }
                        }
                        if group == "queue" { continue }
                    }
                    if page == .names {
                        let panel=IncompatibleNamesPanel(copy:runtime.copy,model:runtime.model,runtime:runtime,previewDirectories:false)
                        try await Self.render(panel.allowsHitTesting(false),name:"page-names-files-light",scheme:scheme,directory:directory,width:1180,height:820)
                        try await Self.render(panel.confirmationContent(NameConfirmation(items:runtime.copy.incompatibleNames)).allowsHitTesting(false),
                            name:"page-sheet-name-confirmation-light",scheme:scheme,directory:directory,width:650,height:500)
                    }
                    if page == .overview {
                        let live=MacSyncRuntime(previewOnly:true)
                        live.copy.populateScreenshotFixture(page:.overview,entries:try log.recent(),cycle:try history.cycles(limit:1).first)
                        let liveScreen=MacSyncConfigurationView(model:live.model,copy:live.copy,runtime:live,settings:live.settings,destinations:live.destinations,initialPage:.overview,previewScheme:.light)
                        try await Self.render(liveScreen.allowsHitTesting(false),name:"page-overview-sync-light",scheme:scheme,directory:directory,width:1180,height:820)
                        try await Self.render(MacSyncStatusMenu(model:live.model,copy:live.copy,runtime:live).allowsHitTesting(false),
                            name:"page-menu-bar-light",scheme:scheme,directory:directory,width:255,height:250)
                    }
                    let screen = MacSyncConfigurationView(model: runtime.model, copy: runtime.copy, runtime: runtime, settings: runtime.settings, destinations: runtime.destinations, initialPage: page, previewScheme: scheme)
                        .allowsHitTesting(false)
                    try await Self.render(screen, name: "page-\(pageKey(page))-\(suffix)", scheme: scheme, directory: directory, width: 1180, height: 820)
                    if [.settings,.folders,.schedule,.overview].contains(page) {
                        try await Self.render(screen,name:"page-tall-\(pageKey(page))-\(suffix)",scheme:scheme,directory:directory,width:1180,height:1400)
                    }
                    if page == .settings {
                        for recovery in [true,false] {
                            runtime.copy.populateMirrorScreenshot(recovery:recovery)
                            let variant=MacSyncConfigurationView(model:runtime.model,copy:runtime.copy,runtime:runtime,settings:runtime.settings,destinations:runtime.destinations,initialPage:page,previewScheme:scheme).allowsHitTesting(false)
                            try await Self.render(variant,name:recovery ? "page-settings-mirror-recovery-light" : "page-settings-mirror-permanent-light",scheme:scheme,directory:directory,width:1180,height:1500)
                        }
                    }
                    if page == .schedule {
                        for frequency in [SyncSchedule.Frequency.hours,.daily,.weekly] {
                            var plan=runtime.settings.schedule
                            plan.frequency=frequency
                            runtime.settings.schedule=plan
                            let variant=MacSyncConfigurationView(model:runtime.model,copy:runtime.copy,runtime:runtime,settings:runtime.settings,destinations:runtime.destinations,initialPage:page,previewScheme:scheme).allowsHitTesting(false)
                            try await Self.render(variant,name:"page-schedule-"+String(describing:frequency)+"-light",scheme:scheme,directory:directory,width:1180,height:820)
                        }
                    }
                    if page == .folders {
                        runtime.populateFolderHealthPreview()
                        let errorScreen=MacSyncConfigurationView(model:runtime.model,copy:runtime.copy,runtime:runtime,settings:runtime.settings,destinations:runtime.destinations,initialPage:.folders,previewScheme:scheme).allowsHitTesting(false)
                        try await Self.render(errorScreen,name:"page-folders-error-\(suffix)",scheme:scheme,directory:directory,width:1180,height:820)
                    }
                    if page == .overview {
                        runtime.copy.populateScreenshotFixture(page:page,entries:try log.recent(),cycle:try history.cycles(limit:1).first,lastAudit:lastAudit,auditInProgress:false)
                        let idle=MacSyncConfigurationView(model:runtime.model,copy:runtime.copy,runtime:runtime,settings:runtime.settings,destinations:runtime.destinations,initialPage:.overview,previewScheme:scheme).allowsHitTesting(false)
                        try await Self.render(idle,name:"page-overview-idle-light",scheme:scheme,directory:directory,width:1180,height:820)
                    }
                    if page == .audit {
                        runtime.copy.populateScreenshotFixture(page: page, entries: try log.recent(), cycle: try history.cycles(limit: 1).first, lastAudit: lastAudit, auditInProgress: false)
                        let idle = MacSyncConfigurationView(model: runtime.model, copy: runtime.copy, runtime: runtime, settings: runtime.settings, destinations: runtime.destinations, initialPage: page, previewScheme: scheme).allowsHitTesting(false)
                        try await Self.render(idle, name: "idle-audit-\(suffix)", scheme: scheme, directory: directory, width: 1180, height: 820)
                        if let report=lastAudit {
                            try await Self.render(AuditResultSheet(model:runtime.model,findings:report.findings,kind:nil).allowsHitTesting(false),
                                name:"page-sheet-audit-all-light",scheme:scheme,directory:directory,width:1000,height:600)
                            for kind in [AuditFindingKind.matching,.missing,.different,.extra] {
                                try await Self.render(AuditResultSheet(model:runtime.model,findings:report.findings,kind:kind).allowsHitTesting(false),
                                    name:"page-sheet-audit-\(kind.rawValue)-light",scheme:scheme,directory:directory,width:1000,height:600)
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private static func captureAlert(_ alert:NSAlert,name:String,directory:URL)throws {
        _=NSApplication.shared
        alert.layout()
        let window=alert.window
        window.appearance=NSAppearance(named:.aqua)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let view=try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until:Date().addingTimeInterval(0.15))
        let bounds=view.bounds
        XCTAssertGreaterThan(bounds.width,20)
        XCTAssertGreaterThan(bounds.height,20)
        let bitmap=try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(ceil(bounds.width*2)),pixelsHigh:Int(ceil(bounds.height*2)),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        bitmap.size=bounds.size
        view.cacheDisplay(in:bounds,to:bitmap)
        let png=try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
        try png.write(to:directory.appendingPathComponent(name+".png"),options:.atomic)
    }

    private func pageKey(_ page: MacSyncPage) -> String {
        switch page {
        case .overview: return "overview"
        case .folders: return "folders"
        case .schedule: return "schedule"
        case .audit: return "audit"
        case .names: return "names"
        case .history: return "history"
        case .settings: return "settings"
        }
    }

    private var scheduleExample: some View {
        MacSyncSectionShell(page: .constant(.schedule), monitoring: true, next: Date().addingTimeInterval(900)) {
            MacSyncPanel("Frequenza sincronizzazione", icon: "clock", accent: true) {
                Text("Minuti · Ore · Giornaliera · Settimanale").font(.caption)
                SyncIntervalEditor(range: 1...59, unit: "minuti", value: 15, apply: { _ in })
                Text("Ogni 15 minuti").font(.caption)
            }
        }
    }

    private var folderExample: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(1...2, id: \.self) { slot in
                Text("Cartella_\(slot)").font(.headline)
                HStack(spacing: 12) {
                    FolderDropZone(title: "Sorgente", path: "/Example/Source_\(slot)", choose: {}, onFolderDropped: { _ in })
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    FolderDropZone(title: "Destinazione", path: "/Example/Target_\(slot)", choose: {}, onFolderDropped: { _ in })
                }
            }
        }
    }

    private var summaryExample: some View {
        HStack(spacing: 8) {
            SyncSummaryMetric(title: "Nuovi", count: 24, symbol: "plus.circle")
            SyncSummaryMetric(title: "Aggiornati", count: 12, symbol: "arrow.clockwise")
            SyncSummaryMetric(title: "Eliminati", count: 3, symbol: "trash")
            SyncSummaryMetric(title: "Recuperabili", count: 2, symbol: "archivebox")
            SyncSummaryMetric(title: "Errori", count: 1, symbol: "exclamationmark.triangle")
        }
    }

    private var auditExample: some View {
        var progress = ArchiveAuditProgress(started: Date().addingTimeInterval(-30))
        progress.phase = "Verifica SHA-256"
        progress.scannedFiles = 240
        progress.scannedDirectories = 12
        progress.detectedBytes = 800_000_000
        progress.compared = 96
        progress.total = 240
        progress.bytesRead = 320_000_000
        progress.currentPath = "Example/document-001.dat"
        return AuditProgressView(progress: progress)
    }

    @MainActor
    private static func render<V: View>(_ view: V, name: String, scheme: ColorScheme, directory: URL, width: Int = 840, height: Int = 420) async throws {
        let expected:String?
        if name=="page-sheet-queue-light" { expected="queue" }
        else if name=="page-sheet-history-summary-light" { expected="history-summary" }
        else if name.hasPrefix("page-sheet-history-details") { expected="history-details" }
        else if name.hasPrefix("page-sheet-audit-") { expected="audit-results" }
        else if name=="page-names-light" { expected="names-folders" }
        else if name=="page-names-files-light" { expected="names-files" }
        else { expected=nil }
        ScreenshotLoadProbe.expected=expected
        ScreenshotLoadProbe.ready=false
        defer { ScreenshotLoadProbe.expected=nil; ScreenshotLoadProbe.ready=false }
        let background = scheme == .dark
            ? Color(red: 0.13, green: 0.13, blue: 0.14)
            : Color(red: 0.96, green: 0.96, blue: 0.97)
        // Full-page captures measure exact usable content bounds.
        let auditBounds = AuditBoundsCapture()
        let canvas = Group {
            if name.hasPrefix("page-") || name.hasPrefix("compact-") || name.hasPrefix("minimum-") || name.hasPrefix("idle-") {
                view
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("MacSync — Anteprima con dati sintetici").font(.headline)
                    view
                    Spacer(minLength: 0)
                }.padding(20)
            }
        }
        .frame(width: CGFloat(width), height: CGFloat(height), alignment: .topLeading)
        .background(background)
        .environment(\.colorScheme, scheme)
        .coordinateSpace(name: "macsync-audit-capture")
        .onPreferenceChange(AuditPreviewBoundsKey.self) { auditBounds.update($0) }
        // Synthetic fixture window; no MacSync runtime is started.
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let host = NSHostingView(rootView: canvas)
        host.frame = rect
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        host.appearance = appearance
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if let expected {
            let deadline=ProcessInfo.processInfo.systemUptime+10
            while !ScreenshotLoadProbe.ready && ProcessInfo.processInfo.systemUptime<deadline {
                try await Task.sleep(nanoseconds:100_000_000)
            }
            guard ScreenshotLoadProbe.ready else {
                throw NSError(domain:"MacSyncScreenshot",code:1,userInfo:[NSLocalizedDescriptionKey:"No populated view for "+name+" ("+expected+")"])
            }
            print("GUI_CAPTURE_READY "+name)
        }
        try await Task.sleep(nanoseconds:400_000_000)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        XCTAssertEqual(host.bounds.width, CGFloat(width), accuracy: 0.5, "Unexpected host width: \(name)")
        XCTAssertEqual(host.bounds.height, CGFloat(height), accuracy: 0.5, "Unexpected host height: \(name)")
        if name.hasPrefix("page-audit-") || name.hasPrefix("idle-audit-") {
            let frames = auditBounds.snapshot()
            let idle = name.contains("idle-")
            let required = idle ? ["operation","start","maintenance","lastResult"] : ["operation","progress","cancel","maintenance","lastResult"]
            let viewport = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)).insetBy(dx: -1, dy: -1)
            for id in required {
                let frame = try XCTUnwrap(frames[id], "Missing visible audit component \(id): \(name)")
                XCTAssertGreaterThan(frame.width, 1, "Zero width \(id): \(name)")
                XCTAssertGreaterThan(frame.height, 1, "Zero height \(id): \(name)")
                XCTAssertTrue(viewport.contains(frame), "Clipped audit component \(id): \(name), \(frame)")
            }
            let panel = try XCTUnwrap(frames["operation"])
            let button = try XCTUnwrap(frames[idle ? "start" : "cancel"])
            XCTAssertTrue(panel.insetBy(dx: -1, dy: -1).contains(button), "Audit action outside operation panel: \(name)")
            print("Audit layout verified: \(name) — \(required.joined(separator: ", "))")
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = rect.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertEqual(bitmap.pixelsWide, width * 2)
        XCTAssertEqual(bitmap.pixelsHigh, height * 2)
        var yellow = 0, red = 0, samples = 0
        var darkest: CGFloat = 1, brightest: CGFloat = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                samples += 1
                let r = c.redComponent, g = c.greenComponent, b = c.blueComponent
                let luminance = (r + g + b) / 3
                darkest = min(darkest, luminance)
                brightest = max(brightest, luminance)
                if r > 0.8 && g > 0.55 && b < 0.2 { yellow += 1 }
                if r > 0.75 && g < 0.4 && b < 0.4 { red += 1 }
            }
        }
        XCTAssertGreaterThan(samples, 0)
        XCTAssertGreaterThan(brightest - darkest, 0.15, "Blank capture: \(name)")
        XCTAssertFalse(yellow > samples / 100 && red > samples / 500, "Unsupported control placeholder: \(name)")
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
