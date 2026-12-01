# MacSync v0.19.8 — build 206

## Novità rispetto alla v0.19.7

- Rafforzamento della gestione delle rinomine successive, dei nomi incompatibili e del riutilizzo dei percorsi.
- Riconciliazione e protezioni negli spostamenti di cartelle tra sorgenti, inclusi i flussi fotografici.
- Controlli di identità e pubblicazione su SMB, anche in presenza di cache non aggiornata; le cancellazioni incerte restano protette.
- Rollback al pacchetto ufficiale firmato della v0.19.7.

## Installazione e sicurezza

macOS 13 o successivo, Intel e Apple Silicon. Applicazione universale firmata ad hoc, non notarizzata Apple. La pubblicazione richiede la firma Ed25519 del pacchetto ZIP e del feed Sparkle, verifica SHA-256 e provenienza CI. Il rollback richiede il pacchetto originale firmato della v0.19.7. Conservare una copia di sicurezza prima dell'uso operativo.

## Validazione e limiti

Pacchetto interno, build 206: workflow 46629330912, commit 44c616841ab7a7180ea607e1177a14927346d178. Compilazione universale, DMG, verifica del predecessore firmato e laboratorio Sparkle di aggiornamento, rollback e nuovo aggiornamento superati. Regressione finale 46625139456 superata; validazione SMB e locale effettuata attraverso più esecuzioni successive e verifiche mirate. Il benchmark di 1.000 elementi appartiene alla fase precedente delle correzioni, non a una nuova misura della build finale. I test automatizzati con Samba non equivalgono a un collaudo con Windows Server reale tramite VPN. Le rinomine che modificano soltanto maiuscole/minuscole su destinazioni case-insensitive non sono dichiarate risolte. Collaudare su dati di prova prima dell'uso operativo.
