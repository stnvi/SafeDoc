# --- Bucket S3 ---

resource "aws_s3_bucket" "safedoc_storage" {
  bucket = "safedoc-storage-proyecto-final"
  force_destroy = true

  tags = {
    Name       = "SafeDoc-Storage"
    Enviroment = "Dev"
  }
}

# --- Bloqueo de acceso público (documentos médicos) ---

resource "aws_s3_bucket_public_access_block" "storage_block_public" {
  bucket = aws_s3_bucket.safedoc_storage.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# --- Versionado ---

resource "aws_s3_bucket_versioning" "storage_versioning" {
  bucket = aws_s3_bucket.safedoc_storage.id

  versioning_configuration {
    status = "Enabled"
  }
}

# --- Cifrado por defecto ---

resource "aws_s3_bucket_server_side_encryption_configuration" "storage_crypto" {
  bucket = aws_s3_bucket.safedoc_storage.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# --- Notificación S3 → SQS ---

resource "aws_s3_bucket_notification" "bucket_notification" {
  bucket = aws_s3_bucket.safedoc_storage.id

  queue {
    queue_arn = aws_sqs_queue.safedoc_queue.arn
    events    = ["s3:ObjectCreated:*"]
  }

  depends_on = [aws_sqs_queue_policy.safedoc_queue_policy]
}
