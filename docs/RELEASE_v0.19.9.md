# MacSync v0.19.9 — build 207

## Novità rispetto alla v0.19.8

- Correzione del blocco MirrorDeletionFailure [4] riprodotto dopo rimontaggio SMB della stessa destinazione. Il solo cambio dell'identificativo tecnico locale del dispositivo è gestito quando volume, percorso, inode, identità persistente e sorgente restano verificati.
- Continuità delle copie nel caso circoscritto di cutoff delle eliminazioni obsoleto nello stesso database, con identità verificate e senza blocchi generali di sicurezza. Le eliminazioni restano in coda durante il ciclo di sole copie.
- Descrizione più esplicita degli errori mirror; aggiornamento del prossimo ciclo e indicazione della data quando diversa da oggi.
- Rollback al pacchetto ufficiale firmato v0.19.8 build 206, senza modifica della struttura persistente del database.

## Installazione e sicurezza

macOS 13 o successivo, Intel e Apple Silicon. Applicazione universale con firma ad hoc, non notarizzata Apple. La pubblicazione è subordinata alla verifica del pacchetto interno, del rollback firmato, della firma Ed25519 del ZIP e del feed Sparkle, degli SHA-256 e della provenienza CI. Conservare una copia di sicurezza e collaudare su dati di prova.

## Validazione e limiti

- Riproduzione dell'anomalia: workflow 47784689955, incluso rimontaggio SMB reale in laboratorio.
- Correzione e continuità: workflow 47786418547 e 47798436944; il secondo ha superato 123 test nella prima modalità e il test selettivo separato.
- Regressioni finali: workflow 47801697862, commit 7d2e129fcfc3dfeb6021243f9f5992bb80c87251. 288 test core e 21 aggiornamenti, 67 locali, 53 SMB e 5 UI; 12 test opzionali saltati in questa esecuzione.
- Benchmark e stress test: workflow 47801020023, quattro test superati su branch di prova con lo stesso motore prima della modifica di presentazione dell'orario. Archivio locale da 200.002 elementi e fixture diagnostica sintetica da 608.078 record di protezione; 4.800 rettifiche di prova. Il picco RSS cumulativo di 5,74 GiB durante numerose verifiche complete consecutive non dimostra una perdita di memoria. Le protezioni del database reale non sono state modificate né eliminate.
- Pacchetto interno candidato: commit c51febb4887242564004adc4ba3d2da030fe6886, workflow 47827290886. Compilazione universale, DMG, laboratorio Sparkle e rollback reale al predecessore firmato completati con successo. Artefatto CI 16065650707, SHA-256 ed51b93bf5d25c147d854f30cf2dd63048780f6d60bc3f33d889462b267b951f. Pubblicazione subordinata alla verifica indipendente dell'artefatto esatto e alla firma di produzione.

I test Samba non equivalgono a un collaudo con l'iMac e Windows Server effettivi via VPN. Non sono dichiarate risolte le rinomine che differiscono solo per maiuscole/minuscole su destinazioni case-insensitive, né la causa dell'accumulo delle protezioni del database operativo. Non sono state introdotte nuove scansioni complete ad ogni ciclo.
