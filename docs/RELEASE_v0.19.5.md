# MacSync v0.19.5

## Novità per l'utente

- Rettifica dei nomi incompatibili esclusivamente nelle sorgenti locali, senza rinominare direttamente sul server.
- Riconciliazione delle operazioni pendenti e delle vecchie denominazioni con controlli selettivi di sicurezza.
- Verifica archivio Quick e Intelligent: riduzione dei controlli ridondanti e conservazione delle protezioni delle copie e delle cancellazioni.
- Coda di sincronizzazione con percorsi suddivisi per sorgente, cartella e file.
- Conferma prima del ripristino alla versione 0.19.4, con backup preventivo e conservazione dell’archivio.

## Installazione e sicurezza

macOS 13 o successivo, Apple Silicon e Intel. Aggiornamento verificato tramite Sparkle. L'aggiornamento crea un backup preventivo; verificare le impostazioni e riabilitare le operazioni automatiche quando richiesto. Il ripristino alla 0.19.4 utilizza il pacchetto firmato originale.

## Limiti noti

Una rinomina che cambia soltanto maiuscole/minuscole può lasciare la vecchia grafia sulla destinazione case-insensitive e un'operazione pendente. Evitare tali rinomine fino alla correzione dedicata. I test di conservazione dei dati per questo caso sono riusciti. I test SMB sono stati svolti su Samba montato in laboratorio, non sull'archivio aziendale Windows Server 2016 via VPN.

La revisione grafica generale è rinviata; non sono incluse le modifiche di sola acquisizione delle schermate.
