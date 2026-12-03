#!/bin/bash
### Deploy - Servidor Central SorveSys (Empresa) ###

set -Eeuo pipefail

clear

echo "======================================================="
echo "       DEPLOY SORVESYS - SERVIDOR CENTRAL (AWS EC2)    "
echo "======================================================="

IP_ELASTICO="IP_SERVER"

DISCO_NOME="nvme1n1"
DISCO_DEV="/dev/$DISCO_NOME"

REPO_SITE="https://github.com/SorveSys/site-instituicional.git"
BRANCH_SITE="main"
PASTA_SITE="$PWD/site-instituicional"

LINK_SQL="https://github.com/SorveSys/Banco_SorveSys/raw/refs/heads/main/Script_SorveSys.sql"

PASTA_DISCO="/dados"
PASTA_DADOS="$PASTA_DISCO/mysql"
PASTA_INIT="/opt/sorvesys-db-init"

# ======================================================
# VERIFICAÇÃO DE PERMISSÕES
# ======================================================

if [ "$EUID" -ne 0 ]; then
    echo "ERRO: execute com permissão de administrador."
    echo "Utilize: sudo bash SCRIPT_SORVESYS.sh"
    exit 1
fi

# ======================================================
# ATUALIZAÇÃO DO SISTEMA
# ======================================================

echo ""
echo "Atualizando sistema e instalando dependências..."

apt update
apt upgrade -y
apt install git wget curl -y

# ======================================================
# CONFIGURAÇÃO DO DISCO ADICIONAL
# ======================================================

echo ""
echo "======================================================="
echo "          CONFIGURANDO DISCO ADICIONAL                 "
echo "======================================================="

if [ ! -b "$DISCO_DEV" ]; then
    echo "ERRO: disco $DISCO_DEV não encontrado."
    exit 1
fi

TIPO_FS=$(blkid -o value -s TYPE "$DISCO_DEV" || true)

if [ "$TIPO_FS" != "ext4" ]; then
    echo "ERRO: disco não está formatado em ext4."
    exit 1
fi

UUID_DISCO=$(blkid -s UUID -o value "$DISCO_DEV")

echo "Disco identificado: $DISCO_DEV"
echo "UUID: $UUID_DISCO"

mkdir -p "$PASTA_DISCO"

# Verifica se o disco está montado no caminho antigo
if mountpoint -q /mnt/dados_banco; then
    echo "ERRO: existe uma montagem no caminho antigo."
    echo "Pare os containers que utilizam esse disco e desmonte"
    echo "/mnt/dados_banco antes de continuar."
    exit 1
fi

# Backup do fstab
cp /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d-%H%M%S)"

# Remove configurações anteriores referentes ao disco
awk -v uuid="UUID=$UUID_DISCO" \
    -v destino="$PASTA_DISCO" \
    -v antigo="/mnt/dados_banco" \
    -v dispositivo="$DISCO_DEV" '
    /^[[:space:]]*#/ || NF == 0 {
        print
        next
    }
    $1 != uuid && $1 != dispositivo &&
    $2 != destino && $2 != antigo {
        print
    }
' /etc/fstab > /etc/fstab.sorvesys.tmp

cat /etc/fstab.sorvesys.tmp > /etc/fstab
rm -f /etc/fstab.sorvesys.tmp

# Registra montagem permanente
echo "UUID=$UUID_DISCO $PASTA_DISCO ext4 defaults,nofail 0 2" \
    >> /etc/fstab

systemctl daemon-reload

# Monta o disco
if ! mountpoint -q "$PASTA_DISCO"; then
    mount "$PASTA_DISCO"
fi

# Função para validar o disco
validar_disco() {

    if ! mountpoint -q "$PASTA_DISCO"; then
        echo "ERRO: disco adicional não está montado."
        exit 1
    fi

    UUID_MONTADO=$(findmnt -n -o UUID --mountpoint "$PASTA_DISCO")

    if [ "$UUID_MONTADO" != "$UUID_DISCO" ]; then
        echo "ERRO: disco incorreto montado em $PASTA_DISCO."
        exit 1
    fi
}

validar_disco

mkdir -p "$PASTA_DADOS"

echo "Disco montado corretamente!"

df -h "$PASTA_DISCO"

# ======================================================
# CONFIGURAÇÃO DO DOCKER E SYSTEMD
# ======================================================

echo ""
echo "Configurando dependência de montagem do Docker..."

mkdir -p /etc/systemd/system/docker.service.d

cat > /etc/systemd/system/docker.service.d/sorvesys-storage.conf << 'EOF'
[Unit]
RequiresMountsFor=/dados
EOF

systemctl daemon-reload

# Instalação do Docker
if ! command -v docker &> /dev/null; then

    echo "Instalando Docker..."

    apt install docker.io -y

fi

systemctl daemon-reload
systemctl enable --now docker

echo "Docker configurado com sucesso!"

# ======================================================
# CONFIGURAÇÃO DO DEPLOY
# ======================================================

echo ""
echo "======================================================="
echo "             CONFIGURAÇÃO DO DEPLOY                   "
echo "======================================================="

read -r -p "Deseja RECRIAR o Banco de Dados? (S/N) " RESP_DB

read -r -p "Deseja instalar/atualizar o Site Institucional? (S/N) " RESP_SITE

# ======================================================
# BANCO DE DADOS - RECRIAÇÃO COMPLETA
# ======================================================

if [[ "$RESP_DB" =~ ^[Ss]$ ]]; then

    echo ""
    echo "======================================================="
    echo "       RECRIANDO BANCO DE DADOS SORVESYS               "
    echo "======================================================="

    echo "ATENÇÃO: todos os dados atuais do MySQL serão apagados."

    read -r -p "Confirma a exclusão dos dados? (S/N) " CONFIRMA_DB

    if [[ ! "$CONFIRMA_DB" =~ ^[Ss]$ ]]; then
        echo "Operação cancelada."
        exit 1
    fi

    read -r -s -p "Defina a senha para o Banco de Dados (MySQL): " SENHA_BANCO

    echo ""

    if [ -z "$SENHA_BANCO" ]; then
        echo "ERRO: senha não pode estar vazia."
        exit 1
    fi

    validar_disco

    # Baixa SQL atualizado
    echo ""
    echo "Baixando SQL atualizado do GitHub..."

    mkdir -p "$PASTA_INIT"

    wget -q -O "$PASTA_INIT/init.sql.tmp" "$LINK_SQL" || {
        echo "ERRO: falha ao baixar SQL do GitHub."
        exit 1
    }

    if ! grep -q "CREATE DATABASE sorvesys_db" \
        "$PASTA_INIT/init.sql.tmp"; then

        echo "ERRO: SQL não contém a criação do banco esperado."

        rm -f "$PASTA_INIT/init.sql.tmp"

        exit 1

    fi

    if ! grep -Eiq 'CREATE[[:space:]]+TABLE[[:space:]]+(IF[[:space:]]+NOT[[:space:]]+EXISTS[[:space:]]+)?`?concessionaria`?[[:space:]]*\(' \
        "$PASTA_INIT/init.sql.tmp"; then

        echo "ERRO: SQL baixado não contém a tabela concessionaria."

        rm -f "$PASTA_INIT/init.sql.tmp"

        exit 1

    fi

    mv "$PASTA_INIT/init.sql.tmp" "$PASTA_INIT/init.sql"

    echo "SQL atualizado baixado com sucesso!"

    # Baixa imagem antes de apagar os dados
    echo ""
    echo "Baixando imagem MySQL..."

    docker pull mysql:8.0

    # Remove container antigo
    echo ""
    echo "Removendo container antigo..."

    if docker container inspect sorvesys-db >/dev/null 2>&1; then
        docker stop -t 60 sorvesys-db
        docker rm sorvesys-db
    fi

    # Confirma novamente a montagem
    validar_disco

    if [ "$(realpath "$PASTA_DADOS")" != "/dados/mysql" ]; then
        echo "ERRO: caminho de dados inválido."
        exit 1
    fi

    # Apaga dados antigos
    echo ""
    echo "Apagando dados antigos do banco..."

    find "$PASTA_DADOS" \
        -mindepth 1 \
        -maxdepth 1 \
        -exec rm -rf -- {} +

    echo "Dados antigos removidos!"

    # Cria novo container
    echo ""
    echo "Criando novo container MySQL..."

    docker run -d \
        --name sorvesys-db \
        --restart unless-stopped \
        -e MYSQL_ROOT_PASSWORD="$SENHA_BANCO" \
        -e MYSQL_DATABASE=sorvesys_db \
        -p 3306:3306 \
        --mount "type=bind,source=$PASTA_DADOS,target=/var/lib/mysql" \
        --mount "type=bind,source=$PASTA_INIT,target=/docker-entrypoint-initdb.d,readonly" \
        mysql:8.0

    # Aguarda inicialização
    echo ""
    echo "Aguardando inicialização do MySQL..."

    OK=0

    for i in $(seq 1 100); do

        if docker exec \
            -e MYSQL_PWD="$SENHA_BANCO" \
            sorvesys-db mysql \
            --protocol=TCP \
            -h127.0.0.1 \
            -uroot \
            -D sorvesys_db \
            -e "SELECT 1 FROM concessionaria LIMIT 1;" \
            >/dev/null 2>&1; then

            OK=1
            break

        fi

        sleep 3

    done

    if [ "$OK" -eq 1 ]; then

        echo ""
        echo "MySQL iniciado!"

        echo "Verificando tabelas criadas..."

        docker exec \
            -e MYSQL_PWD="$SENHA_BANCO" \
            sorvesys-db mysql \
            -uroot \
            -e "USE sorvesys_db; SHOW TABLES;"

        echo ""
        echo "Verificando armazenamento do MySQL..."

        docker inspect sorvesys-db \
            --format '{{range .Mounts}}{{println .Source "->" .Destination}}{{end}}'

        echo ""
        echo "Banco SorveSys recriado com sucesso!"

    else

        echo ""
        echo "ERRO: MySQL não iniciou corretamente."
        echo "Verifique também a criação da tabela concessionaria."

        docker logs sorvesys-db --tail 60

        exit 1

    fi

else

    echo "Instalação do banco ignorada."

fi

# ======================================================
# SITE INSTITUCIONAL
# ======================================================

if [[ "$RESP_SITE" =~ ^[Ss]$ ]]; then

    echo ""
    echo "======================================================="
    echo "          INSTALAÇÃO DO SITE INSTITUCIONAL             "
    echo "======================================================="

    echo ""
    echo "Baixando e atualizando o Site..."
    echo "Branch utilizada: $BRANCH_SITE"

    if [ -d "$PASTA_SITE/.git" ]; then

        git -C "$PASTA_SITE" fetch origin

        git -C "$PASTA_SITE" checkout "$BRANCH_SITE"

        git -C "$PASTA_SITE" pull --ff-only origin "$BRANCH_SITE"

    else

        git clone \
            --branch "$BRANCH_SITE" \
            --single-branch \
            "$REPO_SITE" "$PASTA_SITE"

    fi

    cd "$PASTA_SITE"

    echo "Commit utilizado no deploy:"

    git log -1 --oneline

    # Criação do Dockerfile
    echo ""
    echo "Configurando Dockerfile..."

    cat > Dockerfile << 'EOF'
FROM node:20-alpine

WORKDIR /app

COPY . .

RUN npm install

EXPOSE 3333

CMD ["npm", "start"]
EOF

    # Arquivos ignorados no build
    cat > .dockerignore << 'EOF'
node_modules
.git
EOF

    # Constrói nova imagem antes de parar o site
    echo ""
    echo "Construindo nova imagem do Site..."

    docker build --no-cache -t site-instituicional:1.0 .

    # Remove container antigo
    echo ""
    echo "Removendo container antigo do site..."

    docker rm -f sorvesys-site 2>/dev/null || true

    # Cria novo container
    echo ""
    echo "Criando novo container do Site..."

    docker run -d \
        --name sorvesys-site \
        --restart unless-stopped \
        -p 80:3333 \
        -e PYTHON_API_URL="http://52.207.218.172:5000" \
        site-instituicional:1.0

    # Verifica inicialização
    sleep 5

    if [ "$(docker inspect -f '{{.State.Running}}' sorvesys-site)" = "true" ]; then

        echo ""
        echo "Site iniciado com sucesso!"

        echo "Acesse: http://$IP_ELASTICO"

    else

        echo ""
        echo "ERRO: o Site não iniciou."

        docker logs sorvesys-site --tail 30

        exit 1

    fi

else

    echo "Instalação do Site ignorada."

fi

# ======================================================
# FINALIZAÇÃO
# ======================================================

echo ""
echo "======================================================="
echo "             STATUS DOS CONTAINERS                    "
echo "======================================================="

docker ps -a

echo ""
echo "======================================================="
echo "             ARMAZENAMENTO DO BANCO                    "
echo "======================================================="

findmnt --mountpoint "$PASTA_DISCO"

df -h "$PASTA_DISCO"

echo ""
echo "======================================================="
echo "       DEPLOY SORVESYS FINALIZADO!                     "
echo "======================================================="

echo ""
echo "Containers configurados:"
echo "- sorvesys-db"
echo "- sorvesys-site"

echo ""
echo "Diretório permanente do MySQL:"
echo "$PASTA_DADOS"

echo ""
echo "Para acompanhar os logs:"
echo "sudo docker logs -f sorvesys-db"
echo "sudo docker logs -f sorvesys-site"

echo ""
