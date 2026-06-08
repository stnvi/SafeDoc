#!/bin/bash
# =============================================================
# SafeDoc Lite — Provisionamiento EC2 (Amazon Linux 2023)
# Ejecutar como root:
#   chmod +x setup.sh && sudo ./setup.sh
# =============================================================

set -e

APP_DIR="/opt/safedoc"
SERVICE_NAME="safedoc"
VENV_DIR="$APP_DIR/venv"
ENV_FILE="/etc/safedoc/env"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "[SafeDoc] Actualizando paquetes del sistema..."
dnf update -y

echo "[SafeDoc] Instalando dependencias..."
dnf install -y python3 python3-pip python3-virtualenv nginx mariadb105 git

echo "[SafeDoc] Creando directorio de la aplicacion..."
mkdir -p "$APP_DIR"
cp -r "$SCRIPT_DIR"/* "$APP_DIR/"

echo "[SafeDoc] Creando archivo de variables de entorno..."
if [ -f "$ENV_FILE" ]; then
    echo "[SafeDoc]   $ENV_FILE ya existe — se conserva."
else
    cat > "$ENV_FILE" << ENVEOF
DB_HOST=${DB_HOST:-<rds-endpoint>}
DB_USER=${DB_USER:-admin_user}
DB_PASSWORD=${DB_PASSWORD:-<db-password>}
DB_NAME=${DB_NAME:-safedocdb}
S3_BUCKET=${S3_BUCKET:-<s3-bucket-name>}
AWS_DEFAULT_REGION=$(curl -s http://169.254.169.254/latest/meta-data/placement/region || echo "eu-west-1")
PORT=8000
ENVEOF
    echo "[SafeDoc]   $ENV_FILE creado con placeholders — edite los valores reales."
fi
chmod 600 "$ENV_FILE"

echo "[SafeDoc] Creando entorno virtual..."
python3 -m venv "$VENV_DIR"
source "$VENV_DIR/bin/activate"

echo "[SafeDoc] Instalando dependencias Python..."
pip install --upgrade pip
pip install -r "$APP_DIR/requirements.txt"

echo "[SafeDoc] Configurando servicio systemd..."
cat > /etc/systemd/system/${SERVICE_NAME}.service << SYSEOF
[Unit]
Description=SafeDoc Flask Application
After=network.target

[Service]
Type=simple
User=ec2-user
Group=ec2-user
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$VENV_DIR/bin/gunicorn --workers 2 --bind 127.0.0.1:${PORT} --access-logfile - --log-level info app:app
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SYSEOF

echo "[SafeDoc] Configurando Nginx..."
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

echo "[SafeDoc] Recargando servicios..."
systemctl daemon-reload
systemctl enable ${SERVICE_NAME}
systemctl restart ${SERVICE_NAME}
systemctl enable nginx
systemctl restart nginx

echo ""
echo "=============================================="
echo " SafeDoc Lite — Despliegue completado"
echo "=============================================="
echo " La aplicacion esta corriendo en el puerto 80."
echo " Verifica: http://\$(curl -s http://169.254.169.254/latest/meta-data/public-ipv4)"
echo ""
echo " Logs del servicio:"
echo "   sudo journalctl -u ${SERVICE_NAME} -f"
echo ""
echo " Edita las variables en $ENV_FILE si es necesario."
echo "=============================================="
