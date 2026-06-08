# 1. EMPAQUETADO
# Código de la función procesadora
data "archive_file" "lambda_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda_code/process_doc.py"
  output_path = "lambda_function_payload.zip"
}

# Código de la función API handler
data "archive_file" "api_handler_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda_code/api_handler.py"
  output_path = "api_handler_payload.zip"
}

# Librerías externas (la carpeta ml_layer creada con pip)
data "archive_file" "layer_zip" {
  type        = "zip"
  source_dir  = "${path.module}/ml_layer"
  output_path = "ml_layer_payload.zip"
}

# 2. RECURSOS DE LA LAMBDA
# Creación de la capa (Layer) para PyMySQL
resource "aws_lambda_layer_version" "db_layer" {
  filename            = "ml_layer_payload.zip"
  layer_name          = "safedoc_dependencies"
  compatible_runtimes = ["python3.11"]
  source_code_hash    = data.archive_file.layer_zip.output_base64sha256
}

# La función Lambda principal
resource "aws_lambda_function" "safedoc_processor" {
  filename      = "lambda_function_payload.zip"
  function_name = "SafeDoc_Processor"

  # Usamos el rol con permisos de IA (Textract/Bedrock)
  role = aws_iam_role.lambda_ai_role.arn

  handler = "process_doc.lambda_handler"
  runtime = "python3.11"

  # Configuración de rendimiento para IA
  timeout     = 180
  memory_size = 512

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  # Conexión de la "mochila" de librerías
  layers = [aws_lambda_layer_version.db_layer.arn]

  # Configuración de red — Lambda dentro de la VPC
  vpc_config {
    subnet_ids         = [aws_subnet.public_subnet_a.id, aws_subnet.public_subnet_b.id]
    security_group_ids = [aws_security_group.lambda_sg.id]
  }

  # Variables de entorno para el código Python
  environment {
    variables = {
      DB_HOST     = aws_db_instance.safedoc_db.address
      DB_NAME     = "safedocdb"
      DB_USER     = var.db_user
      DB_PASSWORD = var.db_password
      S3_BUCKET   = aws_s3_bucket.safedoc_storage.id
    }
  }
}

# 3. DISPARADOR (TRIGGER)
# Conexión SQS -> Lambda
resource "aws_lambda_event_source_mapping" "sqs_lambda_trigger" {
  event_source_arn = aws_sqs_queue.safedoc_queue.arn
  function_name    = aws_lambda_function.safedoc_processor.arn
  batch_size       = 1
}

# 4. API HANDLER — Lambda para consultas HTTP vía API Gateway
resource "aws_lambda_function" "api_handler" {
  filename      = "api_handler_payload.zip"
  function_name = "SafeDoc_APIHandler"
  role          = aws_iam_role.lambda_ai_role.arn
  handler       = "api_handler.lambda_handler"
  runtime       = "python3.11"
  timeout       = 30
  memory_size   = 256

  source_code_hash = data.archive_file.api_handler_zip.output_base64sha256

  layers = [aws_lambda_layer_version.db_layer.arn]

  vpc_config {
    subnet_ids         = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
    security_group_ids = [aws_security_group.api_handler_sg.id]
  }

  environment {
    variables = {
      DB_HOST     = aws_db_instance.safedoc_db.address
      DB_NAME     = "safedocdb"
      DB_USER     = var.db_user
      DB_PASSWORD = var.db_password
    }
  }

  depends_on = [aws_iam_role_policy_attachment.attach_lambda_vpc]
}
