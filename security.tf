# --- Grupos de seguridad ---

# 1. Para el servidor web (EC2 única)
resource "aws_security_group" "web_sg" {
  name        = "safedoc-web-sg"
  description = "Permitir trafico HTTP directo (sin ALB)"
  vpc_id      = aws_vpc.safedoc_vpc.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  
  ingress {
    description = "SSH desde mi IP"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"] # Para la demo es lo mas facil, pero lo ideal seria tu IP/32
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "SafeDoc-Web-SG" }
}

# 2. Para la Lambda de IA (en VPC)
resource "aws_security_group" "lambda_sg" {
    name        = "safedoc-lambda-sg-v2"
    description = "Permitir trafico saliente de la Lambda hacia internet, RDS y VPC endpoints"
    vpc_id      = aws_vpc.safedoc_vpc.id

    egress {
        from_port   = 0
        to_port     = 0
        protocol    = "-1"
        cidr_blocks = ["0.0.0.0/0"]
    }

    tags = { Name = "SafeDoc-Lambda-SG" }
}

# 2b. Para los VPC Endpoints (Textract, Bedrock)
resource "aws_security_group" "endpoints_sg" {
    name        = "safedoc-endpoints-sg"
    description = "Permitir HTTPS desde la Lambda hacia los VPC Endpoints"
    vpc_id      = aws_vpc.safedoc_vpc.id

    ingress {
        from_port       = 443
        to_port         = 443
        protocol        = "tcp"
        security_groups = [aws_security_group.lambda_sg.id]
    }

    egress {
        from_port   = 0
        to_port     = 0
        protocol    = "-1"
        cidr_blocks = ["0.0.0.0/0"]
    }

    tags = { Name = "SafeDoc-Endpoints-SG" }
}

# 3. Para la API Handler Lambda (consultas HTTP)
resource "aws_security_group" "api_handler_sg" {
    name        = "safedoc-api-handler-sg"
    description = "Permitir trafico saliente de la Lambda API hacia RDS"
    vpc_id      = aws_vpc.safedoc_vpc.id

    egress {
        from_port   = 0
        to_port     = 0
        protocol    = "-1"
        cidr_blocks = ["0.0.0.0/0"]
    }

    tags = { Name = "SafeDoc-APIHandler-SG" }
}

# 4. Para la base de datos (RDS)
resource "aws_security_group" "db_sg" {
    name        = "safedoc-db-sg"
    description = "Permitir trafico desde EC2, Lambda procesadora y Lambda API handler"
    vpc_id      = aws_vpc.safedoc_vpc.id

    ingress {
        from_port       = 3306
        to_port         = 3306
        protocol        = "tcp"
        security_groups = [aws_security_group.web_sg.id]
    }

    ingress {
        from_port       = 3306
        to_port         = 3306
        protocol        = "tcp"
        security_groups = [aws_security_group.lambda_sg.id]
    }

    ingress {
        description     = "MySQL desde API Handler Lambda"
        from_port       = 3306
        to_port         = 3306
        protocol        = "tcp"
        security_groups = [aws_security_group.api_handler_sg.id]
    }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "SafeDoc-DB-SG" }
}
