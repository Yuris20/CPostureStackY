
#!/usr/bin/env bash
set -Eeuo pipefail

export OS_CLOUD="${CPS_CLOUD:-devstack-admin}"

readonly DEMO_PREFIX="cps-demo"
readonly STAGE="${1:-all}"
readonly WAIT_ATTEMPTS=30
readonly WAIT_INTERVAL=2
readonly PUBLIC_CIDR="0.0.0.0/0"
readonly PRIVATE_CIDR="10.0.0.0/8"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

# Logging
log_info()    { printf '[INFO] %s\n' "$*"; }
log_warning() { printf '[WARN] %s\n' "$*" >&2; }
log_error()   { printf '[ERROR] %s\n' "$*" >&2; }

handle_error() {
    local status="$1"
    local line="$2"
    log_error "Comando fallito alla riga ${line} (codice ${status})."
    exit "$status"
}
trap 'handle_error "$?" "$LINENO"' ERR

# Stage
stage_enabled() {
    [[ "$STAGE" == "all" || "$STAGE" == "$1" ]]
}

validate_stage() {
    case "$STAGE" in
        all|security|volumes|vms) ;;
        *)
            log_error "Uso: bash scripts/demo_setup.sh [security|volumes|vms]"
            exit 2
            ;;
    esac
}

# OpenStack resource helpers
wait_for_status() {
    local expected_status="${@: -1}"
    local current_status
    local -a command=("${@:1:$#-1}")

    for ((attempt=1; attempt<=WAIT_ATTEMPTS; attempt++)); do
        current_status=$(openstack "${command[@]}" -f value -c status 2>/dev/null || true)
        current_status="${current_status,,}"

        [[ "$current_status" == "${expected_status,,}" ]] && return 0
        [[ "$current_status" == "error" ]] && break

        sleep "$WAIT_INTERVAL"
    done

    log_error "Timeout: stato '${expected_status}' non raggiunto."
    return 1
}

create_volume() {
    local volume_name="$1"

    log_info "Creazione volume ${volume_name}"
    openstack volume create --size 1 "$volume_name" >/dev/null
    wait_for_status volume show "$volume_name" available
}

attach_volume() {
    local server_name="$1"
    local volume_name="$2"

    log_info "Collegamento ${volume_name} a ${server_name}"

    if ! openstack server add volume "$server_name" "$volume_name"; then
        log_warning "Impossibile collegare ${volume_name} a ${server_name}."
    elif ! wait_for_status volume show "$volume_name" in-use; then
        log_warning "Il volume ${volume_name} non è diventato in-use."
    fi
}

find_smallest_flavor() {
    openstack flavor list -f value -c Name -c RAM |
        awk 'NF >= 2 {print $2, $1}' |
        sort -n |
        awk 'NR == 1 {print $2}'
}

select_image() {
    local images
    local selected_image

    images=$(openstack image list -f value -c Name)
    selected_image=$(printf '%s\n' "$images" |
        awk 'tolower($0) ~ /cirros/ {print; exit}')

    if [[ -n "$selected_image" ]]; then
        printf '%s\n' "$selected_image"
    else
        log_warning "Cirros non trovata: utilizzo la prima immagine."
        printf '%s\n' "$images" | awk 'NF {print; exit}'
    fi
}

# Cinder/LVM recovery
ensure_cinder_ready() {
    stage_enabled volumes || stage_enabled vms || return 0
    [[ "${CPS_DEMO_SKIP_CINDER_FIX:-0}" == "1" ]] && return 0

    local service_state
    local fix_script
    local exit_code=0

    service_state=$(openstack volume service list \
        --service cinder-volume -f value -c State 2>/dev/null |
        awk 'NR == 1 {print tolower($1)}') || service_state=""

    [[ "$service_state" == "up" ]] && return 0

    fix_script="${SCRIPT_DIR}/fix_cinder_lvm.sh"

    if [[ ! -f "$fix_script" ]]; then
        log_warning "Cinder non attivo e fix_cinder_lvm.sh non disponibile."
        return 0
    fi

    log_info "Cinder/LVM non pronto: avvio ripristino."
    bash "$fix_script" || exit_code=$?

    case "$exit_code" in
        0|10|20) return 0 ;;
        *)
            log_error "Ripristino Cinder/LVM fallito (codice ${exit_code})."
            return 1
            ;;
    esac
}

# Security groups
check_existing_resources() {
    stage_enabled security || return 0

    if openstack security group list -f value -c Name |
        grep -q "^${DEMO_PREFIX}-"; then
        log_error "Risorse ${DEMO_PREFIX}-* già presenti. Esegui demo_cleanup.sh."
        exit 1
    fi
}

create_security_groups() {
    local group
    local port

    log_info "Creazione Security Group"

    for group in sg-web sg-internal sg-stopped sg-orphan; do
        openstack security group create "${DEMO_PREFIX}-${group}" \
            --description "Demo CPostureStackY" >/dev/null
    done

    for port in 22 80 3306; do
        openstack security group rule create \
            --protocol tcp --dst-port "$port" \
            --remote-ip "$PUBLIC_CIDR" \
            "${DEMO_PREFIX}-sg-web" >/dev/null
    done

    openstack security group rule create \
        --protocol tcp --dst-port 22 \
        --remote-ip "$PRIVATE_CIDR" \
        "${DEMO_PREFIX}-sg-internal" >/dev/null

    openstack security group rule create \
        --protocol tcp --dst-port 22 \
        --remote-ip "$PUBLIC_CIDR" \
        "${DEMO_PREFIX}-sg-stopped" >/dev/null

    openstack security group rule create \
        --protocol tcp --dst-port 3306 \
        --remote-ip "$PUBLIC_CIDR" \
        "${DEMO_PREFIX}-sg-orphan" >/dev/null
}

# Volumes and backups
create_volumes() {
    local volume

    log_info "Creazione volumi"

    for volume in \
        vol-protected \
        vol-nobackup \
        vol-orphan \
        vol-backup \
        vol-onstopped; do
        create_volume "${DEMO_PREFIX}-${volume}"
    done
}

create_snapshot() {
    log_info "Creazione snapshot"

    openstack volume snapshot create \
        --volume "${DEMO_PREFIX}-vol-protected" \
        "${DEMO_PREFIX}-snap" >/dev/null

    wait_for_status volume snapshot show "${DEMO_PREFIX}-snap" available
}

create_native_backup() {
    log_info "Creazione backup nativo"

    if openstack volume backup create \
        --name "${DEMO_PREFIX}-backup" \
        "${DEMO_PREFIX}-vol-backup" >/dev/null 2>&1; then

        if ! wait_for_status volume backup show \
            "${DEMO_PREFIX}-backup" available; then
            log_warning "Backup nativo non disponibile."
        fi
    else
        log_warning "Servizio di backup nativo non disponibile."
    fi
}

setup_volumes() {
    create_volumes
    create_snapshot
    create_native_backup
}

# Virtual machines
create_server() {
    local server_name="$1"
    local image="$2"
    local network="$3"
    local flavor="$4"
    shift 4

    openstack server create \
        --flavor "$flavor" \
        --image "$image" \
        --network "$network" \
        "$@" --wait "$server_name" >/dev/null
}

attach_demo_volumes() {
    attach_volume "${DEMO_PREFIX}-vm-active" "${DEMO_PREFIX}-vol-protected"
    attach_volume "${DEMO_PREFIX}-vm-active" "${DEMO_PREFIX}-vol-nobackup"
    attach_volume "${DEMO_PREFIX}-vm-active" "${DEMO_PREFIX}-vol-backup"
    attach_volume "${DEMO_PREFIX}-vm-stopped" "${DEMO_PREFIX}-vol-onstopped"
}

stop_demo_vm() {
    local server="${DEMO_PREFIX}-vm-stopped"

    log_info "Spegnimento ${server}"
    openstack server stop "$server"
    wait_for_status server show "$server" SHUTOFF
}

create_virtual_machines() {
    local image
    local network
    local flavor

    log_info "Creazione VM"

    image="${CPS_DEMO_IMAGE:-$(select_image)}"
    network="${CPS_DEMO_NETWORK:-$(openstack network list --internal -f value -c Name |
        awk 'NF {print; exit}')}"
    flavor="${CPS_DEMO_FLAVOR:-$(find_smallest_flavor)}"

    if [[ -z "$image" || -z "$network" || -z "$flavor" ]]; then
        log_warning "Immagine, rete o flavor mancanti: salto la creazione delle VM."
        return 0
    fi

    if ! create_server "${DEMO_PREFIX}-vm-active" "$image" "$network" \
        "$flavor" \
        --security-group "${DEMO_PREFIX}-sg-web" \
        --security-group "${DEMO_PREFIX}-sg-internal"; then
        log_warning "Creazione vm-active non riuscita."
        return 0
    fi

    if ! create_server "${DEMO_PREFIX}-vm-stopped" "$image" "$network" \
        "$flavor" \
        --security-group "${DEMO_PREFIX}-sg-stopped"; then
        log_warning "Creazione vm-stopped non riuscita."
        return 0
    fi

    attach_demo_volumes
    stop_demo_vm
}

# Python environment and application
setup_python_environment() {
    cd "$PROJECT_DIR"

    log_info "Configurazione ambiente Python"

    python3 -m venv .venv
    source .venv/bin/activate
    python -m pip install --upgrade pip --quiet
    python -m pip install -r requirements.txt
}

run_application() {
    log_info "Avvio CPostureStackY"
    python -m cpostureStacky.main
}

# Main workflow
main() {
    validate_stage
    check_existing_resources
    ensure_cinder_ready

    stage_enabled security && create_security_groups
    stage_enabled volumes && setup_volumes
    stage_enabled vms && create_virtual_machines

    log_info "Scenario OpenStack pronto."
    setup_python_environment
    run_application
}

main "$@"

