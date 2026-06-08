# --- VPC ---


resource "aws_vpc" "safedoc_vpc" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true

  tags = {
    Name       = "${var.project_name}-VPC-v2"
    Enviroment = "Dev"
    Project    = "Proyecto Final AWS"
  }
}

# --- Internet Gateway ---

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.safedoc_vpc.id # Se engancha a la VPC que acabo de crear

  tags = { Name = "${var.project_name}-IGW" }

}

# --- Subredes públicas ---

resource "aws_subnet" "public_subnet_a" {
  vpc_id                  = aws_vpc.safedoc_vpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "eu-west-1a"
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.project_name}-Public-AZ-A" }
}

resource "aws_subnet" "public_subnet_b" {
  vpc_id                  = aws_vpc.safedoc_vpc.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "eu-west-1b"
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.project_name}-Public-AZ-B" }
}

# --- Subredes privadas ---

resource "aws_subnet" "private_subnet_a" {
  vpc_id            = aws_vpc.safedoc_vpc.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "eu-west-1a"
  tags              = { Name = "${var.project_name}-Private-AZ-A" }
}

resource "aws_subnet" "private_subnet_b" {
  vpc_id            = aws_vpc.safedoc_vpc.id
  cidr_block        = "10.0.4.0/24"
  availability_zone = "eu-west-1b"
  tags              = { Name = "${var.project_name}-Private-AZ-B" }
}

# --- Tabla de rutas ---

resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.safedoc_vpc.id

  route {
    cidr_block = "0.0.0.0/0"                 # esto es todo internet
    gateway_id = aws_internet_gateway.igw.id # envía todo el tráfico al "portero" creado antes
  }

  tags = { Name = "${var.project_name}-Public-RouteTable" }
}

# Ahora se asocian las subredes públicas a la tabla de rutas

resource "aws_route_table_association" "pub_a_assoc" {
  subnet_id      = aws_subnet.public_subnet_a.id
  route_table_id = aws_route_table.public_rt.id
}

resource "aws_route_table_association" "pub_b_assoc" {
  subnet_id      = aws_subnet.public_subnet_b.id
  route_table_id = aws_route_table.public_rt.id
}

# --- DB Subnet Group (agrupa mis subredes privadas)

resource "aws_db_subnet_group" "safedoc_db_subnet_group" {
  name       = "safedoc-db-subnet-group-v3"
  subnet_ids = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]

  lifecycle {
    create_before_destroy = true
  }
}
