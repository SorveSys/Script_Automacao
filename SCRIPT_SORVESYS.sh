#!/bin/bash
### Deploy - Servidor Central SorveSys (Empresa) ###

set -Eeuo pipefail

clear

echo "======================================================="
echo "       DEPLOY SORVEYS - SERVIDOR CENTRAL (AWS EC2)     "
echo "======================================================="

IP_ELASTICO="IP_SERVER"

DISCO_NOME="nvme1n1"
DISCO_DEV="/dev/$DISCO_NOME"

REPO_SITE="https://github.com/SorveSys/site-instituicional.git"
PASTA_SITE="$PWD/site-instituicional"

LINK_SQL="https://github.com/SorveSys/Banco_SorveSys/raw/refs/heads/main/Script_SorveSys.sql"

PASTA_DISCO="/mnt/dados_banco"
PASTA_DADOS="$PASTA_DISCO/mysql"
PASTA_INIT="/opt/sorvesys-db-init"

# Verifica permissões
if [ "$EUID" -ne 0 ]; then
    echo "ERRO: execute com permissão de administrador."
    echo "Utilize: sudo ./SorveSys"
    exit 1
fi

# Atualização do sistema
echo ""
echo "Atualizando sistema e instalando dependências..."

apt update
apt upgrade -y
apt install git wget curl -y

# Instalação do Docker
if ! command -v docker &> /dev/null; then
    echo "Instalando Docker..."

    apt install docker.io -y
fi

systemctl enable --now docker

echo ""
echo "======================================================="
echo "             CONFIGURAÇÃO DO DEPLOY                   "
echo "======================================================="

read -r -p "Deseja instalar/atualizar o Banco de Dados? (S/N) " RESP_DB

read -r -p "Deseja instalar/atualizar o Site Institucional? (S/N) " RESP_SITE



# ======================================================
# BANCO DE DADOS - RECRIAÇÃO COMPLETA
# ======================================================

if [[ "$RESP_DB" =~ ^[Ss]$ ]]; then

    echo ""
    echo "======================================================="
    echo "       RECRIANDO BANCO DE DADOS SORVEYS                "
    echo "======================================================="

    read -r -s -p "Defina a senha para o Banco de Dados (MySQL): " SENHA_BANCO
    echo ""

    if [ -z "$SENHA_BANCO" ]; then
        echo "ERRO: senha não pode estar vazia."
        exit 1
    fi

    # Verifica disco
    mkdir -p "$PASTA_DISCO"

    if [ ! -b "$DISCO_DEV" ]; then
        echo "ERRO: disco $DISCO_DEV não encontrado."
        exit 1
    fi

    TIPO_FS=$(blkid -o value -s TYPE "$DISCO_DEV" || true)

    if [ "$TIPO_FS" != "ext4" ]; then
        echo "ERRO: disco não está formatado em ext4."
        exit 1
    fi

    if ! mountpoint -q "$PASTA_DISCO"; then
        mount "$DISCO_DEV" "$PASTA_DISCO"
    fi

    UUID_DISCO=$(blkid -s UUID -o value "$DISCO_DEV")

    if ! grep -q "$UUID_DISCO" /etc/fstab; then
        echo "UUID=$UUID_DISCO $PASTA_DISCO ext4 defaults,nofail 0 2" >> /etc/fstab
    fi

    mkdir -p "$PASTA_DADOS"

    # Baixa SQL atualizado antes de apagar os dados
    echo ""
    echo "Baixando SQL atualizado do GitHub..."

    mkdir -p "$PASTA_INIT"

    wget -q -O "$PASTA_INIT/init.sql.tmp" "$LINK_SQL" || {
        echo "ERRO: falha ao baixar SQL do GitHub."
        exit 1
    }

    if ! grep -q "CREATE DATABASE sorvesys_db" "$PASTA_INIT/init.sql.tmp"; then
        echo "ERRO: SQL baixado não contém a criação do banco esperado."
        rm -f "$PASTA_INIT/init.sql.tmp"
        exit 1
    fi

    mv "$PASTA_INIT/init.sql.tmp" "$PASTA_INIT/init.sql"

    echo "SQL atualizado baixado com sucesso!"

    # Remove container antigo
    echo ""
    echo "Removendo container antigo..."

    docker rm -f sorvesys-db 2>/dev/null || true

    # Confirma que o disco está montado antes de apagar
    if ! mountpoint -q "$PASTA_DISCO"; then
        echo "ERRO: disco de dados não está montado."
        exit 1
    fi

    # Apaga dados antigos do MySQL
    echo ""
    echo "Apagando dados antigos do banco..."

    find "$PASTA_DADOS" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +

    echo "Dados antigos removidos!"

    # Baixa imagem MySQL
    echo ""
    echo "Baixando imagem MySQL..."

    docker pull mysql:8.0

    # Cria novo container
    echo ""
    echo "Criando novo container MySQL..."

    docker run -d \
        --name sorvesys-db \
        --restart unless-stopped \
        -e MYSQL_ROOT_PASSWORD="$SENHA_BANCO" \
        -e MYSQL_DATABASE=sorvesys_db \
        -p 3306:3306 \
        -v "$PASTA_DADOS":/var/lib/mysql \
        -v "$PASTA_INIT":/docker-entrypoint-initdb.d:ro \
        mysql:8.0

    # Aguarda inicialização
    echo ""
    echo "Aguardando inicialização do MySQL..."

    OK=0

    for i in $(seq 1 100); do

        if docker exec sorvesys-db mysqladmin ping \
            -uroot -p"$SENHA_BANCO" --silent 2>/dev/null; then

            OK=1
            break
        fi

        sleep 3
    done

    if [ "$OK" -eq 1 ]; then

        echo ""
        echo "MySQL iniciado!"

        echo "Verificando tabelas criadas..."

        docker exec sorvesys-db mysql \
            -uroot -p"$SENHA_BANCO" \
            -e "USE sorvesys_db; SHOW TABLES;"

        echo ""
        echo "Banco SorveSys recriado com sucesso!"

    else

        echo ""
        echo "ERRO: MySQL não iniciou."
        docker logs sorvesys-db --tail 40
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

    # Baixa ou atualiza repositório
    echo ""
    echo "Baixando e atualizando o Site..."

    if [ -d "$PASTA_SITE" ]; then

        git -C "$PASTA_SITE" pull --ff-only

    else

        git clone "$REPO_SITE" "$PASTA_SITE"

    fi

    cd "$PASTA_SITE"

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

    # Remove container antigo
    echo ""
    echo "Removendo container antigo do site..."

    docker rm -f sorvesys-site 2>/dev/null || true

    # Remove imagem antiga
    echo "Removendo imagem antiga do site..."

    docker rmi -f site-instituicional:1.0 2>/dev/null || true

    # Constrói nova imagem
    echo ""
    echo "Construindo nova imagem do Site..."

    docker build -t site-instituicional:1.0 .

    # Cria novo container
    echo ""
    echo "Criando novo container do Site..."

    docker run -d \
        --name sorvesys-site \
        --restart unless-stopped \
        -p 80:3333 \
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

    echo ""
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
echo "       DEPLOY SORVEYS FINALIZADO!                     "
echo "======================================================="

echo ""
echo "Containers configurados:"
echo "- sorvesys-db"
echo "- sorvesys-site"

echo ""
echo "Para acompanhar os logs:"
echo "docker logs -f sorvesys-db"
echo "docker logs -f sorvesys-site"

echo ""
