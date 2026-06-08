import json
import os

import pymysql

_connection = None


def _get_connection():
    global _connection
    if _connection is None or not _connection.open:
        _connection = pymysql.connect(
            host=os.environ["DB_HOST"],
            user=os.environ["DB_USER"],
            password=os.environ["DB_PASSWORD"],
            database=os.environ["DB_NAME"],
            connect_timeout=5,
            cursorclass=pymysql.cursors.DictCursor,
        )
    else:
        _connection.ping(reconnect=True)
    return _connection


def lambda_handler(event, context):
    connection = _get_connection()

    try:
        with connection.cursor() as cursor:
            cursor.execute("SELECT * FROM document_analysis ORDER BY created_at DESC")
            rows = cursor.fetchall()

        return {
            "statusCode": 200,
            "headers": {
                "Content-Type": "application/json",
                "Access-Control-Allow-Origin": "*",
            },
            "body": json.dumps({"count": len(rows), "results": rows}, default=str),
        }

    except Exception as exc:
        print(f"[SafeDoc-API] Error: {exc}")
        return {
            "statusCode": 500,
            "headers": {"Content-Type": "application/json"},
            "body": json.dumps({"error": str(exc)}),
        }
