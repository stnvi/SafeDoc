# ============================================
# EMPAQUETADO Y DESPLIEGUE — App + Schema → S3
# ============================================

data "archive_file" "safedoc_app" {
  type        = "zip"
  output_path = "${path.module}/safedoc_app.zip"

  source {
    filename = "schema.sql"
    content  = file("${path.module}/schema.sql")
  }
  source {
    filename = "app/app.py"
    content  = file("${path.module}/app/app.py")
  }
  source {
    filename = "app/requirements.txt"
    content  = file("${path.module}/app/requirements.txt")
  }
  source {
    filename = "app/templates/index.html"
    content  = file("${path.module}/app/templates/index.html")
  }
  source {
    filename = "app/templates/dashboard.html"
    content  = file("${path.module}/app/templates/dashboard.html")
  }
}

resource "aws_s3_object" "safedoc_app_zip" {
  bucket      = aws_s3_bucket.safedoc_storage.id
  key         = "safedoc_app.zip"
  source      = data.archive_file.safedoc_app.output_path
  source_hash = data.archive_file.safedoc_app.output_base64sha256

  depends_on = [aws_s3_bucket_public_access_block.storage_block_public]
}
