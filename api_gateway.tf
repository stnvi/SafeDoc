# ============================================
# API Gateway — SafeDoc REST API
# ============================================

resource "aws_api_gateway_rest_api" "safedoc_api" {
  name        = "SafeDocAPI"
  description = "API serverless para consultar resultados de análisis médicos"

  endpoint_configuration {
    types = ["REGIONAL"]
  }

  tags = {
    Project = "Proyecto Final AWS"
    Name    = "${var.project_name}-API"
  }
}

resource "aws_api_gateway_resource" "resultados" {
  rest_api_id = aws_api_gateway_rest_api.safedoc_api.id
  parent_id   = aws_api_gateway_rest_api.safedoc_api.root_resource_id
  path_part   = "resultados"
}

resource "aws_api_gateway_method" "get_resultados" {
  rest_api_id   = aws_api_gateway_rest_api.safedoc_api.id
  resource_id   = aws_api_gateway_resource.resultados.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "lambda_integration" {
  rest_api_id             = aws_api_gateway_rest_api.safedoc_api.id
  resource_id             = aws_api_gateway_resource.resultados.id
  http_method             = aws_api_gateway_method.get_resultados.http_method
  integration_http_method = "POST"
  type                    = "AWS_PROXY"
  uri                     = aws_lambda_function.api_handler.invoke_arn
}

resource "aws_lambda_permission" "api_gateway" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api_handler.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.safedoc_api.execution_arn}/*/*"
}

resource "aws_api_gateway_deployment" "safedoc_deployment" {
  rest_api_id = aws_api_gateway_rest_api.safedoc_api.id

  triggers = {
    redeployment = sha1(jsonencode([
      aws_api_gateway_resource.resultados.id,
      aws_api_gateway_method.get_resultados.id,
      aws_api_gateway_integration.lambda_integration.id,
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_stage" "prod" {
  deployment_id = aws_api_gateway_deployment.safedoc_deployment.id
  rest_api_id   = aws_api_gateway_rest_api.safedoc_api.id
  stage_name    = "prod"

  tags = {
    Environment = "Production"
  }
}
