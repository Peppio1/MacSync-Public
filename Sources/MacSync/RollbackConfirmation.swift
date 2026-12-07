import AppKit

/// The first click is a request for confirmation, never permission to
/// suspend work, create backups, download packages or launch a helper.
@MainActor
enum RollbackConfirmation {
    static func make(installed:String,previous:String)->NSAlert {
        let alert=NSAlert()
        alert.alertStyle = .warning
        alert.messageText="Confermi il ripristino di MacSync?"
        let protectedText = (installed=="0.19.9" && previous=="0.19.8") ||
            (installed=="0.19.8" && previous=="0.19.7") ||
            (installed=="0.19.7" && previous=="0.19.6") ||
            (installed=="0.19.6" && previous=="0.19.5")
            ? "Le operazioni in coda e le protezioni già registrate verranno conservate. "
            : "Eventuali cancellazioni ancora protette saranno conservate nel backup e archiviate fuori dalla coda attiva: non verranno rieseguite automaticamente dalla versione precedente. "
        alert.informativeText="Versione attuale: "+installed+"\nVersione da ripristinare: "+previous+"\n\nSolo dopo la conferma MacSync terminerà le attività, creerà un backup e verificherà il pacchetto firmato. Il database attuale verrà conservato. "+protectedText+"L’applicazione verrà chiusa e, al riavvio, copie automatiche e mirror resteranno disattivati.\n\nAnnulla per continuare a utilizzare la versione attuale."
        let cancel=alert.addButton(withTitle:"Annulla")
        let confirm=alert.addButton(withTitle:"Ripristina "+previous)
        // Escape cancels. Return cannot select the destructive action.
        cancel.keyEquivalent="\u{1b}"
        confirm.keyEquivalent=""
        return alert
    }
    static func isConfirmed(_ response:NSApplication.ModalResponse)->Bool {
        response == .alertSecondButtonReturn
    }
}
