# MacSync v0.19.6

## Novità rispetto alla v0.19.5

- Corretto il caso in cui, dopo la rettifica dei nomi incompatibili nella sorgente, le eliminazioni obsolete potevano rimanere pendenti anche quando i vecchi percorsi non esistevano più.
- Riconciliazione mirata nello stesso ciclo di sincronizzazione quando le evidenze sono sufficienti, senza richiedere una verifica completa dell'archivio. Nei casi incerti restano attive le protezioni e la possibilità di verifica archivio.
- Elaborazione a blocchi anche per sottoalberi grandi, con annullamento e ripresa protetti.
- Aggiornato il ripristino alla v0.19.5, conservando la coda e le protezioni compatibili.

## Installazione e sicurezza

macOS 13 o successivo, Intel e Apple Silicon. Aggiornamento verificato tramite Sparkle; backup preventivo. Il pacchetto è universale e firmato ad hoc, non notarizzato Apple. ZIP e feed sono firmati Ed25519; checksum SHA-256 disponibili. Il rollback usa il pacchetto originale firmato v0.19.5.

## Limiti e collaudo

Validazione automatizzata locale e SMB su Samba montato in laboratorio, recupero dopo interruzione, aggiornamento, rollback, nuovo aggiornamento e rifiuto di archivi manomessi superati. Non equivalgono a collaudo sull'archivio produttivo Windows Server via VPN. Il limite precedente sulle rinomine che modificano soltanto maiuscole/minuscole su destinazioni case-insensitive non è dichiarato risolto. Eseguire il collaudo con dati di prova prima dell'uso operativo.
