
#!/bin/bash

### Deploy Automático - SorveSys (Relatórios Preditivos) ###
#
# Autor: Nicolas
# Uso: sudo bash script_nicolas.sh
#
# Log: /var/log/sorvesys-relatorios.log

set -e
set -o pipefail

# ======================================================
# CONFIGURAÇÕES
# ======================================================

REPO="https://github.com/SorveSys/CODIGOS_CAPTURAS.git"
REPO_BRANCH="${REPO_BRANCH:-feat/relatorio-preditivo}"

PASTA_REPO="/opt/sorvesys-relatorios"
PASTA_APP="$PASTA_REPO/codigos_Nicolas"

PASTA_CONFIG="/etc/sorvesys"
ARQUIVO_ENV="$PASTA_CONFIG/relatorios.env"

IMAGEM="sorvesys-relatorios:1.0"
CONTAINER="sorvesys-relatorios"

LOG="/var/log/sorvesys-relatorios.log"

API_PORT="${API_PORT:-8000}"

SMTP_HOST="${SMTP_HOST:-smtp.gmail.com}"
SMTP_PORT="${SMTP_PORT:-587}"
SMTP_FROM_NAME="${SMTP_FROM_NAME:-SorveSys}"
SMTP_TIMEOUT="${SMTP_TIMEOUT:-30}"

TZ="${TZ:-America/Sao_Paulo}"

# ======================================================
# FUNÇÕES AUXILIARES
# ======================================================

falhar() {
    echo "[ERRO] $1"
    exit 1
}

executar() {
    local msg="$1"
    shift

    echo "--- $(date '+%F %T') \$ $*" >> "$LOG"

    if ! "$@" >> "$LOG" 2>&1; then
        echo "[ERRO] $msg"
        echo "------ Últimas linhas do log ------"
        tail -n 20 "$LOG"
        echo "-----------------------------------"
        exit 1
    fi
}

buscar_configuracao() {
    local chave="$1"

    if [ -f "$ARQUIVO_ENV" ]; then
        sed -n "s/^${chave}=//p" "$ARQUIVO_ENV" | head -n 1
    fi
}

validar_porta() {
    local porta="$1"

    [[ "$porta" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$porta >= 1 && 10#$porta <= 65535 ))
}

# ======================================================
# INICIALIZAÇÃO
# ======================================================

echo "======================================================="
echo "       INSTALAÇÃO - SORVESYS RELATÓRIOS PREDITIVOS      "
echo "======================================================="
echo "Configurando microsserviço de geração de relatórios..."
echo ""

if [ "$EUID" -ne 0 ]; then
    falhar "Execute com sudo bash script_nicolas.sh."
fi

touch "$LOG"
chmod 600 "$LOG"

validar_porta "$API_PORT" || falhar "API_PORT inválida."
validar_porta "$SMTP_PORT" || falhar "SMTP_PORT inválida."

# ======================================================
# ETAPA 1 - CREDENCIAIS
# ======================================================

echo "[1/7] Configurando credenciais..."

# Reaproveita credenciais em reinstalações.

SMTP_USER="${SMTP_USER:-$(buscar_configuracao SMTP_USER)}"
SMTP_PASSWORD="${SMTP_PASSWORD:-$(buscar_configuracao SMTP_PASSWORD)}"
API_KEY="${API_KEY:-$(buscar_configuracao API_KEY)}"

if [ -z "$SMTP_USER" ]; then
    if [ -t 0 ]; then
        read -r -p "E-mail remetente SMTP: " SMTP_USER
    fi
fi

if [ -z "$SMTP_PASSWORD" ]; then
    if [ -t 0 ]; then
        read -r -s -p "Senha de aplicativo SMTP: " SMTP_PASSWORD
        echo ""
    fi
fi

if [ -z "$API_KEY" ]; then
    if [ -t 0 ]; then
        read -r -s -p "API Key compartilhada com o Node.js: " API_KEY
        echo ""
    fi
fi

[ -n "$SMTP_USER" ] || falhar "SMTP_USER não informado."
[ -n "$SMTP_PASSWORD" ] || falhar "SMTP_PASSWORD não informado."
[ -n "$API_KEY" ] || falhar "API_KEY não informada."

[ "${#API_KEY}" -ge 32 ] || falhar "API Key muito curta."

for valor in "$SMTP_USER" "$SMTP_PASSWORD" "$API_KEY" \
    "$SMTP_HOST" "$SMTP_FROM_NAME" "$SMTP_TIMEOUT" "$TZ"; do

    if [[ "$valor" == *$'\n'* || "$valor" == *$'\r'* ]]; then
        falhar "Configuração contém quebra de linha inválida."
    fi

done

echo "   Credenciais configuradas."

# ======================================================
# ETAPA 2 - DEPENDÊNCIAS
# ======================================================

echo "[2/7] Instalando dependências do sistema..."

export DEBIAN_FRONTEND=noninteractive

executar "Falha ao atualizar pacotes." \
    apt-get update -y

executar "Falha ao instalar dependências." \
    apt-get install -y git curl ca-certificates iproute2

if ! command -v docker &> /dev/null; then

    echo "   Instalando Docker..."

    executar "Falha ao instalar Docker." \
        apt-get install -y docker.io

else

    echo "   Docker já instalado."

fi

executar "Falha ao iniciar Docker." \
    systemctl enable --now docker

echo "   Dependências instaladas."

# ======================================================
# ETAPA 3 - REPOSITÓRIO
# ======================================================

echo "[3/7] Baixando código do microsserviço..."

if [ -d "$PASTA_REPO/.git" ]; then

    echo "   Atualizando repositório existente..."

    executar "Falha ao buscar branch remota." \
        git -C "$PASTA_REPO" fetch origin "$REPO_BRANCH"

    executar "Falha ao selecionar branch." \
        git -C "$PASTA_REPO" checkout "$REPO_BRANCH"

    executar "Falha ao atualizar branch." \
        git -C "$PASTA_REPO" pull --ff-only origin "$REPO_BRANCH"

else

    if [ -e "$PASTA_REPO" ]; then
        falhar "Diretório $PASTA_REPO existe, mas não é um repositório Git."
    fi

    executar "Falha ao clonar repositório." \
        git clone \
        --branch "$REPO_BRANCH" \
        --single-branch \
        "$REPO" \
        "$PASTA_REPO"

fi

cd "$PASTA_APP" || falhar "Diretório codigos_Nicolas não encontrado."

for arquivo in \
    Dockerfile \
    .dockerignore \
    requirements.txt \
    app.py \
    services/__init__.py \
    services/gerar_grafico.py \
    services/gerar_relatorio.py \
    services/enviar_email.py \
    assets/LOGO_SORVESYS.png \
    assets/LOGO_RELATORIO.png
do

    [ -f "$arquivo" ] || falhar "Arquivo obrigatório ausente: $arquivo"

done

echo "   Branch: $REPO_BRANCH"
echo "   Código disponível em: $PASTA_APP"

# ======================================================
# ETAPA 4 - ARQUIVO DE CONFIGURAÇÃO
# ======================================================

echo "[4/7] Configurando ambiente do microsserviço..."

mkdir -p "$PASTA_CONFIG"

umask 077

ARQUIVO_TEMP=$(mktemp "$PASTA_CONFIG/relatorios.env.XXXXXX")

cat > "$ARQUIVO_TEMP" << EOF
SMTP_HOST=$SMTP_HOST
SMTP_PORT=$SMTP_PORT
SMTP_USER=$SMTP_USER
SMTP_PASSWORD=$SMTP_PASSWORD
SMTP_FROM_NAME=$SMTP_FROM_NAME
SMTP_TIMEOUT=$SMTP_TIMEOUT
API_KEY=$API_KEY
TZ=$TZ
PYTHONUNBUFFERED=1
MPLBACKEND=Agg
EOF

chmod 600 "$ARQUIVO_TEMP"

mv -f "$ARQUIVO_TEMP" "$ARQUIVO_ENV"

umask 022

echo "   Configuração salva em: $ARQUIVO_ENV"

# ======================================================
# ETAPA 5 - BUILD DOCKER
# ======================================================

echo "[5/7] Construindo imagem Docker..."

executar "Falha na construção da imagem Docker." \
    docker build \
    -t "$IMAGEM" \
    -f Dockerfile \
    .

echo "   Imagem construída: $IMAGEM"

# ======================================================
# ETAPA 6 - CONTAINER
# ======================================================

echo "[6/7] Inicializando microsserviço..."

# Remove o container anterior somente após o build.

if docker container inspect "$CONTAINER" > /dev/null 2>&1; then

    echo "   Removendo container anterior..."

    executar "Falha ao remover container anterior." \
        docker rm -f "$CONTAINER"

fi

executar "Falha ao iniciar microsserviço." \
    docker run -d \
    --name "$CONTAINER" \
    --restart unless-stopped \
    --env-file "$ARQUIVO_ENV" \
    --publish "$API_PORT:8000" \
    --security-opt no-new-privileges:true \
    --cap-drop ALL \
    --log-driver json-file \
    --log-opt max-size=10m \
    --log-opt max-file=3 \
    "$IMAGEM"

echo "   Container iniciado."

# ======================================================
# ETAPA 7 - HEALTH CHECK
# ======================================================

echo "[7/7] Verificando disponibilidade da API..."

API_DISPONIVEL=false

for tentativa in $(seq 1 30); do

    if curl --fail --silent \
        --max-time 3 \
        "http://127.0.0.1:$API_PORT/health" \
        > /dev/null 2>&1; then

        API_DISPONIVEL=true
        break

    fi

    echo "   Aguardando API... ($tentativa/30)"

    sleep 2

done

if [ "$API_DISPONIVEL" != "true" ]; then

    echo "------ Logs do container ------"
    docker logs --tail 30 "$CONTAINER" 2>&1 || true

    falhar "Microsserviço não respondeu ao health check."

fi

# ======================================================
# INFORMAÇÕES DA INSTALAÇÃO
# ======================================================

HOST_IP=$(ip -4 route get 1.1.1.1 2>/dev/null \
    | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' \
    || true)

if [ -z "$HOST_IP" ]; then
    HOST_IP=$(hostname -I | awk '{print $1}')
fi

echo ""
echo "======================================================="
echo "              INSTALAÇÃO CONCLUÍDA!                    "
echo "======================================================="
echo ""
echo "Microsserviço: SorveSys Relatórios Preditivos"
echo "Container:     $CONTAINER"
echo "Imagem:        $IMAGEM"
echo "Branch:        $REPO_BRANCH"
echo "IP detectado:  $HOST_IP"
echo "Porta:         $API_PORT"
echo ""
echo "API:"
echo "  http://$HOST_IP:$API_PORT"
echo ""
echo "Health Check:"
echo "  http://$HOST_IP:$API_PORT/health"
echo ""
echo "Endpoints:"
echo "  POST /relatorios/gerar"
echo "  POST /relatorios/enviar"
echo ""
echo "Configuração necessária no backend Node.js:"
echo ""
echo "  RELATORIOS_API_URL=http://$HOST_IP:$API_PORT"
echo "  RELATORIOS_API_KEY=<mesma API Key informada>"
echo "  RELATORIOS_API_TIMEOUT=120000"
echo ""
echo "Monitoramento:"
echo "  sudo docker logs -f $CONTAINER"
echo "  sudo docker stats $CONTAINER"
echo "  sudo docker restart $CONTAINER"
echo ""
echo "Log da instalação:"
echo "  $LOG"
echo ""
echo "======================================================="
echo ""

docker ps \
    --filter "name=$CONTAINER" \
    --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

echo ""
echo "--- Resposta do Health Check ---"

curl --fail --silent \
    --max-time 5 \
    "http://127.0.0.1:$API_PORT/health"

echo ""
echo ""
echo "--- Últimas linhas do container ---"

docker logs --tail 5 "$CONTAINER" 2>&1
