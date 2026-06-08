import os
import threading
import boto3
import pymysql
from flask import Flask, flash, redirect, render_template, request, url_for
from werkzeug.utils import secure_filename

app = Flask(__name__)
app.secret_key = os.environ.get("FLASK_SECRET_KEY", os.urandom(24).hex())

# Configuración básica
ALLOWED_EXTENSIONS = {"pdf", "png", "jpg", "jpeg"}
BUCKET = os.environ["S3_BUCKET"]
DB_NAME = os.environ.get("DB_NAME", "safedocdb")
PAGE_SIZE = 50

s3 = boto3.client("s3")

# Gestión de conexión global
_connection = None
_lock = threading.Lock()

def _get_connection():
    global _connection
    with _lock:
        if _connection is None or not _connection.open:
            _connection = pymysql.connect(
                host=os.environ["DB_HOST"],
                user=os.environ["DB_USER"],
                password=os.environ["DB_PASSWORD"],
                database=DB_NAME,
                connect_timeout=10,
                cursorclass=pymysql.cursors.DictCursor,
                # autocommit=True ayuda a que cada consulta sea fresca
                autocommit=True,
            )
        else:
            # Verifica que la conexión siga viva
            _connection.ping(reconnect=True)
    return _connection

def _allowed_file(filename):
    return "." in filename and filename.rsplit(".", 1)[1].lower() in ALLOWED_EXTENSIONS

def _presigned_url(filename, expires=3600):
    return s3.generate_presigned_url(
        "get_object",
        Params={"Bucket": BUCKET, "Key": filename},
        ExpiresIn=expires,
    )

@app.route("/health")
def health():
    return "OK", 200

@app.route("/", methods=["GET", "POST"])
def index():
    if request.method == "POST":
        file = request.files.get("document")
        if not file or file.filename == "":
            flash("Por favor, seleccione un archivo.", "warning")
            return redirect(url_for("index"))

        if not _allowed_file(file.filename):
            flash("Formato no soportado. Use PDF, PNG o JPG.", "danger")
            return redirect(url_for("index"))

        filename = secure_filename(file.filename)
        try:
            s3.upload_fileobj(file, BUCKET, filename)
            flash(
                f'"{filename}" subido correctamente. El sistema está procesando '
                f"el documento con IA — revise el Dashboard en unos segundos.",
                "success",
            )
        except Exception as exc:
            flash(f"Error al subir el archivo: {exc}", "danger")

        return redirect(url_for("index"))

    return render_template("index.html")

@app.route("/dashboard")
def dashboard():
    documents = []
    try:
        conn = _get_connection()
        
        # OBLIGATORIO: Fuerza a la conexión a refrescar su 'snapshot'
        # para ver los datos que la Lambda insertó desde fuera.
        conn.commit() 
        
        with conn.cursor() as cursor:
            cursor.execute(
                "SELECT id, file_name, summary, created_at "
                "FROM document_analysis "
                "ORDER BY created_at DESC "
                "LIMIT %s",
                (PAGE_SIZE,),
            )
            documents = cursor.fetchall()
            
        for doc in documents:
            doc["file_url"] = _presigned_url(doc["file_name"])
            
    except Exception as exc:
        flash(f"Error al consultar la base de datos: {exc}", "danger")

    return render_template("dashboard.html", documents=documents)

if __name__ == "__main__":
    # El puerto se toma de la variable de entorno inyectada por Terraform
    port = int(os.environ.get("PORT", 8000))
    app.run(host="0.0.0.0", port=port)