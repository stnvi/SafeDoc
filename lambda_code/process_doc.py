import json
import os
import time

import boto3
import pymysql

# Clientes de AWS reutilizados entre invocaciones (fuera del handler)
textract = boto3.client("textract")
bedrock = boto3.client("bedrock-runtime")

# Conexión a BD reutilizada entre warm invocations
_connection = None


def _get_connection():
    global _connection
    if _connection is None or not _connection.open:
        _connection = pymysql.connect(
            host=os.environ["DB_HOST"],
            user=os.environ["DB_USER"],
            password=os.environ["DB_PASSWORD"],
            database=os.environ["DB_NAME"],
            connect_timeout=10,
            cursorclass=pymysql.cursors.DictCursor,
        )
    else:
        _connection.ping(reconnect=True)
    return _connection


def lambda_handler(event, context):
    connection = _get_connection()

    try:
        for record in event.get("Records", []):
            body = json.loads(record.get("body", "{}"))

            bucket = None
            key = None

            # Compatibilidad con eventos SQS disparados por S3
            if "Records" in body:
                s3_records = body.get("Records", [])
                if s3_records:
                    s3_event = s3_records[0]
                    bucket = s3_event.get("s3", {}).get("bucket", {}).get("name")
                    key = s3_event.get("s3", {}).get("object", {}).get("key")
            else:
                bucket = body.get("bucket")
                key = body.get("key")

            if not bucket or not key:
                print(f"[SafeDoc] Mensaje ignorado — falta bucket o key. Body: {json.dumps(body)}")
                continue

            print(f"[SafeDoc] Procesando: s3://{bucket}/{key}")

            # Paso 1: OCR con Textract
            start = time.time()
            textract_resp = textract.detect_document_text(
                Document={"S3Object": {"Bucket": bucket, "Name": key}}
            )
            print(f"[SafeDoc] Textract tardó {time.time() - start:.1f}s")

            full_text = " ".join(
                item["Text"]
                for item in textract_resp["Blocks"]
                if item["BlockType"] == "LINE"
            )

            if not full_text.strip():
                print(f"[SafeDoc] Sin texto en {key}, omitiendo")
                continue

            # Paso 2: Resumen con Bedrock 
            
            prompt = (
                f"Resume el siguiente informe médico. IMPORTANTE: Empieza directamente con el resumen, NO incluyas títulos como '# Resumen Profesional', ni introducciones, ni saludos. Solo el contenido: \n\n"
                f"{full_text[:10000]}"
            )

            start = time.time()
            try:
                bedrock_resp = bedrock.invoke_model(
                    modelId="eu.anthropic.claude-haiku-4-5-20251001-v1:0",
                    body=json.dumps({
                        "anthropic_version": "bedrock-2023-05-31",
                        "max_tokens": 500,
                        "temperature": 0,
                        "messages": [{"role": "user", "content": prompt}],
                    }),
                )
                
                result = json.loads(bedrock_resp["body"].read())
                summary = result["content"][0]["text"]
                print(f"[SafeDoc] Bedrock tardó {time.time() - start:.1f}s")
                
            except Exception as e:
                print(f"[SafeDoc] Error llamando a Bedrock: {e}")
                summary = "Error al generar resumen inteligente."

            # Paso 3: Guardar en RDS
            with connection.cursor() as cursor:
                cursor.execute(
                    "INSERT INTO document_analysis (file_name, summary) VALUES (%s, %s)",
                    (key, summary),
                )
            connection.commit()
            print(f"[SafeDoc] Resumen guardado para {key}")

    except Exception as exc:
        print(f"[SafeDoc] ERROR: {exc}")
        raise

    return {"statusCode": 200, "body": "Procesado y guardado con éxito"}
