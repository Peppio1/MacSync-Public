# MacSync v0.19.5

## Novità per l'utente

- Nuovo sistema selettivo di gestione delle rinomine e dei nomi incompatibili.
- Migliorata la risoluzione delle operazioni pendenti, delle copie non necessarie e delle eliminazioni già soddisfatte.
- Rafforzate le protezioni durante le riconnessioni SMB e le verifiche archivio.
- Introdotta la manutenzione automatica e la compattazione protetta del database SQLite.
- Estesa la diagnostica con informazioni sulle dimensioni e sui conteggi del database.
- Migliorata la leggibilità dei percorsi nella coda e rafforzata la sicurezza del rollback.

## Installazione e sicurezza

macOS 13 o successivo, Apple Silicon e Intel. Aggiornamento verificato tramite Sparkle. L'aggiornamento crea un backup preventivo; verificare le impostazioni e riabilitare le operazioni automatiche quando richiesto. Il ripristino alla 0.19.4 utilizza il pacchetto firmato originale.

## Limiti noti

Una rinomina che cambia soltanto maiuscole/minuscole può lasciare la vecchia grafia sulla destinazione case-insensitive e un'operazione pendente. Evitare tali rinomine fino alla correzione dedicata. I test di conservazione dei dati per questo caso sono riusciti. I test SMB sono stati svolti su Samba montato in laboratorio, non sull'archivio aziendale Windows Server 2016 via VPN.

La revisione grafica generale è rinviata; non sono incluse le modifiche di sola acquisizione delle schermate.
