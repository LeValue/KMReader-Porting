# Gestione remota Komga da KMReader

Gli amministratori possono aggiungere volumi, modificare metadati e copertine
ed eliminare file dal server. Il caricamento rifiuta i duplicati.
Le funzioni richiedono un account amministratore Komga e una connessione attiva.
I metadati utilizzano l'editor già presente, compresi i blocchi dei campi e il
controllo di modifiche concorrenti. Le modifiche riguardano il catalogo Komga;
non riscrivono il contenuto dei file EPUB/PDF/archivio originali.

## Nell'app

- **Gestione libreria → Aggiungi a Komga**: scegli libreria, cartella della
  serie e file EPUB/PDF/CBZ/CBR. La cartella può essere nuova o già esistente,
  anche annidata (per esempio `Marvel/X-Men`), sempre relativa alla libreria.
  Il nome del file deve essere nuovo: un duplicato viene rifiutato.
- Nella scheda di un volume o serie, **Gestisci su Komga** permette di modificare
  le informazioni e scegliere una copertina JPG/PNG/WebP (massimo 20 MB).
- Per un volume, **Elimina da Komga** chiede conferma e richiede al server di
  eliminare il file originale, per tutti gli utenti. L'operazione non è una
  rimozione dalla sola cache locale. Il task Komga è asincrono.
- Dopo un'interruzione usa **Verifica esito caricamento**. L'identificatore
  dell'operazione rimane salvato per quell'account anche dopo la riapertura.
  Per riprovare seleziona lo stesso file. Non viene ripetuto automaticamente
  un caricamento dal risultato incerto.
- “File caricato” indica che i byte sono stati verificati e pubblicati sul
  filesystem. La scansione/analisi Komga deve ancora terminare prima che il
  contenuto compaia nel catalogo. Se la richiesta di scansione fallisce,
  **Scansiona libreria** la ripete senza reinviare il file.

## Account e protezione sul server

Questa funzione richiede il client aggiornato, `kmreader-admin` della stessa
versione e un amministratore Komga. Per aggiornare il servizio segui la sezione
**Aggiornamento di un servizio esistente**. Le regole di accesso non richiedono
di abilitare percorsi di caricamento aggiuntivi.

1. In **Impostazioni → Info server → Gestione account** crea un account lettore
   per ogni persona con permessi diversi. Puoi anche modificare ruoli e permessi,
   reimpostare la password o eliminare un altro account. L’eliminazione cancella
   anche i progressi di lettura. Usa il profilo personale per la tua password.
2. Scegli le librerie visibili e abilita la lettura delle pagine. Abilita il
   download solo quando serve. Un account creato senza librerie ha un catalogo vuoto.
3. Dal lucchetto nei dettagli di una libreria o serie scegli **Protezione sul
   server** e conferma. Da un volume il comando interessa esplicitamente
   **tutta la serie**. Komga supporta restrizioni a livello di serie e libreria.
   Il blocco di un singolo volume nella serie resta locale. I blocchi locali
   esistenti non vengono convertiti in regole condivise.
4. In **Gestione account** apri il lettore e scegli l’accesso ai **Contenuti protetti**.
   **Nessuno** è il valore iniziale. **Solo quelli selezionati** permette di
   indicare le singole librerie e serie protette. **Tutti, anche quelli futuri**
   comprende i blocchi che verranno aggiunti in seguito. Le librerie selezionate
   al punto 2, i limiti di età e le altre restrizioni Komga continuano a valere.
   Se una serie e la sua libreria hanno entrambe un blocco, occorrono entrambi
   i permessi. Autorizzare una libreria rende visibili anche le sue serie prive
   di un blocco specifico.
5. Sul client originale accedi con l’account lettore o con una chiave API di
   quell’account. Aggiorna il catalogo. Komga esclude i contenuti negati dalle
   risposte e ne impedisce la lettura, senza richiedere un PIN nel client.
   I dispositivi con le stesse credenziali condividono gli stessi permessi.
   Le copie e i metadati già salvati sul dispositivo possono restarvi.
   Non condividere l’account amministratore con i lettori.

### Gestione delle regole

Il servizio scrive i permessi nativi di Komga e usa le etichette di condivisione
riservate `kmreader-private-…` sulle serie. Mantieni il file
`account-access.json` nella directory di stato del servizio e includilo nel
backup insieme al database Komga. Contiene le regole e le assegnazioni per ID.
Le password vengono inoltrate a Komga senza essere salvate dal servizio.
Usa HTTPS e disabilita la registrazione dei corpi delle richieste nel proxy.

Crea e modifica i lettori da **Gestione account**. Se crei utenti direttamente
in Komga, inizialmente disabilita tutte le loro librerie. Komga può concedere
accesso a tutte le librerie per impostazione predefinita. Il servizio non
intercetta le modifiche fatte fuori da KMReader. Dopo interventi esterni,
aggiunte di librerie o interruzioni, controlla **Gestione account** e usa
**Riapplica permessi**. Verifica l’accesso con l’account lettore prima di
distribuirne le credenziali. Un aggiornamento su più account può interrompersi
a metà. Se compare un avviso, considera i contenuti ancora accessibili finché
l’operazione non è terminata e verificata.

## Copertine

- **Gestisci su Komga → Copertine disponibili**: anteprime, selezione della
  copertina attuale e ripristino di un'immagine già presente.
- La rimozione è disponibile soltanto per immagini caricate, con conferma;
  non elimina il volume, le immagini originali o le copertine affiancate ai file.
- Il comando **Aggiorna copertina** nei dettagli o nel menu smart-list rinnova la
  cache con una lettura. Non richiede privilegi amministrativi né il companion.
- Se rimuovi un'immagine personalizzata di serie, Komga decide la copertina
  alternativa, eventualmente ereditandola dai volumi. Nessun'altra copertina viene
  eliminata automaticamente per forzare il ripristino.

## Perché serve un componente sul server

Le API di Komga consentono di modificare metadati,
caricare copertine e cancellare file. L'importazione dei libri di Komga usa
invece file già presenti sul server. `tool/komga_admin/server.py` riceve nuovi
file sulla VM Debian e richiede la scansione nativa. Non modifica Komga, non
memorizza password/API key e non offre operazioni di sostituzione o shell remota.

Il servizio verifica ogni richiesta con l'account Komga e controlla anche un
endpoint riservato agli amministratori, così da verificare i privilegi effettivi
del token. Il servizio legge le librerie da Komga e abilita quelle scrivibili
nei percorsi autorizzati. Verifica di nuovo il percorso per ogni operazione. I file sono trasferiti
in streaming, controllati con SHA256 e pubblicati atomicamente senza sovrascrivere
un nome esistente. Cartelle/nomi con attraversamento di percorso e symlink nelle
cartelle di destinazione vengono rifiutati. Il controllo del formato è iniziale;
l'analisi completa resta responsabilità di Komga.

## Caricamento multiplo e rilevamento delle librerie

Apri **Aggiungi a Komga** da **Gestione libreria** o dal menu di una libreria.
Scegli la cartella della serie, oppure creala dalla cartella aperta. Seleziona i
file del lotto e controlla nomi, dimensioni ed esito di ciascuno. Un conflitto di
nome permette di cambiare il nome del file in coda. L’app conserva le ricevute e
chiede a Komga di indicizzare insieme i file caricati. Con le versioni precedenti
del servizio, KMReader elenca le cartelle tramite Komga. Una nuova cartella viene
creata al primo caricamento e i file vengono indicizzati singolarmente. Se
Komga non può elencare le cartelle, si può inserire il percorso relativo.

Con il servizio aggiornato, **Aggiungi a Komga** rileva anche le librerie già
create da altri client. Usa **Aggiorna librerie** per ricaricare l’elenco a
schermata aperta. In **Aggiungi libreria**, se è abilitata una sola cartella
condivisa, KMReader propone il nome della libreria come sottocartella.
Puoi modificare il percorso o usare **Sfoglia → Nuova cartella**. Al salvataggio
KMReader crea le cartelle mancanti prima di inviare la libreria a Komga.
Se Komga rifiuta il salvataggio, puoi correggere i dati e riprovare con la
stessa cartella. Una cartella esistente viene riutilizzata e mai eliminata.

## Aggiornamento di un servizio esistente

Occorre aggiornare il servizio una sola volta per creare cartelle dal client.
I servizi precedenti con registrazione abilitata possono già ricevere le
librerie esistenti in automatico dal nuovo client. Quelli con soli ID fissi
restano limitati a tali ID finché un amministratore abilita la cartella comune.

1. Conserva il file `/etc/kmreader-admin/config.json` esistente. Controlla
   `enrollment_roots` o aggiungilo se manca. Esempio per Komga in un container

   ```json
   "enrollment_roots": [
     {"komga_root": "/data/library", "path": "/srv/komga/books"}
   ]
   ```

   Usa il percorso comune visto da Komga in `komga_root` e la corrispondente
   cartella reale sul server in `path`. Ad esempio, se la libreria
   `/data/library/Comics` ha `path` uguale a `/srv/komga/books/Comics`, la coppia
   sopra abilita le librerie sorelle. Autorizza solo cartelle dedicate ai libri.
   Le associazioni per ID in `libraries` e le registrazioni precedenti restano
   vincolate ai percorsi originali. Senza `enrollment_roots` il servizio
   continua a usare soltanto le associazioni esplicite.
2. La cartella comune deve esistere. Concedi all’utente del servizio lettura,
   scrittura e attraversamento in questa cartella e verifica che Komga possa
   leggere le sottocartelle. In `systemctl cat kmreader-admin` controlla
   `ReadWritePaths` e `RequiresMountsFor`. Se indicano singole librerie,
   aggiorna l’unità per includere il percorso comune sul server.
3. Dalla cartella contenente il nuovo `server.py`, esegui

   ```sh
   sudo install -m 0644 server.py /opt/kmreader-admin/server.py
   sudo systemctl daemon-reload
   sudo systemctl restart kmreader-admin
   sudo systemctl status kmreader-admin
   ```

4. Apri **Aggiungi a Komga**. Se una libreria manca, verifica il percorso
   restituito da Komga, i permessi di scrittura del servizio e gli eventuali
   blocchi locali. Il servizio non segue collegamenti simbolici nelle
   sottocartelle e non crea cartelle durante la lettura del catalogo.

## Installazione una tantum su Debian

Questi passi si eseguono **sul server Debian che ospita i file Komga**. Se usi
una VM, opera nella VM e non nell’host dell’hypervisor. Richiedono Python 3.11
o successivo. Non è necessario cambiare il database Komga. L’installazione
dell’app Android/Windows non installa automaticamente questo servizio.

1. Dalla cartella `tool/komga_admin` della stessa versione del client, installa
   il servizio. Non richiede pacchetti pip.

   ```sh
   sudo install -d -m 0755 /opt/kmreader-admin /etc/kmreader-admin
   sudo install -m 0644 server.py /opt/kmreader-admin/server.py
   ```

2. Crea l'utente di servizio `kmreader-admin` e usa il gruppo che può leggere
   i contenuti Komga (negli esempi `komga`). Il file unit fornito usa questi nomi;
   adattali se la tua installazione ha utenti/gruppi diversi.
3. Copia `config.example.json` in `/etc/kmreader-admin/config.json` e modifica:
   - `komga_url`: indirizzo interno di Komga, per esempio
     `http://127.0.0.1:25600`; conserva l'eventuale prefisso `/komga`;
   - `enrollment_roots` contiene le cartelle comuni come descritto sopra.
     Per Komga senza container, `komga_root` e `path` di solito coincidono.
   - Lascia `libraries` vuoto, salvo associazioni esplicite per ID.
   - `max_upload_bytes`: limite per singolo file, predefinito 2 GiB.
4. Concedi all'utente di servizio accesso in scrittura **solo** alle cartelle
   abilitate. I file nuovi hanno permessi `0640`; il servizio con UMask `0027` crea cartelle `2750`:
   il gruppo configurato deve consentire a Komga di leggerli. Se servono ACL,
   applicale alle cartelle delle librerie, senza rendere scrivibile il sistema.
5. Copia `debian/kmreader-admin.service` in `/etc/systemd/system/` e adatta
   `User`, `Group`, `RequiresMountsFor` e `ReadWritePaths` alle stesse cartelle del JSON.
   Mantieni il file del servizio e la configurazione modificabili solo da root.
6. Avvia il servizio:

   ```sh
   sudo systemctl daemon-reload
   sudo systemctl enable --now kmreader-admin
   sudo systemctl status kmreader-admin
   ```

   Per una prova manuale con lo stesso utente e gli stessi permessi:

   ```sh
   sudo -u kmreader-admin -g komga python3 /opt/kmreader-admin/server.py --config /etc/kmreader-admin/config.json
   ```

7. Nel reverse proxy che espone Komga, aggiungi la location fornita in
   `tool/komga_admin/debian/nginx-location.conf`. Il servizio ascolta soltanto su
   `127.0.0.1:8788`. Il percorso esterno deve essere **sotto lo stesso indirizzo
   Komga configurato nell'app**, per esempio `/kmreader-admin/` oppure
   `/komga/kmreader-admin/` se esiste un prefisso. Il proxy deve conservare gli
   header `Authorization` e `X-API-Key` e il limite di dimensione deve essere
   coerente col JSON. Per le copertine, il proxy del normale endpoint Komga deve
   permettere una richiesta multipart (per esempio 25 MiB); il server Komga
   può imporre un limite inferiore ai 20 MiB consentiti dall’app. Usa HTTPS per l'accesso remoto fuori dalla rete fidata.

Se oggi accedi direttamente alla porta Komga senza reverse proxy, puoi creare
un frontend Nginx su un'altra porta, con `location /` verso Komga e la location
aggiuntiva verso il servizio. Configura nell'app l'indirizzo di quel frontend.
Se usi già Nginx/Caddy con un dominio, aggiungi il percorso sul frontend esistente
senza cambiare l'indirizzo nell'app. La configurazione del proxy dipende dalla
rete effettiva della VM; non esporre direttamente la porta interna 8788.
