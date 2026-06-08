# Datos del llamante para ARNs dinámicos
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# 1. ROL PARA LAS INSTANCIAS EC2 (WEB APP)
resource "aws_iam_role" "ec2_safedoc_role" {
  name = "SafeDoc-EC2-Web-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action    = "sts:AssumeRole"
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
      },
    ]
  })
}

# 2. POLÍTICA DE LA EC2: S3 + SQS (mínimo privilegio)
resource "aws_iam_policy" "ec2_app_policy" {
  name        = "SafeDoc-EC2-App-Policy"
  description = "Permite subir a S3 y notificar a la cola SQS"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:GetObject"
        ]
        Resource = [
          "${aws_s3_bucket.safedoc_storage.arn}/*"
        ]
      },
      {
        Effect = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [aws_s3_bucket.safedoc_storage.arn]
      },
      {
        Effect = "Allow"
        Action = [
          "sqs:SendMessage",
          "sqs:ReceiveMessage",
          "sqs:GetQueueAttributes"
        ]
        Resource = [aws_sqs_queue.safedoc_queue.arn]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "attach_ec2_logic" {
  role       = aws_iam_role.ec2_safedoc_role.name
  policy_arn = aws_iam_policy.ec2_app_policy.arn
}

resource "aws_iam_instance_profile" "ec2_profile" {
  name = "SafeDoc-EC2-Instance-Profile"
  role = aws_iam_role.ec2_safedoc_role.name
}

# --- SECCIÓN: ROL IA ---

# 3. ROL PARA LA LAMBDA (PROCESADOR IA)
resource "aws_iam_role" "lambda_ai_role" {
  name = "SafeDoc-Lambda-AI-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

# 4. POLÍTICA DE LA LAMBDA: SQS + S3 + TEXTRACT + BEDROCK + LOGS
resource "aws_iam_policy" "lambda_ai_policy" {
  name        = "SafeDoc-Lambda-AI-Logic-Policy"
  description = "Permisos para procesar documentos con Textract y Bedrock"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = [
          "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${aws_lambda_function.safedoc_processor.function_name}:*",
          "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${aws_lambda_function.api_handler.function_name}:*"
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes"
        ]
        Resource = [aws_sqs_queue.safedoc_queue.arn]
      },
      {
        Effect = "Allow"
        Action   = ["s3:GetObject"]
        Resource = ["${aws_s3_bucket.safedoc_storage.arn}/*"]
      },
      {
        Effect = "Allow"
        Action = [
          "textract:DetectDocumentText",
          "textract:AnalyzeDocument"
        ]
        Resource = "*"
      },
     {
        Effect   = "Allow"
        Action   = [
          "bedrock:InvokeModel",
          "aws-marketplace:ViewSubscriptions",
          "aws-marketplace:Subscribe",
          "aws-marketplace:GetAppliedLicenseConfiguration"
        ]
        # Combinamos tus ARNs específicos con el comodín necesario para Marketplace
        Resource = [
          "arn:aws:bedrock:*::foundation-model/anthropic.claude-*",
          "arn:aws:bedrock:*:${data.aws_caller_identity.current.account_id}:inference-profile/*",
          "*" 
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DeleteNetworkInterface"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "attach_lambda_ai" {
  role       = aws_iam_role.lambda_ai_role.name
  policy_arn = aws_iam_policy.lambda_ai_policy.arn
}

resource "aws_iam_role_policy_attachment" "attach_lambda_vpc" {
  role       = aws_iam_role.lambda_ai_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}
