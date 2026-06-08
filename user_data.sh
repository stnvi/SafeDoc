#!/bin/bash
# =============================================================
# SafeDoc Lite — User Data para EC2 (Amazon Linux 2023)
# Variables inyectadas por Terraform via templatefile()
# Compatible con IMDSv2 (tokens requeridos en AL2023)
# =============================================================

set -e

exec > >(tee /var/log/user-data.log | logger -t user-data -s) 2>&1

APP_DIR="/opt/safedoc"
ENV_DIR="/etc/safedoc"
ENV_FILE="$ENV_DIR/env"
UNZIP_DIR="/home/ec2-user/safedoc"
SCHEMA_FILE="$UNZIP_DIR/schema.sql"
ZIP_FILE="/home/ec2-user/safedoc_app.zip"

echo "[SafeDoc] Limpiando procesos previos..."
sudo systemctl stop safedoc || true
sudo pkill -f gunicorn || true
sudo pkill -f python3 || true

echo "[SafeDoc] === INICIO user-data $(date) ==="

echo "[SafeDoc] Obteniendo token IMDSv2..."
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")

_imds() {
    curl -s -H "X-aws-ec2-metadata-token: $TOKEN" \
        "http://169.254.169.254/latest/meta-data/$1"
}

AWS_REGION=$(_imds placement/region)
PUBLIC_IP=$(_imds public-ipv4)
echo "[SafeDoc]   Region=$AWS_REGION  PublicIP=$PUBLIC_IP"

echo "[SafeDoc] Instalando paquetes del sistema..."
dnf update -y
dnf install -y python3 python3-pip python3-virtualenv nginx mariadb105 nano unzip

echo "[SafeDoc] Creando directorio de configuracion..."
mkdir -p "$ENV_DIR"
chown -R ec2-user:ec2-user "$ENV_DIR"

echo "[SafeDoc] Escribiendo variables de entorno..."
cat > "$ENV_FILE" << ENVEOF
DB_HOST=${db_endpoint}
DB_USER=${db_user}
DB_PASSWORD=${db_pass}
DB_NAME=safedocdb
S3_BUCKET=${bucket_docs}
SQS_URL=${sqs_url}
AWS_DEFAULT_REGION=$AWS_REGION
FLASK_SECRET_KEY=${FLASK_SECRET_KEY}
PORT=8000
ENVEOF
chmod 600 "$ENV_FILE"
echo "[SafeDoc]   $ENV_FILE creado ($(wc -l < "$ENV_FILE") lineas)"

echo "[SafeDoc] Descargando app bundle desde S3..."
aws s3 cp "s3://${bucket_docs}/safedoc_app.zip" "$ZIP_FILE" \
    && echo "[SafeDoc]   Descargado $(du -h "$ZIP_FILE" | cut -f1)" \
    || echo "[SafeDoc]   ATENCION: Fallo la descarga desde S3. Verifique el bucket y permisos IAM."

echo "[SafeDoc] Descomprimiendo app bundle..."
mkdir -p "$UNZIP_DIR"
unzip -o "$ZIP_FILE" -d "$UNZIP_DIR"
rm -f "$ZIP_FILE"

if [ -d "$UNZIP_DIR/app" ]; then
    cp -r "$UNZIP_DIR/app" "$APP_DIR"
    echo "[SafeDoc]   app/ copiada a $APP_DIR"
else
    echo "[SafeDoc]   ATENCION: No se encontro la carpeta app/ en el zip."
    mkdir -p "$APP_DIR"/templates
fi

echo "[SafeDoc] Verificando schema.sql..."
if [ -f "$SCHEMA_FILE" ]; then
    echo "[SafeDoc]   $SCHEMA_FILE listo para importar."
else
    echo "[SafeDoc]   ATENCION: schema.sql no encontrado en $SCHEMA_FILE."
fi

echo "[SafeDoc] Creando entorno virtual Python..."
python3 -m venv "$APP_DIR/venv"
source "$APP_DIR/venv/bin/activate"
pip install --upgrade pip
pip install -r "$APP_DIR/requirements.txt"

echo "[SafeDoc] Configurando systemd (safedoc.service)..."
cat > /etc/systemd/system/safedoc.service << SYSEOF
[Unit]
Description=SafeDoc Flask Application
After=network.target

[Service]
Type=simple
User=ec2-user
Group=ec2-user
WorkingDirectory=$APP_DIR
# Cargamos todas las variables de la base de datos aquí
EnvironmentFile=$ENV_FILE
# Forzamos el PATH para que use el venv prioritariamente
Environment="PATH=$APP_DIR/venv/bin:/usr/local/bin:/usr/bin:/bin"
ExecStart=$APP_DIR/venv/bin/gunicorn --workers 2 --bind 127.0.0.1:${PORT} --access-logfile - --log-level info app:app
Restart=always
RestartSec=5
StartLimitIntervalSec=0

[Install]
WantedBy=multi-user.target
SYSEOF

echo "[SafeDoc] Configurando Nginx (reverse proxy :80 → :8000)..."
cat > /etc/nginx/conf.d/safedoc.conf << NGXEOF
server {
    listen 80;
    server_name _;
    client_max_body_size 50m;

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }
}
NGXEOF

echo "[SafeDoc] Asignando permisos..."
chown -R ec2-user:ec2-user "$APP_DIR"
chown -R ec2-user:ec2-user "$UNZIP_DIR" 2>/dev/null || true

echo "[SafeDoc] Esperando a que RDS este disponible..."
for i in $(seq 1 30); do
    if timeout 3 bash -c "echo >/dev/tcp/${db_endpoint}/3306" 2>/dev/null; then
        echo "[SafeDoc]   RDS responde en puerto 3306 (intento $i)."
        break
    fi
    echo "[SafeDoc]   Intento $i/30 — esperando RDS..."
    sleep 10
done

echo "[SafeDoc] Verificando / importando base de datos..."
if [ -f "$SCHEMA_FILE" ]; then
    MYSQL_PWD="${db_pass}" mysql -h "${db_endpoint}" -u "${db_user}" safedocdb < "$SCHEMA_FILE" 2>/dev/null || true
    echo "[SafeDoc]   Base de datos verificada / importada."
else
    echo "[SafeDoc]   ATENCION: $SCHEMA_FILE no existe. Ejecute schema.sql manualmente."
fi

chmod 644 "$ENV_FILE"

sync
sleep 2

systemctl daemon-reload
systemctl enable safedoc
systemctl start safedoc
systemctl enable nginx
systemctl start nginx

echo "[SafeDoc] Haciendo las variables permanentes para ec2-user..."
# Añadimos 'export ' a cada línea del archivo de env y lo mandamos al .bashrc
sed 's/^/export /' "$ENV_FILE" >> /home/ec2-user/.bashrc
# Nos aseguramos de que el dueño sea ec2-user para que no haya líos de permisos
chown ec2-user:ec2-user /home/ec2-user/.bashrc

echo ""
echo "=============================================="
echo " SafeDoc Lite — EC2 aprovisionada"
echo "=============================================="
echo " Accede a:      http://$PUBLIC_IP"
echo " Dashboard:     http://$PUBLIC_IP/dashboard"
echo " Health check:  http://$PUBLIC_IP/health"
echo ""
echo " Log de user-data: /var/log/user-data.log"
echo " Logs del servicio: sudo journalctl -u safedoc -f"
echo "=== FIN user-data $(date) ==="
