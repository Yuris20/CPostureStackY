# CPostureStackY - Cloud Security & Health Assessment Plugin per OpenStack

CPostureStackY è un plugin scritto in Python che, al termine del
deployment, analizza in **sola lettura** lo stato dell'infrastruttura OpenStack
tramite `openstacksdk` e genera un report HTML. 
L'analisi è **workload-centric**:
dà priorità a ciò che impatta le VM in esecuzione e tiene separata la semplice
"igiene" della configurazione.

| Area | Servizio | Cosa controlla |
|------|----------|----------------|
| Security | Nova + Neutron | Regole dei Security Group aperte a 0.0.0.0/0 o ::/0. Gravità piena se il gruppo protegge una VM attiva; solo LOW ("igiene") se è orfano o usato solo da VM non attive |
| System | Nova | Stato delle VM (ERROR, SHUTOFF, PAUSED, stati transitori, incoerenze di power state) |
| Resource | Nova / Cinder | Utilizzo RAM e vCPU, volumi orfani o in errore |
| Backup | Nova + Cinder | Protezione dei volumi collegati a VM attive: almeno uno snapshot o un backup nativo recente e valido |

Nessun database, framework web o sistema di monitoraggio esterno: solo Python
standard + `openstacksdk`.

## Architettura
```
            DevStack (stack.sh)
                   |  fase "extra" (deployment concluso)
                   v
          devstack/plugin.sh
                   |
                   v
            cpostureStacky/main.py        <- solo coordinamento
                   |
   +---------------+----------------+-----------------+
   v               v                v                 v
checks/security  checks/system  checks/resource  checks/backup
(Nova+Neutron)     (Nova)       (Nova+Cinder)    (Nova+Cinder)
   |               |                |                 |
   +--- checks/common.py (perimetro "VM attiva", date) ---+
                            | lista di "finding" (findings.py)
                            v
                   cpostureStacky/report.py  ->  reports/report_<data>.html
```

- Ogni check espone `CATEGORY` e `run(conn, config) -> list[dict]` e gestisce da solo i propri errori.
- `findings.py` definisce il formato unico del finding
  `{"category", "severity" (HIGH|MEDIUM|LOW|INFO), "resource", "message"}`
  e lo valida alla creazione.
- `connection.py` crea la connessione leggendo `clouds.yaml` (nessuna credenziale nel codice).
- `config.py` raccoglie soglie e percorsi, sovrascrivibili con variabili `CPS_*`:
  è l'unica fonte dei valori di default.
- **READ-ONLY per costruzione**: il codice usa solo chiamate `list`/`get` dell'SDK.

## Struttura del repository
```
devstack/plugin.sh, devstack/settings   integrazione DevStack
cpostureStacky/main.py                  coordinamento
cpostureStacky/findings.py              formato e costruttori dei finding
cpostureStacky/connection.py            connessione openstacksdk
cpostureStacky/config.py                soglie, opzioni e percorsi
cpostureStacky/checks/                  security.py, system.py, resource.py, backup.py, common.py
cpostureStacky/report.py                report HTML (con filtri) e riepilogo console
scripts/                                demo_setup.sh, demo_cleanup.sh, fix_cinder_lvm.sh, systemd/ (non fanno parte del plugin)
reports/                                report generati
```

## Uso manuale
```
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
python -m cpostureStacky.main
```
Il report viene salvato in `reports/report_<data>_<ora>.html`. Il report ha filtri
interattivi per severità, categoria e risorsa.

## Uso come plugin DevStack
Nel `local.conf`:
```
[[local|localrc]]
enable_plugin cpostureStacky https://github.com/Yuris20/CPostureStackY
enable_service cpostureStacky
```
Poi `./stack.sh`. L'analisi parte nella fase `extra`; se fallisce o è parziale, il
deployment non viene interrotto. Il report si trova in `$DEST/cpostureStacky/reports/`.

## Configurazione (variabili d'ambiente)
| Variabile | Default | Significato |
|-----------|---------|-------------|
| `CPS_CLOUD` | `devstack-admin` | cloud in clouds.yaml |
| `CPS_REPORTS_DIR` | `<repo>/reports` | cartella dei report |
| `CPS_BACKUP_MAX_AGE_DAYS` | 7 | età massima dell'ultimo snapshot/backup (il vecchio nome `CPS_SNAPSHOT_MAX_AGE_DAYS` è ancora accettato) |
| `CPS_REPORT_UNUSED_SG` | 1 | `0` = ignora i Security Group non usati da VM attive |
| `CPS_RAM_WARN` / `CPS_VCPU_WARN` | 80 | soglia di avviso (%) |
| `CPS_USAGE_CRIT` | 95 | soglia critica (%) |
| `CPS_LOG_LEVEL` | `WARNING` | livello dei log diagnostici (`DEBUG` mostra i dettagli degli errori) |

## Limiti noti
- Le credenziali devono essere amministrative (`all_projects`): con un utente normale
  si vedrebbero solo le risorse del proprio progetto.
- La mappatura Security Group → VM considera solo le porte Neutron di VM Nova; gruppi usati
  solo da altre porte (router, load balancer) risultano "non associati ad alcuna VM".
- Una regola senza `remote_ip_prefix` né `remote_group_id` è trattata come aperta a tutti
  (semantica Neutron): comportamento da confermare sul proprio cloud.
- Le VM non sono state avviate realmente poiché le risorse hardware del PC locale non sono sufficienti a sostenere il carico richiesto dall'ambiente.

## Dimostrazione (scenario di prova)
Gli script in `scripts/` NON fanno parte del plugin (che resta read-only): servono
solo a creare risorse "sbagliate" (e alcune "giuste" come controllo) per mostrare cosa
rileva l'analisi.
```
bash scripts/demo_setup.sh      # crea la demo completa (risorse con prefisso cps-demo)
python -m cpostureStacky.main   # esegue l'analisi e crea il report
bash scripts/demo_cleanup.sh    # rimuove SOLO le risorse cps-demo-*
``
