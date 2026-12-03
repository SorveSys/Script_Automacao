#!/bin/bash
### Deploy Automático - Praça de Pedágio SorveSys (Versão Bernardino) ###
#
# Versão separada do SCRIPT_PEDAGIO.sh utilizando exclusivamente:
#   - codigos_Bernardino/Dockerfile.bernardino
#   - codigos_Bernardino/captura_berna.py
#   - codigos_Bernardino/coletor_berna.jar
#
# Mantém o SCRIPT_PEDAGIO.sh original intacto para os demais integrantes.
#
# Uso:
#   sudo DB_PASSWORD='sua_senha' ./script_bernardino.sh     (sem perguntas)
#   sudo ./script_bernardino.sh                             (pergunta a senha)

REPO_CAPTURA="${REPO_CAPTURA:-https://github.com/SorveSys/CODIGOS_CAPTURAS.git}"
PASTA_CAPTURA="/opt/sorvesys-captura-bernardino"
PASTA_CONFIG="/etc/sorvesys"
PASTA_BUFFER="/var/lib/sorvesys"
ARQUIVO_ENV="$PASTA_CONFIG/captura_bernardino.env"
IMAGEM="sorvesys-captura-bernardino:3.0"
LOG="/var/log/sorvesys-coleta-bernardino.log"

DB_HOST="${DB_HOST:-35.171.71.79}"
DB_USER="${DB_USER:-agente_pedagio}"
DB_NAME="${DB_NAME:-sorvesys_db}"
DB_PORT=3306
TZ="${TZ:-America/Sao_Paulo}"
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"
SLACK_LEITURAS_LIMITE="${SLACK_LEITURAS_LIMITE:-3}"
NET_TEST_HOST="${NET_TEST_HOST:-}"
NET_TEST_PORT="${NET_TEST_PORT:-}"
INTERVALO_COLETA_MS="${INTERVALO_COLETA_MS:-5000}"
INTERVALO_COLETA_SEG="${INTERVALO_COLETA_SEG:-30}"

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
        echo "------ últimas linhas de $LOG ------"
        tail -n 20 "$LOG"
        echo "------------------------------------"
        exit 1
    fi
}

clear
echo "======================================================="
echo "  INICIANDO INSTALAÇÃO - SORVESYS CAPTURA (BERNARDINO) "
echo "======================================================="
echo "Configurando ambiente de monitoramento de hardware..."

if [ "$EUID" -ne 0 ]; then
    echo "Por favor, execute com permissão de administrador: sudo ./script_bernardino.sh"
    exit 1
fi

touch "$LOG" && chmod 600 "$LOG" || falhar "Não consegui criar o log $LOG."

if [ -z "${DB_PASSWORD:-}" ]; then
    if [ -t 0 ]; then
        read -r -s -p "Senha do usuário '$DB_USER' no banco: " DB_PASSWORD
        echo ""
    fi
    [ -n "${DB_PASSWORD:-}" ] || falhar "Defina DB_PASSWORD (ex.: sudo DB_PASSWORD='...' ./script_bernardino.sh)."
fi

if [ -z "${SLACK_WEBHOOK_URL:-}" ] && [ -t 0 ]; then
    read -r -p "URL do Webhook do Slack (Enter para pular): " SLACK_WEBHOOK_URL
fi
if [ -z "${SLACK_WEBHOOK_URL:-}" ]; then
    echo "   ⚠️  SLACK_WEBHOOK_URL não informada: alertas no Slack ficarão desativados."
fi

echo "[1/5] Instalando dependências base (git, docker)... (log: $LOG)"
export DEBIAN_FRONTEND=noninteractive
if ! apt-get update -y >> "$LOG" 2>&1; then
    echo "   ⚠️  apt-get update falhou (veja $LOG). Tentando instalar mesmo assim..."
fi
executar "Falha ao instalar pacotes (apt)." apt-get install -y git curl iproute2
if ! command -v docker &> /dev/null; then
    executar "Falha ao instalar o Docker." apt-get install -y docker.io
fi
executar "Não consegui iniciar o Docker." systemctl enable --now docker

echo "[2/5] Baixando os agentes de captura (Versão Bernardino) do GitHub..."
if [ -d "$PASTA_CAPTURA/.git" ]; then
    executar "git pull falhou." git -C "$PASTA_CAPTURA" pull
else
    rm -rf "$PASTA_CAPTURA"
    executar "git clone falhou ($REPO_CAPTURA)." git clone "$REPO_CAPTURA" "$PASTA_CAPTURA"
fi

cd "$PASTA_CAPTURA" || falhar "Pasta $PASTA_CAPTURA não existe."

for arquivo in requirements.txt codigos_Bernardino/Dockerfile.bernardino codigos_Bernardino/captura_berna.py codigos_Bernardino/coletor_berna.jar; do
    [ -f "$arquivo" ] || falhar "'$arquivo' não encontrado em $PASTA_CAPTURA."
done

echo "[3/5] Descobrindo o IP desta máquina e testando o banco..."
if [ -z "${HOST_IP:-}" ]; then
    DB_IP=$(getent ahostsv4 "$DB_HOST" 2>/dev/null | awk '{print $1; exit}')
    DB_IP="${DB_IP:-$DB_HOST}"
    HOST_IP=$(ip -4 route get "$DB_IP" 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')
    [ -n "$HOST_IP" ] || HOST_IP=$(hostname -I | awk '{print $1}')
fi
[ -n "$HOST_IP" ] || falhar "Não consegui descobrir o IP da máquina. Rode com HOST_IP=<ip>."

echo "   IP desta máquina (HOST_IP): $HOST_IP"
echo "   Banco: $DB_HOST:$DB_PORT (usuário $DB_USER, base $DB_NAME)"

if timeout 5 bash -c "exec 3<>/dev/tcp/$DB_HOST/$DB_PORT" 2>/dev/null; then
    echo "   ✅ Porta $DB_PORT do banco acessível."
else
    echo "   ⚠️  Não consegui abrir $DB_HOST:$DB_PORT. Os coletores usarão o buffer local até reconectar."
fi

mkdir -p "$PASTA_CONFIG" "$PASTA_BUFFER"
umask 077
cat > "$ARQUIVO_ENV" << EOF
DB_HOST=$DB_HOST
DB_PORT=$DB_PORT
DB_USER=$DB_USER
DB_PASS=$DB_PASSWORD
DB_PASSWORD=$DB_PASSWORD
DB_NAME=$DB_NAME
HOST_IP=$HOST_IP
TZ=$TZ
SLACK_WEBHOOK_URL=$SLACK_WEBHOOK_URL
SLACK_LEITURAS_LIMITE=$SLACK_LEITURAS_LIMITE
NET_TEST_HOST=$NET_TEST_HOST
NET_TEST_PORT=$NET_TEST_PORT
INTERVALO_COLETA_MS=$INTERVALO_COLETA_MS
INTERVALO_COLETA_SEG=$INTERVALO_COLETA_SEG
BUFFER_LOCAL_PATH=/var/lib/sorvesys/buffer_py.jsonl
BUFFER_JAVA_PATH=/var/lib/sorvesys/buffer_java.jsonl
PYTHONUNBUFFERED=1
EOF
chmod 600 "$ARQUIVO_ENV"
umask 022

echo "[4/5] Construindo a imagem $IMAGEM (usa codigos_Bernardino/Dockerfile.bernardino)..."
executar "docker build falhou." docker build -t "$IMAGEM" -f codigos_Bernardino/Dockerfile.bernardino .

echo "[5/5] Iniciando os agentes de monitoramento (Versão Bernardino)..."
docker rm -f sorvesys-captura sorvesys-captura-py sorvesys-captura-java >> "$LOG" 2>&1

docker run -d --name sorvesys-captura-py \
    --net=host --restart unless-stopped \
    -v "$PASTA_BUFFER":/var/lib/sorvesys \
    --env-file "$ARQUIVO_ENV" \
    "$IMAGEM" python3 -u captura_berna.py >> "$LOG" 2>&1 || falhar "Não consegui iniciar o container Python (veja $LOG)."

docker run -d --name sorvesys-captura-java \
    --net=host --restart unless-stopped \
    -v "$PASTA_BUFFER":/var/lib/sorvesys \
    --env-file "$ARQUIVO_ENV" \
    "$IMAGEM" java -jar coletor_berna.jar >> "$LOG" 2>&1 || falhar "Não consegui iniciar o container Java (veja $LOG)."

sleep 8

echo "======================================================="
echo "INSTALAÇÃO CONCLUÍDA (VERSÃO BERNARDINO)!"
echo "IP desta máquina: $HOST_IP"
echo "Buffer offline persistido em: $PASTA_BUFFER"
echo ""
echo "Acompanhar:"
echo "  sudo docker logs -f sorvesys-captura-py"
echo "  sudo docker logs -f sorvesys-captura-java"
echo "Log da instalação: $LOG"
echo "======================================================="
docker ps --filter "name=sorvesys-captura" --format "table {{.Names}}\t{{.Status}}"
