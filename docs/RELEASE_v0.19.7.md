# MacSync v0.19.7 — build 205

## Novità rispetto alla v0.19.6

- Prevenzione delle eliminazioni inutili per elementi con nomi incompatibili quando le evidenze dimostrano che non sono stati pubblicati.
- Riconciliazione finale delle eliminazioni già soddisfatte nello stesso ciclo, senza una verifica archivio aggiuntiva nei casi verificati.
- Rilascio delle protezioni obsolete dopo la rettifica e il trasferimento verificato; le protezioni per percorsi letterali incerti e archivi preesistenti restano attive.
- Report diagnostico con conteggi distinti di copie ed eliminazioni pendenti, protezioni e quarantena, senza esportazione dei percorsi nel report anonimo.
- Rollback alla v0.19.6 con conservazione del database, della coda e delle protezioni compatibili. Le autorizzazioni per copie e mirror vengono disattivate al ripristino.

## Installazione e sicurezza

macOS 13 o successivo, Intel e Apple Silicon. Pacchetto universale firmato ad hoc, non notarizzato Apple. ZIP e feed firmati Ed25519; checksum SHA-256 disponibili. Aggiornamento tramite Sparkle e backup preventivo. Il rollback usa l'archivio originale firmato della v0.19.6.

## Validazione e limiti

Collaudi automatizzati locali e su SMB Samba montato, cinque ripetizioni FSEvents, riconciliazione nello stesso ciclo, protezioni mirror, disconnessione/rimontaggio, rollback con predecessore ufficiale e laboratorio Sparkle isolato superati. Benchmark locale di 1.000 elementi: prestazioni complessive sostanzialmente equivalenti alla v0.19.6 in questo campione. Non equivale a un collaudo con Windows Server e VPN reali. Il limite precedente sulle rinomine che modificano soltanto maiuscole/minuscole su destinazioni case-insensitive non è dichiarato risolto. Eseguire il collaudo su dati di prova prima dell'uso operativo.
