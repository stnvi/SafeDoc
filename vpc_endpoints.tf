# ============================================
# VPC ENDPOINTS — Acceso privado a servicios AWS
# Lambda en VPC → necesita endpoints para Textract, Bedrock y S3
# ============================================

# --- S3 Gateway Endpoint (GRATIS) ---
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.safedoc_vpc.id
  service_name      = "com.amazonaws.${data.aws_region.current.name}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.public_rt.id]

  tags = { Name = "SafeDoc-S3-Endpoint" }
}

# --- Textract Interface Endpoint ---
resource "aws_vpc_endpoint" "textract" {
  vpc_id              = aws_vpc.safedoc_vpc.id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.textract"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  security_group_ids  = [aws_security_group.endpoints_sg.id]
  private_dns_enabled = true

  tags = { Name = "SafeDoc-Textract-Endpoint" }
}

# --- Bedrock Runtime Interface Endpoint ---
resource "aws_vpc_endpoint" "bedrock_runtime" {
  vpc_id              = aws_vpc.safedoc_vpc.id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.bedrock-runtime"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  security_group_ids  = [aws_security_group.endpoints_sg.id]
  private_dns_enabled = true

  tags = { Name = "SafeDoc-Bedrock-Endpoint" }
}

resource "aws_vpc_endpoint" "logs" {
  vpc_id              = aws_vpc.safedoc_vpc.id
  service_name        = "com.amazonaws.eu-west-1.logs" 
  vpc_endpoint_type   = "Interface"
  
  
  subnet_ids          = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  
  
  security_group_ids  = [aws_security_group.endpoints_sg.id]
  
  private_dns_enabled = true
}
