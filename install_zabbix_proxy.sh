#!/usr/bin/env bash
#
# Instala e configura o Zabbix Proxy 7.4 em uma máquina Linux, com escolha
# de banco de dados: SQLite3, MySQL/MariaDB ou PostgreSQL.
#
# O QUE ELE FAZ
# -------------
# - Detecta a distro/versão (via /etc/os-release) e monta a URL certa do
#   repositório oficial Zabbix 7.4 para ela (Debian, Ubuntu, RHEL e
#   derivados -- AlmaLinux/Rocky/Oracle/CentOS Stream, e SUSE).
# - Pergunta qual banco você quer usar: SQLite3, MySQL/MariaDB ou PostgreSQL.
# - Instala o repositório oficial + o pacote zabbix-proxy-<banco> certo.
#   Para MySQL/MariaDB e PostgreSQL, também instala o zabbix-sql-scripts,
#   que traz os schemas usados na importação (conforme documentação
#   oficial: https://www.zabbix.com/documentation/current/en/manual/installation/install_from_packages).
# - Pergunta o NOME DO PROXY e o IP/host do ZABBIX SERVER.
# - Para SQLite: o Zabbix cria o banco sozinho, não precisa rodar schema
#   manualmente.
# - Para MySQL/MariaDB e PostgreSQL: pergunta host, porta, nome do banco,
#   usuário e senha da conta que o proxy vai usar. Também pergunta se o
#   banco já existe (provisionado à parte) ou se o script deve criar o
#   banco/usuário e importar o schema agora (nesse caso pede credenciais
#   de admin do banco).
# - Edita /etc/zabbix/zabbix_proxy.conf preenchendo Hostname, Server e os
#   parâmetros de banco (DBName, DBHost, DBUser, DBPassword, DBPort), de
#   forma idempotente (pode rodar de novo sem duplicar linhas).
# - Cria o diretório do banco (caso SQLite) com o dono certo, abre a porta
#   10051/tcp no firewall (ufw ou firewalld, o que estiver ativo) e ajusta
#   SELinux quando aplicável.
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
echo "Qual banco de dados o proxy vai usar?"
echo "  1) SQLite3    (mais simples, banco local em arquivo, sem servidor separado)"
echo "  2) MySQL/MariaDB"
echo "  3) PostgreSQL"
DB_CHOICE=""
while [[ ! "$DB_CHOICE" =~ ^[1-3]$ ]]; do
    read -rp "Escolha [1-3]: " DB_CHOICE
done

case "$DB_CHOICE" in
    1) DB_ENGINE="sqlite" ;;
    2) DB_ENGINE="mysql" ;;
    3) DB_ENGINE="pgsql" ;;
esac

DB_HOST=""
DB_PORT=""
DB_NAME=""
DB_USER=""
DB_PASS=""
CREATE_DB_NOW="n"
ADMIN_USER=""
ADMIN_PASS=""
DB_HOST_IS_LOCAL="n"

if [ "$DB_ENGINE" != "sqlite" ]; then
    DEFAULT_PORT="3306"
    [ "$DB_ENGINE" = "pgsql" ] && DEFAULT_PORT="5432"

    read -rp $'\nHost do banco [localhost]: ' DB_HOST
    DB_HOST="${DB_HOST:-localhost}"

    read -rp "Porta do banco [${DEFAULT_PORT}]: " DB_PORT
    DB_PORT="${DB_PORT:-$DEFAULT_PORT}"

    read -rp "Nome do banco [zabbix_proxy]: " DB_NAME
    DB_NAME="${DB_NAME:-zabbix_proxy}"

    read -rp "Usuário do banco para o proxy [zabbix_proxy]: " DB_USER
    DB_USER="${DB_USER:-zabbix_proxy}"

    while [ -z "$DB_PASS" ]; do
        read -rsp "Senha desse usuário: " DB_PASS
        echo
    done

    if [[ "$DB_HOST" == "localhost" || "$DB_HOST" == "127.0.0.1" || "$DB_HOST" == "::1" ]]; then
        DB_HOST_IS_LOCAL="y"
    fi

    echo
    read -rp "O banco/usuário '${DB_NAME}'/'${DB_USER}' já existe e já tem o schema do Zabbix importado? [s/N] " ALREADY_EXISTS
    if [[ "$ALREADY_EXISTS" =~ ^[Ss]$ ]]; then
        CREATE_DB_NOW="n"
    else
        CREATE_DB_NOW="y"
        echo
        echo "Vou precisar de credenciais de ADMIN do banco pra criar o banco/usuário e importar o schema."
        if [ "$DB_ENGINE" = "mysql" ]; then
            read -rp "Usuário admin do MySQL/MariaDB [root]: " ADMIN_USER
            ADMIN_USER="${ADMIN_USER:-root}"
            read -rsp "Senha do admin: " ADMIN_PASS
            echo
        else
            read -rp "Usuário admin do PostgreSQL [postgres]: " ADMIN_USER
            ADMIN_USER="${ADMIN_USER:-postgres}"
            if [ "$DB_HOST_IS_LOCAL" != "y" ]; then
                read -rsp "Senha do admin (conexão remota): " ADMIN_PASS
                echo
            fi
        fi
    fi
fi

echo
echo "Proxy:  $PROXY_NAME"
echo "Server: $ZBX_SERVER"
echo "Banco:  $DB_ENGINE"
if [ "$DB_ENGINE" != "sqlite" ]; then
    echo "  Host/Porta: ${DB_HOST}:${DB_PORT}"
    echo "  Nome:       ${DB_NAME}"
    echo "  Usuário:    ${DB_USER}"
    echo "  Criar banco/importar schema agora: ${CREATE_DB_NOW}"
fi
read -rp $'\nConfirma? [S/n] ' CONFIRM
CONFIRM="${CONFIRM:-S}"
if [[ ! "$CONFIRM" =~ ^[Ss]$ ]]; then
    die "cancelado pelo usuário."
fi

# ---------------------------------------------------------------------------
# 2. Detecta família da distro e instala o repositório + pacote
# ---------------------------------------------------------------------------

case "$DB_ENGINE" in
    sqlite) PROXY_PKG="zabbix-proxy-sqlite3" ;;
    mysql)  PROXY_PKG="zabbix-proxy-mysql" ;;
    pgsql)  PROXY_PKG="zabbix-proxy-pgsql" ;;
esac

# zabbix-sql-scripts só é necessário quando não é SQLite (o SQLite cria o
# próprio schema sozinho ao subir o serviço).
NEEDS_SQL_SCRIPTS="y"
[ "$DB_ENGINE" = "sqlite" ] && NEEDS_SQL_SCRIPTS="n"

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
    apt-get install -y "$PROXY_PKG" fping
    [ "$NEEDS_SQL_SCRIPTS" = "y" ] && apt-get install -y zabbix-sql-scripts
    [ "$DB_ENGINE" = "sqlite" ] && apt-get install -y sqlite3
    if [ "$DB_ENGINE" = "mysql" ] && [ "$DB_HOST_IS_LOCAL" = "y" ] && [ "$CREATE_DB_NOW" = "y" ]; then
        command -v mysql >/dev/null 2>&1 || apt-get install -y default-mysql-client mariadb-client 2>/dev/null || true
    fi
    if [ "$DB_ENGINE" = "pgsql" ] && [ "$CREATE_DB_NOW" = "y" ]; then
        command -v psql >/dev/null 2>&1 || apt-get install -y postgresql-client
    fi
    PKG_MANAGER="apt"
}

install_rhel_family() {
    local major="$1"
    local rpm_url="https://repo.zabbix.com/zabbix/${ZABBIX_MAJOR}/release/rhel/${major}/noarch/zabbix-release-latest-${ZABBIX_MAJOR}.el${major}.noarch.rpm"
    local DNF="dnf"
    command -v dnf >/dev/null 2>&1 || DNF="yum"

    log "Instalando pacote de repositório: $rpm_url"
    "$DNF" --setopt=sslverify=0 install -y "$rpm_url" || die "não consegui instalar o pacote de repositório (RHEL ${major})."
    "$DNF" --setopt=sslverify=0 clean all
    "$DNF" --setopt=sslverify=0 install -y "$PROXY_PKG" fping || die "falha ao instalar ${PROXY_PKG}."
    [ "$NEEDS_SQL_SCRIPTS" = "y" ] && { "$DNF" --setopt=sslverify=0 install -y zabbix-sql-scripts || warn "não consegui instalar zabbix-sql-scripts -- talvez já tenha vindo como dependência do ${PROXY_PKG}."; }
    [ "$DB_ENGINE" = "sqlite" ] && "$DNF" --setopt=sslverify=0 install -y sqlite
    if [ "$DB_ENGINE" = "mysql" ] && [ "$CREATE_DB_NOW" = "y" ]; then
        command -v mysql >/dev/null 2>&1 || "$DNF" --setopt=sslverify=0 install -y mysql 2>/dev/null || "$DNF" --setopt=sslverify=0 install -y mariadb 2>/dev/null || true
    fi
    if [ "$DB_ENGINE" = "pgsql" ] && [ "$CREATE_DB_NOW" = "y" ]; then
        command -v psql >/dev/null 2>&1 || "$DNF" --setopt=sslverify=0 install -y postgresql 2>/dev/null || true
    fi
    "$DNF" --setopt=sslverify=0 install -y zabbix-selinux-policy 2>/dev/null || true
    PKG_MANAGER="$DNF"
}

install_suse() {
    local repo_url="https://repo.zabbix.com/zabbix/${ZABBIX_MAJOR}/stable/sles/15/\$basearch/"
    log "Configurando repositório Zabbix para SUSE/SLES 15"
    zypper --non-interactive addrepo -g -t rpm-md "$repo_url" zabbix || true
    rpm --import "https://repo.zabbix.com/zabbix-official-repo.key" 2>/dev/null || true
    zypper --non-interactive refresh
    zypper --non-interactive install "$PROXY_PKG" fping || die "falha ao instalar ${PROXY_PKG} via zypper."
    [ "$NEEDS_SQL_SCRIPTS" = "y" ] && zypper --non-interactive install zabbix-sql-scripts
    [ "$DB_ENGINE" = "sqlite" ] && zypper --non-interactive install sqlite3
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
# 3. Localiza e importa o schema (apenas MySQL/MariaDB e PostgreSQL)
# ---------------------------------------------------------------------------

# O caminho dos arquivos de schema mudou entre versões do Zabbix (ver
# documentação oficial de instalação por pacotes). Testamos os locais
# conhecidos, comprimidos ou não.
find_schema_file() {
    local db_dir="$1"  # "mysql" ou "postgresql"
    local candidates=(
        "/usr/share/zabbix/sql-scripts/${db_dir}/proxy.sql.gz"
        "/usr/share/zabbix/sql-scripts/${db_dir}/proxy.sql"
        "/usr/share/zabbix-sql-scripts/${db_dir}/proxy.sql.gz"
        "/usr/share/zabbix-sql-scripts/${db_dir}/proxy.sql"
        "/usr/share/doc/zabbix-sql-scripts/${db_dir}/proxy.sql.gz"
        "/usr/share/doc/zabbix-sql-scripts/${db_dir}/proxy.sql"
    )
    local c
    for c in "${candidates[@]}"; do
        [ -f "$c" ] && { echo "$c"; return 0; }
    done
    return 1
}

import_schema() {
    local file="$1" import_cmd="$2"
    if [[ "$file" == *.gz ]]; then
        zcat "$file" | eval "$import_cmd"
    else
        cat "$file" | eval "$import_cmd"
    fi
}

if [ "$DB_ENGINE" = "mysql" ] && [ "$CREATE_DB_NOW" = "y" ]; then
    command -v mysql >/dev/null 2>&1 || die "cliente 'mysql' não encontrado -- instale-o e rode o script de novo, ou crie o banco manualmente."

    log "Criando banco '$DB_NAME' e usuário '$DB_USER' no MySQL/MariaDB (${DB_HOST}:${DB_PORT})"
    mysql -h "$DB_HOST" -P "$DB_PORT" -u"$ADMIN_USER" -p"$ADMIN_PASS" <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;
CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'%';
FLUSH PRIVILEGES;
SQL
    if [ $? -ne 0 ]; then
        die "falha ao criar banco/usuário no MySQL/MariaDB. Confira as credenciais de admin."
    fi

    SCHEMA_FILE="$(find_schema_file mysql)" || die "não encontrei o arquivo de schema do proxy para MySQL (pacote zabbix-sql-scripts). Verifique se ele foi instalado corretamente."
    log "Importando schema de $SCHEMA_FILE"
    # necessário em alguns servidores com binlog habilitado, para permitir
    # a criação das triggers/funções determinísticas do schema
    mysql -h "$DB_HOST" -P "$DB_PORT" -u"$ADMIN_USER" -p"$ADMIN_PASS" -e "SET GLOBAL log_bin_trust_function_creators = 1;" 2>/dev/null || true
    import_schema "$SCHEMA_FILE" "mysql -h '$DB_HOST' -P '$DB_PORT' -u'$DB_USER' -p'$DB_PASS' '$DB_NAME'" \
        || die "falha ao importar o schema no MySQL/MariaDB."
    mysql -h "$DB_HOST" -P "$DB_PORT" -u"$ADMIN_USER" -p"$ADMIN_PASS" -e "SET GLOBAL log_bin_trust_function_creators = 0;" 2>/dev/null || true
fi

if [ "$DB_ENGINE" = "pgsql" ] && [ "$CREATE_DB_NOW" = "y" ]; then
    command -v psql >/dev/null 2>&1 || die "cliente 'psql' não encontrado -- instale-o e rode o script de novo, ou crie o banco manualmente."

    log "Criando banco '$DB_NAME' e usuário '$DB_USER' no PostgreSQL (${DB_HOST}:${DB_PORT})"
    if [ "$DB_HOST_IS_LOCAL" = "y" ]; then
        sudo -u "$ADMIN_USER" psql -p "$DB_PORT" <<SQL
DO \$\$
BEGIN
   IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${DB_USER}') THEN
      CREATE ROLE "${DB_USER}" LOGIN PASSWORD '${DB_PASS}';
   END IF;
END
\$\$;
SQL
        sudo -u "$ADMIN_USER" createdb -O "$DB_USER" -p "$DB_PORT" "$DB_NAME" 2>/dev/null || true
        SCHEMA_FILE="$(find_schema_file postgresql)" || die "não encontrei o arquivo de schema do proxy para PostgreSQL (pacote zabbix-sql-scripts)."
        log "Importando schema de $SCHEMA_FILE"
        import_schema "$SCHEMA_FILE" "sudo -u '$DB_USER' psql -h '$DB_HOST' -p '$DB_PORT' '$DB_NAME'" \
            || die "falha ao importar o schema no PostgreSQL."
    else
        export PGPASSWORD="$ADMIN_PASS"
        psql -h "$DB_HOST" -p "$DB_PORT" -U "$ADMIN_USER" -d postgres -c \
            "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${DB_USER}') THEN CREATE ROLE \"${DB_USER}\" LOGIN PASSWORD '${DB_PASS}'; END IF; END \$\$;" \
            || die "falha ao criar o usuário no PostgreSQL remoto."
        createdb -h "$DB_HOST" -p "$DB_PORT" -U "$ADMIN_USER" -O "$DB_USER" "$DB_NAME" 2>/dev/null || true
        SCHEMA_FILE="$(find_schema_file postgresql)" || die "não encontrei o arquivo de schema do proxy para PostgreSQL (pacote zabbix-sql-scripts)."
        log "Importando schema de $SCHEMA_FILE"
        export PGPASSWORD="$DB_PASS"
        import_schema "$SCHEMA_FILE" "psql -h '$DB_HOST' -p '$DB_PORT' -U '$DB_USER' -d '$DB_NAME'" \
            || die "falha ao importar o schema no PostgreSQL remoto."
        unset PGPASSWORD
    fi
fi

# ---------------------------------------------------------------------------
# 4. Configura o zabbix_proxy.conf (idempotente)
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

set_param "Server" "$ZBX_SERVER" "$CONF_FILE"
set_param "Hostname" "$PROXY_NAME" "$CONF_FILE"
set_param "ProxyMode" "0" "$CONF_FILE"   # 0 = ativo (proxy conecta no server)

case "$DB_ENGINE" in
    sqlite)
        mkdir -p "$DB_DIR"
        set_param "DBName" "$DB_FILE" "$CONF_FILE"
        # dono do diretorio/arquivo do banco -> usuario que o daemon roda (zabbix)
        if id zabbix >/dev/null 2>&1; then
            chown -R zabbix:zabbix "$DB_DIR"
        fi
        ;;
    mysql|pgsql)
        set_param "DBHost" "$DB_HOST" "$CONF_FILE"
        set_param "DBName" "$DB_NAME" "$CONF_FILE"
        set_param "DBUser" "$DB_USER" "$CONF_FILE"
        set_param "DBPassword" "$DB_PASS" "$CONF_FILE"
        set_param "DBPort" "$DB_PORT" "$CONF_FILE"
        chmod 640 "$CONF_FILE"
        if id zabbix >/dev/null 2>&1; then
            chown root:zabbix "$CONF_FILE"
        fi
        ;;
esac

# ---------------------------------------------------------------------------
# 5. Firewall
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
# 6. SELinux (RHEL family)
# ---------------------------------------------------------------------------

if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" = "Enforcing" ]; then
    log "SELinux em modo Enforcing detectado."
    if rpm -q zabbix-selinux-policy >/dev/null 2>&1; then
        echo "  pacote zabbix-selinux-policy já instalado, contexto deve estar correto."
    else
        warn "SELinux está Enforcing e o pacote zabbix-selinux-policy não foi encontrado no repositório."
        warn "Se o serviço não subir, rode: semanage port -a -t zabbix_port_t -p tcp 10051 (ou ajuste manualmente)."
    fi
    if [ "$DB_ENGINE" != "sqlite" ] && [ "$DB_HOST_IS_LOCAL" != "y" ]; then
        warn "SELinux pode bloquear conexão de rede do proxy com o banco remoto. Se necessário: setsebool -P zabbix_can_network on"
    fi
fi

# ---------------------------------------------------------------------------
# 7. Habilita e inicia o serviço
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
echo " Banco de dados           : $DB_ENGINE"
if [ "$DB_ENGINE" = "sqlite" ]; then
    echo " Arquivo do banco          : $DB_FILE"
else
    echo " Host/Porta do banco       : ${DB_HOST}:${DB_PORT}"
    echo " Nome do banco             : $DB_NAME"
    echo " Usuário do banco          : $DB_USER"
fi
echo " Arquivo de config         : $CONF_FILE"
echo " Firewall                  : ${FIREWALL:-nenhum detectado/ajustado}"
echo " Status do serviço         : $STATUS"
echo "----------------------------------------------------------------"
echo " PRÓXIMO PASSO (fora deste script, do lado do Zabbix server):"
echo "   Administração > Proxies > Criar proxy"
echo "   Nome do proxy: $PROXY_NAME   |   Modo do proxy: Ativo"
echo " Sem isso, este proxy fica instalado mas nunca vai aparecer"
echo " como conectado no server."
echo "================================================================"
