"""
resource.py
===========

Controllo delle risorse utilizzate dai progetti OpenStack.

Il modulo esegue due controlli:

1. QUOTE DEI PROGETTI
   Per ogni progetto visibile all'account OpenStack, legge:
   - RAM utilizzata e quota massima;
   - vCPU utilizzate e quota massima.

   Aggiunge sempre una riga INFO con la panoramica delle risorse.
   Genera inoltre una segnalazione MEDIUM o HIGH se vengono superate
   le soglie configurate in config.py.

2. VOLUMI CINDER
   Individua volumi:
   - in stato "available" e senza VM collegate;
   - in uno stato che contiene la parola "error".

Tutte le operazioni sono di sola lettura.
"""

from cpostureStacky import findings as modello_segnalazioni


# Categoria utilizzata dal report per raggruppare queste segnalazioni.
CATEGORY = "Resource"


def _percentuale_utilizzo(utilizzata, massima):
    """
    Calcola la percentuale di utilizzo.

    Restituisce None se la quota massima non è disponibile o vale zero.
    """
    if massima is None or massima <= 0:
        return None

    return utilizzata * 100.0 / massima


def _crea_segnalazione_soglia(
    tipo_risorsa,
    nome_progetto,
    quantita_utilizzata,
    quota_massima,
    soglia_attenzione,
    soglia_critica,
):
    """
    Crea una segnalazione solo se l'utilizzo supera una soglia.

    Sotto la soglia di attenzione non viene generata alcuna segnalazione.
    """
    percentuale = _percentuale_utilizzo(
        quantita_utilizzata,
        quota_massima,
    )

    if percentuale is None:
        return None

    if percentuale >= soglia_critica:
        gravita = "HIGH"
    elif percentuale >= soglia_attenzione:
        gravita = "MEDIUM"
    else:
        return None

    return modello_segnalazioni.make_finding(
        CATEGORY,
        gravita,
        nome_progetto,
        (
            f"{tipo_risorsa} al {percentuale:.1f}% "
            f"({quantita_utilizzata}/{quota_massima})"
        ),
    )


def _crea_riepilogo_progetto(
    nome_progetto,
    ram_utilizzata,
    ram_massima,
    vcpu_utilizzate,
    vcpu_massime,
):
    """
    Crea una riga INFO sempre visibile nella tabella HTML.

    Questa riga mostra i valori anche quando sono sotto le soglie
    e quindi non generano segnalazioni MEDIUM o HIGH.
    """
    percentuale_ram = _percentuale_utilizzo(
        ram_utilizzata,
        ram_massima,
    )
    percentuale_vcpu = _percentuale_utilizzo(
        vcpu_utilizzate,
        vcpu_massime,
    )

    if percentuale_ram is None:
        testo_ram = f"{ram_utilizzata}/{ram_massima or 'N/D'} MB (N/D)"
    else:
        testo_ram = (
            f"{ram_utilizzata}/{ram_massima} MB "
            f"({percentuale_ram:.1f}%)"
        )

    if percentuale_vcpu is None:
        testo_vcpu = f"{vcpu_utilizzate}/{vcpu_massime or 'N/D'} (N/D)"
    else:
        testo_vcpu = (
            f"{vcpu_utilizzate}/{vcpu_massime} "
            f"({percentuale_vcpu:.1f}%)"
        )

    return modello_segnalazioni.make_finding(
        CATEGORY,
        "INFO",
        f"Panoramica risorse - {nome_progetto}",
        f"RAM: {testo_ram} | vCPU: {testo_vcpu}",
    )


def controlla_quote_progetti(connessione, configurazione):
    """
    Controlla RAM e vCPU di tutti i progetti visibili.

    Per ciascun progetto:
    1. recupera le quote tramite get_compute_limits();
    2. genera sempre una riga INFO con RAM e vCPU;
    3. genera eventuali segnalazioni MEDIUM/HIGH;
    4. se un progetto dà errore, continua con il successivo.
    """
    segnalazioni = []

    # L'account deve avere i permessi per vedere i progetti desiderati.
    for progetto in connessione.list_projects():
        nome_progetto = progetto.name or progetto.id

        try:
            # Il metodo restituisce direttamente l'oggetto AbsoluteLimits:
            # non bisogna aggiungere ".absolute".
            quote = connessione.get_compute_limits(progetto.id)

            ram_utilizzata = getattr(quote, "total_ram_used", 0) or 0
            ram_massima = getattr(quote, "total_ram", None)

            vcpu_utilizzate = getattr(quote, "total_cores_used", 0) or 0
            vcpu_massime = getattr(quote, "total_cores", None)

            # Riga INFO: rende visibili anche i progetti sotto soglia.
            segnalazioni.append(
                _crea_riepilogo_progetto(
                    nome_progetto,
                    ram_utilizzata,
                    ram_massima,
                    vcpu_utilizzate,
                    vcpu_massime,
                )
            )

            # Controllo della soglia RAM.
            segnalazione_ram = _crea_segnalazione_soglia(
                "RAM (quota progetto)",
                nome_progetto,
                ram_utilizzata,
                ram_massima,
                configurazione.RAM_USAGE_WARN_PERCENT,
                configurazione.USAGE_CRIT_PERCENT,
            )
            if segnalazione_ram:
                segnalazioni.append(segnalazione_ram)

            # Controllo della soglia vCPU.
            segnalazione_vcpu = _crea_segnalazione_soglia(
                "vCPU (quota progetto)",
                nome_progetto,
                vcpu_utilizzate,
                vcpu_massime,
                configurazione.VCPU_USAGE_WARN_PERCENT,
                configurazione.USAGE_CRIT_PERCENT,
            )
            if segnalazione_vcpu:
                segnalazioni.append(segnalazione_vcpu)

        except Exception as errore:
            # Un errore su un progetto non deve bloccare gli altri.
            segnalazioni.append(
                modello_segnalazioni.make_error_finding(
                    CATEGORY,
                    f"Quote progetto non verificate: {nome_progetto}",
                    errore,
                )
            )

    return segnalazioni


def controlla_volumi_cinder(connessione):
    """
    Cerca volumi Cinder orfani o in errore.

    Un volume è considerato orfano quando è "available" e non ha
    collegamenti (attachments) a macchine virtuali.
    """
    segnalazioni = []

    # all_projects=True richiede permessi adeguati sull'account OpenStack.
    volumi = connessione.block_storage.volumes(
        details=True,
        all_projects=True,
    )

    for volume in volumi:
        nome_risorsa = modello_segnalazioni.describe_resource(
            volume.name,
            volume.id,
        )

        stato = (volume.status or "").lower()

        if stato == "available" and not volume.attachments:
            segnalazioni.append(
                modello_segnalazioni.make_finding(
                    CATEGORY,
                    "MEDIUM",
                    nome_risorsa,
                    (
                        f"Volume orfano: {volume.size} GB "
                        "non collegato a nessuna VM"
                    ),
                )
            )

        elif "error" in stato:
            segnalazioni.append(
                modello_segnalazioni.make_finding(
                    CATEGORY,
                    "MEDIUM",
                    nome_risorsa,
                    f"Volume in stato di errore: {volume.status}",
                )
            )

    return segnalazioni


def run(conn, config):
    """
    Punto di ingresso del modulo, richiamato da main.py.

    Esegue separatamente il controllo delle quote e quello dei volumi:
    se uno dei due fallisce, prova comunque a completare l'altro.
    """
    segnalazioni_risorse = []

    try:
        segnalazioni_risorse += controlla_quote_progetti(conn, config)
    except Exception as errore:
        segnalazioni_risorse.append(
            modello_segnalazioni.make_error_finding(
                CATEGORY,
                "Quote dei progetti non verificate",
                errore,
            )
        )

    try:
        segnalazioni_risorse += controlla_volumi_cinder(conn)
    except Exception as errore:
        segnalazioni_risorse.append(
            modello_segnalazioni.make_error_finding(
                CATEGORY,
                "Volumi non verificati",
                errore,
            )
        )

    return segnalazioni_risorse
