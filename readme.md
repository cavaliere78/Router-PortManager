# Router Port Forwarding Manager (GPON)

Un'applicazione desktop leggera realizzata in **PowerShell** e **Windows Forms** per gestire in modo rapido e intuitivo le regole di **Port Forwarding (Virtual Server / NAT)** sui router GPON basati su interfaccia CGI (`/login.cgi` e `/nat_glb.cgi`), senza dover accedere manualmente ogni volta al pannello web del router.

## 📋 Caratteristiche principali

* **Interfaccia Grafica Intuitiva (GUI):** Visualizzazione tabellare delle regole con codifica a colori (verde per regole **ACCESE** sul router, rosso per regole **SPENTE**/salvate solo localmente).
* **Attivazione / Disattivazione Rapida:** Permette di accendere o spegnere una regola con un semplice clic (o doppio clic sulla riga), mantenendola salvata localmente anche quando è disattivata sul router.
* **Gestione Completa (CRUD):** Aggiunta, modifica ed eliminazione delle regole di port forwarding (supporto per protocolli `TCP`, `UDP` e `TCPorUDP`).
* **Sincronizzazione Bidirezionale:** Legge lo stato attuale delle porte aperte direttamente dal router e lo allinea con il file di configurazione locale.
* **Client HTTP Raw Integrato:** Gestisce automaticamente l'autenticazione tramite cookie di sessione (`sid`) e il rinnovo automatico della sessione in caso di scadenza, bypassando eventuali problemi di compatibilità dei moderni client HTTP con i firmware dei router GPON.
* **Sicurezza delle Credenziali:** La password del router viene cifrata tramite Windows Data Protection API (`ConvertFrom-SecureString`) prima di essere salvata nel file locale `config.json`.
* **Rilevamento Automatico IP:** Pulsante dedicato (`IP PC`) per compilare automaticamente l'indirizzo IPv4 locale del computer in uso.

## 💻 Requisiti di Sistema

* **Sistema Operativo:** Windows 10 / Windows 11 (o Windows Server con supporto desktop).
* **PowerShell:** Versione 5.1 (integrata in Windows) o PowerShell 7+.
* **Rete:** Connessione attiva alla rete locale (LAN/Wi-Fi) del router GPON.

## 🚀 Installazione

Lo script è **portable** e non richiede alcuna installazione complessa o dipendenze esterne.

1. **Salva lo script:** Crea una cartella dedicata sul tuo PC (ad esempio `C:\Tools\Router-PortManager\`) e salva al suo interno il file dello script denominandolo `Router-PortManager.ps1`.
2. **Abilita l'esecuzione degli script PowerShell (se necessario):**
   Se è la prima volta che esegui script PowerShell sul tuo sistema, apri **PowerShell** e imposta la policy di esecuzione per l'utente corrente con il seguente comando:

   ```powershell
   Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
   ```

   *(Conferma con `S` o `Y` quando richiesto).*

## ▶️ Esecuzione

### Metodo 1: Da terminale PowerShell

1. Apri **PowerShell** (o Terminale Windows).
2. Spostati nella cartella in cui hai salvato lo script:

   ```powershell
   cd C:\Tools\Router-PortManager
   ```

3. Avvia lo script:

   ```powershell
   .\Router-PortManager.ps1
   ```

### Metodo 2: Creazione di un collegamento sul Desktop (Consigliato)

Per avviare l'applicazione con un doppio clic senza mostrare la finestra nera del terminale:

1. Fai clic con il tasto destro sul Desktop -> **Nuovo** -> **Collegamento**.
2. Nel campo del percorso inserisci:

   ```text
   powershell.exe -WindowStyle Hidden -ExecutionPolicy Bypass -File "C:\Tools\Router-PortManager\Router-PortManager.ps1"
   ```

   *(Sostituisci il percorso con quello reale in cui hai salvato il file).*
3. Fai clic su **Avanti**, assegna un nome al collegamento (es. `Router Port Manager`) e clicca su **Fine**.

## ⚙️ Prima Configurazione e Utilizzo

1. **Configurazione del Router:**
   * All'apertura dell'app, clicca sul pulsante **`Config Router`** in basso a destra.
   * Inserisci l'**Indirizzo Router** (predefinito: `192.168.1.254`), l'interfaccia **WAN** (predefinita: `ppp,1,1,1`), lo **Username** e la **Password** di amministrazione del router.
   * Clicca su **Salva**. L'applicazione tenterà subito di sincronizzare le regole esistenti.

2. **Aggiungere una Regola:**
   * Clicca su **`Aggiungi`**, inserisci una descrizione, scegli il protocollo (`TCPorUDP`, `TCP` o `UDP`), specifica la porta esterna/interna e l'IP locale di destinazione (puoi usare il tasto `IP PC`).
   * Cliccando su **OK**, la regola verrà salvata localmente e attivata immediatamente sul router.

3. **Accendere / Spegnere una Regola:**
   * Seleziona una riga nella tabella e clicca su **`Attiva / Disattiva`** (oppure fai **doppio clic** sulla riga).
   * Quando viene spenta, la regola viene rimossa dal router ma resta memorizzata nell'applicazione per essere riattivata in futuro con un clic.

4. **Aggiornare lo Stato:**
   * Usa il pulsante **`Aggiorna Router`** per rileggere in qualsiasi momento le regole effettivamente presenti sul dispositivo e aggiornare gli `ID Router`.

## 📁 File Generati

Al primo salvataggio delle impostazioni o delle regole, lo script genererà automaticamente un file **`config.json`** nella stessa directory in cui si trova `Router-PortManager.ps1` (o in `%APPDATA%\RouterPortManager` se eseguito senza percorso radice).

> **Nota sulla sicurezza:** La password salvata in `config.json` è cifrata legandola all'utente Windows e al computer corrente. Se sposti il file `config.json` su un altro PC o un altro account utente, dovrai reinserire la password tramite il pulsante `Config Router`.