#!/usr/bin/env bash
#
# Instala e configura o Zabbix Proxy 7.4 (banco SQLite) em uma máquina Linux.
#
# O QUE ELE FAZ
# -------------
# - Detecta a distro/versão (via /etc/os-release) e monta a URL certa do
#   repositório oficial Zabbix 7.4 para ela (Debian, Ubuntu, RHEL e
#   derivados -- AlmaLinux/Rocky/Oracle/CentOS Stream, e SUSE).
# - Instala o repositório oficial + o pacote zabbix-proxy-sqlite3 (o Zabbix
#   cria o banco SQLite sozinho, não precisa rodar schema manualmente).
# - Pergunta o NOME DO PROXY e o IP/host do ZABBIX SERVER.
# - Edita /etc/zabbix/zabbix_proxy.conf preenchendo Hostname, Server e
#   DBName (caminho do arquivo SQLite), de forma idempotente (pode rodar
#   de novo sem duplicar linhas).
# - Cria o diretório do banco com o dono certo, abre a porta 10051/tcp no
#   firewall (ufw ou firewalld, o que estiver ativo) e ajusta SELinux
#   quando aplicável.
# - Habilita e inicia o serviço zabbix-proxy.
#
# IMPORTANTE: depois de rodar este script, ainda falta criar o proxy do
# lado do SERVIDOR Zabbix (Administração > Proxies > Criar proxy), com o
# MESMO nome que você digitar aqui, em modo "Ativo". Sem isso o proxy
# instalado não vai conseguir se registrar no server.
#
# USO
# ---
#   sudo bash install_zabbix_proxy.sh
#
set -uo pipefail

ZABBIX_MAJOR="7.4"
CONF_FILE="/etc/zabbix/zabbix_proxy.conf"
DB_DIR="/var/lib/zabbix"
DB_FILE="${DB_DIR}/zabbix_proxy.sqlite3"

log()  { echo -e "\n==> $*"; }
warn() { echo -e "\n!!  $*" >&2; }
die()  { echo -e "\nERRO: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 0. Checagens iniciais
# ---------------------------------------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
    die "rode este script como root (sudo bash $0)."
fi

if [ ! -f /etc/os-release ]; then
    die "não encontrei /etc/os-release -- não dá pra identificar a distro automaticamente."
fi

# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"
OS_ID_LIKE="${ID_LIKE:-}"
OS_VERSION_ID="${VERSION_ID:-}"
OS_CODENAME="${VERSION_CODENAME:-}"

log "Sistema detectado: ID=${OS_ID} VERSION_ID=${OS_VERSION_ID} CODENAME=${OS_CODENAME:-N/A}"

# ---------------------------------------------------------------------------
# 1. Perguntas ao usuário
# ---------------------------------------------------------------------------

read -rp $'\nNome do proxy (deve ser IDÊNTICO ao que você vai cadastrar no Zabbix server): ' PROXY_NAME
while [ -z "$PROXY_NAME" ]; do
    read -rp "Nome do proxy não pode ficar em branco. Digite o nome: " PROXY_NAME
done

read -rp $'\nIP ou hostname do Zabbix server: ' ZBX_SERVER
while [ -z "$ZBX_SERVER" ]; do
    read -rp "IP/host do Zabbix server não pode ficar em branco. Digite: " ZBX_SERVER
done

echo
echo "Proxy:  $PROXY_NAME"
echo "Server: $ZBX_SERVER"
read -rp $'\nConfirma? [S/n] ' CONFIRM
CONFIRM="${CONFIRM:-S}"
if [[ ! "$CONFIRM" =~ ^[Ss]$ ]]; then
    die "cancelado pelo usuário."
fi

# ---------------------------------------------------------------------------
# 2. Detecta família da distro e instala o repositório + pacote
# ---------------------------------------------------------------------------

PKG_MANAGER=""
FIREWALL=""

install_debian_ubuntu() {
    local flavor="$1" version="$2"
    local deb_url="https://repo.zabbix.com/zabbix/${ZABBIX_MAJOR}/release/${flavor}/pool/main/z/zabbix-release/zabbix-release_latest_${ZABBIX_MAJOR}+${flavor}${version}_all.deb"
    local tmp_deb="/tmp/zabbix-release_latest_${flavor}${version}.deb"

    log "Baixando pacote de repositório: $deb_url"
    if ! wget -q -O "$tmp_deb" "$deb_url"; then
        die "não consegui baixar o pacote de repositório para ${flavor} ${version}. Confira se essa versão tem suporte no Zabbix ${ZABBIX_MAJOR} em https://repo.zabbix.com/zabbix/${ZABBIX_MAJOR}/release/${flavor}/pool/main/z/zabbix-release/"
    fi

    dpkg -i "$tmp_deb" || apt-get -f install -y
    apt-get update -y
    apt-get install -y zabbix-proxy-sqlite3 sqlite3 fping
    PKG_MANAGER="apt"
}

install_rhel_family() {
    local major="$1"
    local rpm_url="https://repo.zabbix.com/zabbix/${ZABBIX_MAJOR}/release/rhel/${major}/noarch/zabbix-release-latest.el${major}.noarch.rpm"

    log "Instalando pacote de repositório: $rpm_url"
    if command -v dnf >/dev/null 2>&1; then
        dnf install -y "$rpm_url" || die "não consegui instalar o pacote de repositório (RHEL ${major})."
        dnf clean all
        dnf install -y zabbix-proxy-sqlite3 sqlite fping || die "falha ao instalar zabbix-proxy-sqlite3."
        # policy de SELinux oficial, se disponivel no repo
        dnf install -y zabbix-selinux-policy 2>/dev/null || true
        PKG_MANAGER="dnf"
    else
        yum install -y "$rpm_url" || die "não consegui instalar o pacote de repositório (RHEL ${major})."
        yum clean all
        yum install -y zabbix-proxy-sqlite3 sqlite fping || die "falha ao instalar zabbix-proxy-sqlite3."
        yum install -y zabbix-selinux-policy 2>/dev/null || true
        PKG_MANAGER="yum"
    fi
}

install_suse() {
    local repo_url="https://repo.zabbix.com/zabbix/${ZABBIX_MAJOR}/stable/sles/15/\$basearch/"
    log "Configurando repositório Zabbix para SUSE/SLES 15"
    zypper --non-interactive addrepo -g -t rpm-md "$repo_url" zabbix || true
    rpm --import "https://repo.zabbix.com/zabbix-official-repo.key" 2>/dev/null || true
    zypper --non-interactive refresh
    zypper --non-interactive install zabbix-proxy-sqlite3 sqlite3 fping || die "falha ao instalar zabbix-proxy-sqlite3 via zypper."
    PKG_MANAGER="zypper"
}

case "$OS_ID" in
    ubuntu)
        install_debian_ubuntu "ubuntu" "$OS_VERSION_ID"
        ;;
    debian)
        install_debian_ubuntu "debian" "$OS_VERSION_ID"
        ;;
    rhel|centos|rocky|almalinux|ol|amzn)
        MAJOR_VER="${OS_VERSION_ID%%.*}"
        install_rhel_family "$MAJOR_VER"
        ;;
    sles|opensuse-leap)
        install_suse
        ;;
    *)
        # tenta pelo ID_LIKE para derivados nao listados explicitamente
        if [[ "$OS_ID_LIKE" == *"rhel"* || "$OS_ID_LIKE" == *"fedora"* ]]; then
            MAJOR_VER="${OS_VERSION_ID%%.*}"
            install_rhel_family "$MAJOR_VER"
        elif [[ "$OS_ID_LIKE" == *"debian"* ]]; then
            install_debian_ubuntu "debian" "$OS_VERSION_ID"
        else
            die "distro '${OS_ID}' não reconhecida por este script. Instale manualmente seguindo https://www.zabbix.com/download?zabbix=${ZABBIX_MAJOR}&os_distribution=&db=sqlite3 e rode este script de novo só para a parte de configuração (comente a seção 2 no arquivo)."
        fi
        ;;
esac

# ---------------------------------------------------------------------------
# 3. Configura o zabbix_proxy.conf (idempotente)
# ---------------------------------------------------------------------------

[ -f "$CONF_FILE" ] || die "não encontrei $CONF_FILE depois da instalação -- o pacote instalou corretamente?"

set_param() {
    local param="$1" value="$2" file="$3"
    if grep -qE "^${param}=" "$file"; then
        sed -i "s|^${param}=.*|${param}=${value}|" "$file"
    elif grep -qE "^#\s*${param}=" "$file"; then
        sed -i "s|^#\s*${param}=.*|${param}=${value}|" "$file"
    else
        echo "${param}=${value}" >> "$file"
    fi
}

log "Configurando $CONF_FILE"
cp "$CONF_FILE" "${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)"

mkdir -p "$DB_DIR"

set_param "Server" "$ZBX_SERVER" "$CONF_FILE"
set_param "Hostname" "$PROXY_NAME" "$CONF_FILE"
set_param "DBName" "$DB_FILE" "$CONF_FILE"
set_param "ProxyMode" "0" "$CONF_FILE"   # 0 = ativo (proxy conecta no server)

# dono do diretorio/arquivo do banco -> usuario que o daemon roda (zabbix)
if id zabbix >/dev/null 2>&1; then
    chown -R zabbix:zabbix "$DB_DIR"
fi

# ---------------------------------------------------------------------------
# 4. Firewall
# ---------------------------------------------------------------------------

log "Abrindo a porta 10051/tcp no firewall (se houver um ativo)"
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw allow 10051/tcp
    FIREWALL="ufw"
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port=10051/tcp
    firewall-cmd --reload
    FIREWALL="firewalld"
else
    warn "nenhum firewall ativo (ufw/firewalld) detectado -- pulei essa etapa. Se você usa outro (iptables direto, nftables, firewall de nuvem), libere a porta 10051/tcp manualmente."
fi

# ---------------------------------------------------------------------------
# 5. SELinux (RHEL family)
# ---------------------------------------------------------------------------

if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" = "Enforcing" ]; then
    log "SELinux em modo Enforcing detectado."
    if rpm -q zabbix-selinux-policy >/dev/null 2>&1; then
        echo "  pacote zabbix-selinux-policy já instalado, contexto deve estar correto."
    else
        warn "SELinux está Enforcing e o pacote zabbix-selinux-policy não foi encontrado no repositório."
        warn "Se o serviço não subir, rode: semanage port -a -t zabbix_port_t -p tcp 10051 (ou ajuste manualmente)."
    fi
fi

# ---------------------------------------------------------------------------
# 6. Habilita e inicia o serviço
# ---------------------------------------------------------------------------

log "Habilitando e iniciando o zabbix-proxy"
systemctl enable zabbix-proxy >/dev/null 2>&1
systemctl restart zabbix-proxy

sleep 2
if systemctl is-active --quiet zabbix-proxy; then
    STATUS="ATIVO"
else
    STATUS="FALHOU -- rode 'journalctl -u zabbix-proxy -n 50' ou 'tail -f /var/log/zabbix/zabbix_proxy.log' para ver o motivo"
fi

# ---------------------------------------------------------------------------
# Resumo final
# ---------------------------------------------------------------------------

echo
echo "================================================================"
echo " Zabbix Proxy ${ZABBIX_MAJOR} -- instalação concluída"
echo "----------------------------------------------------------------"
echo " Nome do proxy (Hostname) : $PROXY_NAME"
echo " Zabbix server            : $ZBX_SERVER"
echo " Banco (SQLite)           : $DB_FILE"
echo " Arquivo de config        : $CONF_FILE"
echo " Firewall                 : ${FIREWALL:-nenhum detectado/ajustado}"
echo " Status do serviço        : $STATUS"
echo "----------------------------------------------------------------"
echo " PRÓXIMO PASSO (fora deste script, do lado do Zabbix server):"
echo "   Administração > Proxies > Criar proxy"
echo "   Nome do proxy: $PROXY_NAME   |   Modo do proxy: Ativo"
echo " Sem isso, este proxy fica instalado mas nunca vai aparecer"
echo " como conectado no server."
echo "================================================================"
