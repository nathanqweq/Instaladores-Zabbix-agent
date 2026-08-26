#!/usr/bin/env bash
#
# Escrito por Nathan 'SLO0OW' Quadros
# 10/12/2025
# 
# Uso:
#   sudo ./install_zabbix_agent.sh [opções]
#
# Opções (todas opcionais, com valores padrão):
#   -v <versao_zabbix>     Versão do Zabbix (padrão: 7.0)
#   -a <agent|agent2>      Qual agente instalar (padrão: agent2)
#   -s <ip_ou_host>        Server (Zabbix Server/Proxy) - preenche Server=
#   -A <ip_ou_host>        ServerActive - preenche ServerActive=
#   -H <hostname>          Hostname reportado ao Zabbix (padrão: hostname -f)
#   -n                     Não iniciar/habilitar o serviço automaticamente
#   -h                     Mostra esta ajuda

set -euo pipefail

# ----------------------------- Defaults -------------------------------------
ZBX_VERSION="7.4"
AGENT_TYPE="agent2"
ZBX_SERVER=""
ZBX_SERVER_ACTIVE=""
ZBX_HOSTNAME=""
START_SERVICE=1

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
    grep '^#' "$0" | sed -e 's/^#//' -e 's/^ //'
    exit 0
}

# ----------------------------- Parse args ------------------------------------
while getopts "v:a:s:A:H:nh" opt; do
    case "$opt" in
        v) ZBX_VERSION="$OPTARG" ;;
        a) AGENT_TYPE="$OPTARG" ;;
        s) ZBX_SERVER="$OPTARG" ;;
        A) ZBX_SERVER_ACTIVE="$OPTARG" ;;
        H) ZBX_HOSTNAME="$OPTARG" ;;
        n) START_SERVICE=0 ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [[ "$AGENT_TYPE" != "agent" && "$AGENT_TYPE" != "agent2" ]]; then
    die "Valor inválido para -a: use 'agent' ou 'agent2'"
fi

if [[ "$EUID" -ne 0 ]]; then
    die "Execute como root (sudo)."
fi

# ----------------------------- Detecta o SO ----------------------------------
if [[ ! -f /etc/os-release ]]; then
    die "/etc/os-release não encontrado — não foi possível identificar a distribuição."
fi

# shellcheck disable=SC1091
source /etc/os-release

DISTRO_ID="${ID,,}"
DISTRO_ID_LIKE="${ID_LIKE:-}"
DISTRO_VERSION="${VERSION_ID:-}"
DISTRO_MAJOR="${DISTRO_VERSION%%.*}"

log "SO detectado: ${PRETTY_NAME:-$DISTRO_ID $DISTRO_VERSION}"
log "Versão do Zabbix a instalar: $ZBX_VERSION ($AGENT_TYPE)"

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64) ARCH_DEB="amd64" ;;
    aarch64) ARCH_DEB="arm64" ;;
    armv7l) ARCH_DEB="armhf" ;;
    *) warn "Arquitetura $ARCH pode não ter pacote pronto no repositório oficial." ; ARCH_DEB="$ARCH" ;;
esac

PKG_NAME="zabbix-$AGENT_TYPE"

# ----------------------------- Instaladores por família ----------------------

install_debian_family() {
    local codename="${VERSION_CODENAME:-}"
    local os_dir="$DISTRO_ID"   # debian | ubuntu

    if [[ -z "$codename" ]]; then
        die "Não foi possível determinar o codename (VERSION_CODENAME) do $DISTRO_ID."
    fi

    local repo_deb="zabbix-release_latest_${ZBX_VERSION}+${os_dir}${DISTRO_MAJOR}_all.deb"
    local repo_url="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/release/${os_dir}/pool/main/z/zabbix-release/${repo_deb}"

    log "Baixando pacote de repositório Zabbix: $repo_url"
    local tmp_deb
    tmp_deb="$(mktemp --suffix=.deb)"

    if ! wget -q -O "$tmp_deb" "$repo_url"; then
        warn "Não achei pacote para codename '$codename' ($os_dir $DISTRO_MAJOR). Tentando via apt normal mesmo assim..."
    fi

    if [[ -s "$tmp_deb" ]]; then
        dpkg -i "$tmp_deb" || true
    else
        die "Falha ao baixar o repositório oficial do Zabbix para $os_dir $DISTRO_MAJOR/$codename."
    fi
    rm -f "$tmp_deb"

    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y "$PKG_NAME"
}

install_rhel_family() {
    local os_dir
    case "$DISTRO_ID" in
        rhel) os_dir="rhel" ;;
        centos) os_dir="rhel" ;;
        rocky|almalinux|ol|fedora) os_dir="rhel" ;;
        *) os_dir="rhel" ;;
    esac

    local rpm_url="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/release/${os_dir}/${DISTRO_MAJOR}/x86_64/zabbix-release-latest-${ZBX_VERSION}.el${DISTRO_MAJOR}.noarch.rpm"

    log "Instalando repositório Zabbix: $rpm_url"

    if command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    else
        PKG_MGR="yum"
    fi

    "$PKG_MGR" install -y "$rpm_url" || die "Falha ao instalar o pacote de repositório do Zabbix."
    "$PKG_MGR" clean all
    "$PKG_MGR" install -y "$PKG_NAME"
}

install_suse_family() {
    local rpm_url="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/release/sles/${DISTRO_MAJOR}/x86_64/zabbix-release-latest-${ZBX_VERSION}.sles${DISTRO_MAJOR}.noarch.rpm"
    log "Instalando repositório Zabbix: $rpm_url"
    zypper install -y "$rpm_url" || die "Falha ao instalar o pacote de repositório do Zabbix."
    zypper refresh
    zypper install -y "$PKG_NAME"
}

# ----------------------------- Roteamento por distro --------------------------
case "$DISTRO_ID" in
    debian|ubuntu)
        install_debian_family
        ;;
    rhel|centos|rocky|almalinux|ol)
        install_rhel_family
        ;;
    fedora)
        warn "Fedora: usando fluxo RHEL-like; verifique se há release compatível."
        install_rhel_family
        ;;
    sles|opensuse*|suse)
        install_suse_family
        ;;
    *)
        # fallback: tenta usar ID_LIKE
        if [[ "$DISTRO_ID_LIKE" == *debian* ]]; then
            warn "Distro '$DISTRO_ID' não mapeada diretamente, mas é debian-like. Tentando fluxo Debian."
            install_debian_family
        elif [[ "$DISTRO_ID_LIKE" == *rhel* || "$DISTRO_ID_LIKE" == *fedora* ]]; then
            warn "Distro '$DISTRO_ID' não mapeada diretamente, mas é rhel-like. Tentando fluxo RHEL."
            install_rhel_family
        else
            die "Distribuição '$DISTRO_ID' não suportada por este script."
        fi
        ;;
esac

log "Pacote $PKG_NAME instalado com sucesso."

# ----------------------------- Configuração do agente --------------------------
CONF_FILE="/etc/zabbix/zabbix_${AGENT_TYPE}.conf"

if [[ -f "$CONF_FILE" ]]; then
    log "Ajustando configuração em $CONF_FILE"

    if [[ -n "$ZBX_SERVER" ]]; then
        sed -i "s/^Server=.*/Server=${ZBX_SERVER}/" "$CONF_FILE"
    fi
    if [[ -n "$ZBX_SERVER_ACTIVE" ]]; then
        sed -i "s/^ServerActive=.*/ServerActive=${ZBX_SERVER_ACTIVE}/" "$CONF_FILE"
    fi
    if [[ -n "$ZBX_HOSTNAME" ]]; then
        sed -i "s/^Hostname=.*/Hostname=${ZBX_HOSTNAME}/" "$CONF_FILE"
    fi
else
    warn "Arquivo de configuração $CONF_FILE não encontrado — pulando ajustes automáticos."
fi

# ----------------------------- Serviço -----------------------------------------
SERVICE_NAME="zabbix-${AGENT_TYPE}"

if [[ "$START_SERVICE" -eq 1 ]]; then
    log "Habilitando e iniciando o serviço $SERVICE_NAME"
    systemctl enable "$SERVICE_NAME"
    systemctl restart "$SERVICE_NAME"
    systemctl --no-pager status "$SERVICE_NAME" || true
else
    warn "Flag -n usada: serviço não foi iniciado/habilitado automaticamente."
fi

log "Instalação concluída."
log "Arquivo de configuração: $CONF_FILE"
[[ -n "$ZBX_SERVER" ]] && log "Server=$ZBX_SERVER"
[[ -n "$ZBX_SERVER_ACTIVE" ]] && log "ServerActive=$ZBX_SERVER_ACTIVE"