# IP pública de la instancia EC2
output "ec2_public_ip" {
  description = "IP pública para acceder al portal SafeDoc"
  value       = aws_instance.safedoc_web.public_ip
}

# URL de la cola
output "sqs_url" {
  description = "URL de la cola SQS para procesar documentos"
  value       = aws_sqs_queue.safedoc_queue.url
}

# Endpoint de la base de datos
output "rds_endpoint" {
  description = "Endpoint de la base de datos RDS"
  value       = aws_db_instance.safedoc_db.endpoint
}

# URL de la API Gateway para consultar resultados
output "api_url" {
  description = "URL de la API para consultar resultados de análisis médicos"
  value       = "${aws_api_gateway_stage.prod.invoke_url}/resultados"
}
