# Análisis Completo Comentado — SafeDoc Lite

## Arquitectura General

SafeDoc Lite es un pipeline de procesamiento de documentos médicos con IA con dos flujos principales:

**Flujo 1 — Procesamiento (Escritura):**
Usuario → Flask/EC2 → S3 → SQS → Lambda Procesadora → Textract + Bedrock → RDS MySQL → Dashboard Flask

**Flujo 2 — API Serverless (Lectura):**
App Externa → API Gateway (REST) → Lambda API Handler → RDS MySQL → JSON

La arquitectura es **híbrida**: EC2 para la interfaz web de subida y Dashboard, Lambda + API Gateway para consultas programáticas externas. Ambas capas comparten la misma RDS MySQL (lectura/escritura sobre la tabla `document_analysis`), pero operan a través de caminos independientes y desacoplados.

Cada archivo se analiza línea por línea a continuación, explicando no solo qué hace cada línea sino cómo encaja en el flujo global de datos.

---

# 1. ARCHIVOS DE INFRAESTRUCTURA COMO CÓDIGO (TERRAFORM)

---

## 1.1 `main.tf` — Providers y Región

```hcl
terraform {
    # Bloque raíz de configuración de Terraform.
    # Establece la versión mínima de Terraform requerida y los providers.

    required_providers {
        # Define qué plugins de proveedor necesita este proyecto.
        # Cada bloque especifica el source (origen en el registry de HashiCorp)
        # y la versión (con ~> que permite parches pero no cambios mayores).

        aws = {
            source  = "hashicorp/aws"   # Provider oficial de AWS en el Terraform Registry
            version = "~> 5.0"          # >= 5.0 y < 6.0 — compatible con recursos modernos
        }
        tls = {
            source  = "hashicorp/tls"   # Provider para generar certificados TLS y claves privadas
            version = "~> 4.0"          # Usado en keys.tf para generar el par de claves SSH RSA 4096
        }
        local = {
            source  = "hashicorp/local" # Provider para operaciones con archivos en la máquina local
            version = "~> 2.0"          # Usado en keys.tf para persistir la clave .pem en disco
        }
        archive = {
            source  = "hashicorp/archive" # Provider para crear archivos comprimidos (zip)
            version = "~> 2.0"            # Usado en lambda.tf y bundle.tf para empaquetar código
        }
    }
}

provider "aws" {
    # Configuración del proveedor AWS.
    # La región se inyecta desde la variable var.region (definida en variables.tf).
    # Al usar variables, la misma configuración de Terraform puede desplegarse en
    # cualquier región sin modificar el código (ej: eu-west-1 en terraform.tfvars).
    region = var.region
}
```

---

## 1.2 `variables.tf` — Variables de Entrada

```hcl
variable "region" {
  description = "Región de AWS"           # Documentación: indica qué representa esta variable
  type        = string                    # Tipo explícito: solo acepta cadenas de texto
  default     = "us-east-1"               # Valor por defecto si no se especifica en .tfvars
}

variable "project_name" {
  description = "Nombre del proyecto para prefijos"  # Se usa en tags y nombres de recursos
  type        = string
  default     = "safedoc"                 # Prefijo base para todos los recursos (ej: "safedoc-web-sg")
}

variable "instance_type" {
  description = "Tipo de instancia EC2"   # Permite cambiar entre t2.micro, t3.small, etc.
  type        = string
  default     = "t2.micro"                # Elegible para capa gratuita (750h/mes)
}

variable "db_user" {
  description = "Usuario maestro de la base de datos"  # Usuario admin de MySQL RDS
  type        = string
  default     = "admin"
}

variable "db_password" {
  description = "Contraseña de la RDS"    # Credencial maestra de la base de datos
  type        = string
  sensitive   = true                      # Oculta el valor en la salida de terraform plan/apply
  # ¡ATENCIÓN! En producción se debe usar AWS Secrets Manager en lugar de variables sensibles.
}

variable "flask_secret_key" {
  description = "Clave secreta para las sesiones de Flask"  # Usada para firmar cookies de sesión
  type        = string
  sensitive   = true                      # Oculta la clave en los logs y salidas de Terraform
}
```

**Flujo de datos**: Estas variables son los "parámetros de configuración" que inyectan valores concretos (de `terraform.tfvars`) en todos los recursos. Por ejemplo, `var.db_user` aparece en `database.tf` (credenciales RDS), `compute.tf` (user_data de EC2), y `lambda.tf` (variables de entorno de Lambda). Sin ellas, cada recurso tendría credenciales hardcodeadas, lo que es inseguro e inflexible.

---

## 1.3 `terraform.tfvars` — Valores Concretos del Despliegue

```hcl
region        = "eu-west-1"                # Región de Irlanda — cercana a Europa, con todos los servicios necesarios
project_name  = "SafeDoc"                  # Nombre descriptivo para los tags de recursos
instance_type = "t2.micro"                 # Instancia pequeña, suficiente para Flask + Nginx con poco tráfico
db_user       = "admin_user"               # Usuario administrador de MySQL
db_password   = "PassDB2026$"              # Contraseña de la BD (en producción: Secrets Manager)
flask_secret_key = "61a0425238b52b580a13c4d7c653135289d00b8ca4dc576e"  # Clave de 48 caracteres hexadecimales
```

**Flujo de datos**: `terraform.tfvars` es el archivo que asigna valores concretos a las variables declaradas. Terraform lo lee automáticamente al ejecutar `plan` o `apply`. Los valores de `db_password` y `flask_secret_key` fluyen hacia:
1. `database.tf` → credenciales de RDS
2. `compute.tf` → inyectados en `user_data.sh` vía `templatefile()` como variables de entorno de la EC2
3. `lambda.tf` → inyectados como variables de entorno de la Lambda

---

## 1.4 `outputs.tf` — Salidas del Despliegue

```hcl
output "ec2_public_ip" {
  description = "IP pública para acceder al portal SafeDoc"
  value       = aws_instance.safedoc_web.public_ip
  # aws_instance.safedoc_web se define en compute.tf.
  # .public_ip es un atributo exportado por el recurso aws_instance.
  # Tras terraform apply, se muestra en pantalla. Es la URL que el usuario
  # pega en el navegador para acceder a la app Flask.
}

output "sqs_url" {
  description = "URL de la cola SQS para procesar documentos"
  value       = aws_sqs_queue.safedoc_queue.url
  # aws_sqs_queue.safedoc_queue se define en sqs.tf.
  # .url es el endpoint HTTP único de la cola (ej: https://sqs.eu-west-1.amazonaws.com/123456789/safedoc-document-queue).
  # Utilizado por la app Flask para enviar notificaciones manuales o debugging.
}

output "rds_endpoint" {
  description = "Endpoint de la base de datos RDS"
  value       = aws_db_instance.safedoc_db.endpoint
  # aws_db_instance.safedoc_db se define en database.tf.
  # .endpoint devuelve hostname:puerto (ej: safedoc-db.xxxxx.eu-west-1.rds.amazonaws.com:3306).
  # Útil para conectarse con mysql CLI en debugging.
}

output "api_url" {
  description = "URL de la API para consultar resultados de análisis médicos"
  value       = "${aws_api_gateway_stage.prod.invoke_url}/resultados"
  # aws_api_gateway_stage.prod se define en api_gateway.tf.
  # .invoke_url devuelve la URL base del stage (ej: https://abc123.execute-api.eu-west-1.amazonaws.com/prod).
  # Se concatena con /resultados para obtener la URL completa del endpoint GET.
  # Esta URL es la que las aplicaciones externas usan para consultar los análisis médicos.
  # Ej de uso: curl https://abc123.execute-api.eu-west-1.amazonaws.com/prod/resultados
}
```

**Flujo de datos**: Los outputs son la "interfaz de salida" del despliegue. Al ejecutar `terraform apply`, Terraform imprime estos valores. La `ec2_public_ip` para el portal web, `sqs_url` para debugging, `rds_endpoint` para conexiones directas, y `api_url` para que aplicaciones externas consulten los resultados vía HTTP sin depender de la EC2.

---

## 1.5 `vpc.tf` — Red y Conectividad

```hcl
# --- VPC ---
resource "aws_vpc" "safedoc_vpc" {
  cidr_block           = "10.0.0.0/16"
  # Define un espacio de direcciones IP privadas con 65,536 direcciones posibles.
  # Permite crear subnets dentro de este rango (10.0.1.0/24, 10.0.2.0/24, etc.)

  enable_dns_hostnames = true
  # Habilita la resolución de DNS público para las instancias con IP pública.
  # Necesario para que la EC2 pueda resolver nombres como s3.amazonaws.com.

  enable_dns_support   = true
  # Habilita el servidor DNS interno de AWS (resolver de VPC).
  # Necesario para que los VPC Endpoints con private_dns_enabled funcionen.

  tags = {
    Name       = "${var.project_name}-VPC-v2"  # Ej: "SafeDoc-VPC-v2"
    Enviroment = "Dev"
    Project    = "Proyecto Final AWS"
  }
}

# --- Internet Gateway ---
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.safedoc_vpc.id
  # Adjunta el IGW a la VPC. Un IGW permite que las instancias en subnets
  # públicas se comuniquen con internet (entrada y salida).
  # Sin esto, la EC2 no podría recibir tráfico HTTP del navegador del usuario.

  tags = { Name = "${var.project_name}-IGW" }
}

# --- Subredes públicas ---
resource "aws_subnet" "public_subnet_a" {
  vpc_id                  = aws_vpc.safedoc_vpc.id
  cidr_block              = "10.0.1.0/24"        # 256 direcciones — suficiente para recursos públicos
  availability_zone       = "eu-west-1a"          # Zona de disponibilidad específica
  map_public_ip_on_launch = true
  # Cuando es true, cualquier instancia lanzada aquí recibe automáticamente
  # una IP pública. Necesario para que la EC2 sea accesible desde internet.
  tags                    = { Name = "${var.project_name}-Public-AZ-A" }
}

resource "aws_subnet" "public_subnet_b" {
  vpc_id                  = aws_vpc.safedoc_vpc.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "eu-west-1b"          # Segunda AZ para alta disponibilidad
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.project_name}-Public-AZ-B" }
}

# --- Subredes privadas ---
resource "aws_subnet" "private_subnet_a" {
  vpc_id            = aws_vpc.safedoc_vpc.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "eu-west-1a"
  # Sin map_public_ip_on_launch = recursos sin IP pública por defecto.
  tags              = { Name = "${var.project_name}-Private-AZ-A" }
}

resource "aws_subnet" "private_subnet_b" {
  vpc_id            = aws_vpc.safedoc_vpc.id
  cidr_block        = "10.0.4.0/24"
  availability_zone = "eu-west-1b"
  tags              = { Name = "${var.project_name}-Private-AZ-B" }
}
# NOTA IMPORTANTE: Arquitectura three-tier con segmentación estricta.
# La RDS (SafeDoc-Database) y ambas Lambdas (Processor y APIHandler) residen
# exclusivamente en subredes privadas (10.0.3.0/24 y 10.0.4.0/24).
# Las subredes públicas solo alojan la EC2 (servidor web) que requiere IP pública
# para recibir tráfico HTTP del navegador del usuario.
# Todo el tráfico desde las Lambdas hacia servicios AWS (Textract, Bedrock, S3,
# CloudWatch Logs) viaja a través de VPC Endpoints por la red troncal interna de AWS,
# sin atravesar internet público y sin necesidad de NAT Gateway.

# --- Tabla de rutas ---
resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.safedoc_vpc.id
  # Una tabla de rutas define por dónde sale el tráfico de las subnets asociadas.

  route {
    cidr_block = "0.0.0.0/0"
    # Ruta por defecto: cualquier tráfico que no coincida con una ruta más específica
    # (0.0.0.0/0 significa "todas las IPs") se envía al Internet Gateway.
    gateway_id = aws_internet_gateway.igw.id
    # El tráfico sale a internet a través del IGW.
    # Esto es lo que convierte a una subnet en "pública".
  }

  tags = { Name = "${var.project_name}-Public-RouteTable" }
}

# Asociación de subredes a la tabla de rutas
resource "aws_route_table_association" "pub_a_assoc" {
  subnet_id      = aws_subnet.public_subnet_a.id       # Asocia la subnet public_subnet_a
  route_table_id = aws_route_table.public_rt.id # con la tabla de rutas pública
  # Ahora 10.0.1.0/24 tiene ruta a internet vía IGW.
}

resource "aws_route_table_association" "pub_b_assoc" {
  subnet_id      = aws_subnet.public_subnet_b.id
  route_table_id = aws_route_table.public_rt.id
}

# --- DB Subnet Group ---
resource "aws_db_subnet_group" "safedoc_db_subnet_group" {
  name       = "safedoc-db-subnet-group-v3"
  subnet_ids = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  # Agrupa las subnets PRIVADAS donde reside la RDS.
  # La RDS tiene publicly_accessible = false: sin IP pública, solo accesible
  # desde recursos dentro de la VPC (EC2 y Lambdas) que comparten los SGs internos.
  # Esto garantiza que los datos médicos nunca sean alcanzables desde internet.

  lifecycle {
    create_before_destroy = true
    # Si se modifica el nombre o las subnets, Terraform primero crea el nuevo
    # DB subnet group y luego destruye el viejo. Evita errores de dependencia
    # cuando la RDS está referenciando el grupo.
  }
}
```

---

## 1.6 `security.tf` — Grupos de Seguridad (Firewall de Red)

```hcl
# --- 1. Grupo de Seguridad para EC2 (Servidor Web) ---
resource "aws_security_group" "web_sg" {
  name        = "safedoc-web-sg"
  description = "Permitir trafico HTTP directo (sin ALB)"
  vpc_id      = aws_vpc.safedoc_vpc.id
  # El grupo de seguridad pertenece a la VPC safedoc_vpc.

  # Regla de ENTRADA: HTTP (puerto 80)
  ingress {
    from_port   = 80                      # Puerto inicial del rango
    to_port     = 80                      # Puerto final del rango (mismo = puerto único)
    protocol    = "tcp"                   # Protocolo TCP (HTTP usa TCP)
    cidr_blocks = ["0.0.0.0/0"]          # Permite conexiones desde CUALQUIER IP
    # Este ingreso permite que el navegador del usuario (desde cualquier IP)
    # alcance el puerto 80 de la EC2 donde Nginx escucha.
    # En producción se debería restringir o usar un ALB con WAF.
  }

  # Regla de ENTRADA: SSH (puerto 22)
  ingress {
    description = "SSH desde mi IP"
    from_port   = 22                      # Puerto SSH estándar
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
    # Para demo esto es aceptable, pero en producción debería ser una IP/32 específica.
  }

  # Regla de SALIDA: todo el tráfico permitido
  egress {
    from_port   = 0    # 0 = todo el rango de puertos
    to_port     = 0
    protocol    = "-1"  # "-1" = todos los protocolos (TCP, UDP, ICMP...)
    cidr_blocks = ["0.0.0.0/0"]
    # La EC2 necesita salir a internet para descargar paquetes (dnf update/install),
    # acceder a S3 mediante los endpoints de la VPC, y conectarse a RDS (puerto 3306).
  }

  tags = { Name = "SafeDoc-Web-SG" }
}

# --- 2. Grupo de Seguridad para Lambda (dentro de la VPC) ---
resource "aws_security_group" "lambda_sg" {
    name        = "safedoc-lambda-sg-v2"
    description = "Permitir trafico saliente de la Lambda hacia RDS y VPC endpoints"
    vpc_id      = aws_vpc.safedoc_vpc.id

    # SIN reglas de ingreso = nadie puede iniciar conexión hacia la Lambda desde fuera.
    # La Lambda solo recibe eventos de SQS (gestionado internamente por AWS, no vía red).

    egress {
        from_port   = 0
        to_port     = 0
        protocol    = "-1"               # Todo el tráfico saliente permitido
        cidr_blocks = ["0.0.0.0/0"]
        # Necesario porque la Lambda debe conectarse a:
        # - RDS en puerto 3306 (autorizado en db_sg vía lambda_sg)
        # - VPC Endpoints de Textract y Bedrock en puerto 443 (autorizado en endpoints_sg)
        # - VPC Endpoint de CloudWatch Logs en puerto 443 (autorizado en endpoints_sg)
        # - S3 vía Gateway Endpoint (tráfico interno, sin coste)
    }

    tags = { Name = "SafeDoc-Lambda-SG" }
}

# --- 2b. Grupo de Seguridad para VPC Endpoints (Textract, Bedrock) ---
resource "aws_security_group" "endpoints_sg" {
    name        = "safedoc-endpoints-sg"
    description = "Permitir HTTPS desde la Lambda hacia los VPC Endpoints"
    vpc_id      = aws_vpc.safedoc_vpc.id

    # Regla de ENTRADA: HTTPS (puerto 443) SOLO desde el SG de la Lambda
    ingress {
        from_port       = 443              # Puerto HTTPS
        to_port         = 443
        protocol        = "tcp"
        security_groups = [aws_security_group.lambda_sg.id]
        # SOLO la Lambda puede enviar tráfico a los endpoints.
        # Ningún otro recurso tiene acceso.
    }

    egress {
        from_port   = 0
        to_port     = 0
        protocol    = "-1"
        cidr_blocks = ["0.0.0.0/0"]
    }

    tags = { Name = "SafeDoc-Endpoints-SG" }
}

# --- 2c. Grupo de Seguridad para Lambda API Handler (consultas HTTP) ---
resource "aws_security_group" "api_handler_sg" {
    name        = "safedoc-api-handler-sg"
    description = "Permitir trafico saliente de la Lambda API hacia RDS"
    vpc_id      = aws_vpc.safedoc_vpc.id

    # SIN reglas de ingreso: la Lambda API Handler recibe invocaciones de API Gateway
    # a través del plano de control de Lambda, no por tráfico de red entrante.
    # API Gateway invoca la Lambda mediante la API de AWS Lambda (no HTTPS directo).

    egress {
        from_port   = 0
        to_port     = 0
        protocol    = "-1"
        cidr_blocks = ["0.0.0.0/0"]
        # La Lambda API Handler necesita salir a:
        # - RDS en puerto 3306 (autorizado en db_sg vía api_handler_sg)
        # - VPC Endpoint de CloudWatch Logs en puerto 443 (autorizado en endpoints_sg)
        #   El VPC Interface Endpoint para CloudWatch Logs permite que las Lambdas
        #   en subredes privadas envíen logs sin NAT Gateway ni IGW.
    }

    tags = { Name = "SafeDoc-APIHandler-SG" }
}

# --- 3. Grupo de Seguridad para RDS (Base de Datos) ---
resource "aws_security_group" "db_sg" {
    name        = "safedoc-db-sg"
    description = "Permitir trafico desde EC2, Lambda procesadora y Lambda API handler"
    vpc_id      = aws_vpc.safedoc_vpc.id

    # Regla de ENTRADA: MySQL (puerto 3306) desde la EC2 (web_sg)
    ingress {
        from_port       = 3306             # Puerto por defecto de MySQL
        to_port         = 3306
        protocol        = "tcp"
        security_groups = [aws_security_group.web_sg.id]
        # Permite a la EC2 leer la tabla document_analysis para el Dashboard.
        # Conexión segura: solo instancias con el SG web_sg pueden llegar a la BD.
    }

    # Regla de ENTRADA: MySQL (puerto 3306) desde la Lambda procesadora (lambda_sg)
    ingress {
        from_port       = 3306
        to_port         = 3306
        protocol        = "tcp"
        security_groups = [aws_security_group.lambda_sg.id]
        # Permite a la Lambda procesadora escribir resultados del análisis en la tabla.
        # Flujo: Lambda ejecuta INSERT INTO document_analysis tras procesar.
    }

    # Regla de ENTRADA: MySQL (puerto 3306) desde la Lambda API Handler (api_handler_sg)
    ingress {
        description     = "MySQL desde API Handler Lambda"
        from_port       = 3306
        to_port         = 3306
        protocol        = "tcp"
        security_groups = [aws_security_group.api_handler_sg.id]
        # Permite a la Lambda API Handler leer resultados vía SELECT * FROM document_analysis.
        # Principio de mínimo privilegio: se crea un SG dedicado (api_handler_sg) en lugar
        # de reutilizar lambda_sg, evitando que la API Handler herede permisos innecesarios.
        # Flujo: API Gateway → Lambda API Handler → db_sg:3306 → RDS (lectura SELECT).
    }

    egress {
        from_port   = 0
        to_port     = 0
        protocol    = "-1"
        cidr_blocks = ["0.0.0.0/0"]
    }

    tags = { Name = "SafeDoc-DB-SG" }
}
```

**Flujo de datos de seguridad**:

```
Navegador → [Internet] → web_sg:80 → Nginx (EC2) → db_sg:3306 → RDS (lectura Dashboard)
                             EC2 → S3 vía VPC Endpoint (subida de archivos)
                             EC2 → S3 vía VPC Endpoint (generación de presigned URLs)

S3 evento → SQS → Lambda Procesadora (via event source mapping interno)
Lambda Procesadora → endpoints_sg:443 → Textract/Bedrock VPC Endpoints → servicio AWS
Lambda Procesadora → db_sg:3306 → RDS (escritura INSERT)

App Externa → API Gateway (HTTPS público) → Lambda API Handler (invocación vía plano de control)
Lambda API Handler → db_sg:3306 → RDS (lectura SELECT)
Lambda API Handler → VPC Endpoint CloudWatch Logs:443 → CloudWatch (logs vía ENI privada)
```

---

## 1.7 `vpc_endpoints.tf` — Acceso Privado a Servicios AWS

```hcl
# ============================================
# VPC ENDPOINTS — Acceso privado a servicios AWS
# Lambda en VPC → necesita endpoints para Textract, Bedrock y S3
# Sin estos endpoints, la Lambda no tendría acceso a estos servicios
# porque está dentro de la VPC sin ruta a internet público.
# ============================================

# --- S3 Gateway Endpoint (GRATIS, sin coste por hora) ---
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.safedoc_vpc.id
  service_name      = "com.amazonaws.${data.aws_region.current.name}.s3"
  # Construye el nombre del servicio dinámicamente usando la región actual.
  # Ej: "com.amazonaws.eu-west-1.s3"
  # data.aws_region.current.name se obtiene del data source en iam.tf.

  vpc_endpoint_type = "Gateway"
  # Tipo "Gateway": inyecta una ruta en la tabla de rutas en lugar de crear
  # una interfaz de red (ENI). Más simple y sin coste.

  route_table_ids   = [aws_route_table.public_rt.id]
  # Añade una ruta automática hacia el prefix list de S3 en esta route table.
  # Cualquier tráfico a direcciones IP de S3 se enruta internamente por la
  # red de AWS, sin pasar por internet.

  tags = { Name = "SafeDoc-S3-Endpoint" }
}

# --- Textract Interface Endpoint ---
resource "aws_vpc_endpoint" "textract" {
  vpc_id              = aws_vpc.safedoc_vpc.id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.textract"
  # Ej: "com.amazonaws.eu-west-1.textract"
  # Este endpoint permite a la Lambda llamar a textract.detect_document_text()
  # sin necesidad de acceso a internet.

  vpc_endpoint_type   = "Interface"
  # Tipo "Interface": crea una ENI (interfaz de red elástica) en cada subnet.
  # La ENI tiene una IP privada dentro de la VPC.

  subnet_ids          = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  # Se crea una ENI en cada subnet privada para alta disponibilidad.
  # Al estar en subredes privadas, las ENIs no tienen IP pública —
  # el tráfico hacia Textract viaja exclusivamente por la red interna de AWS.

  security_group_ids  = [aws_security_group.endpoints_sg.id]
  # Solo la Lambda (vía lambda_sg → endpoints_sg) puede conectar al endpoint.

  private_dns_enabled = true
  # Hace que textract.eu-west-1.amazonaws.com resuelva a la IP privada del endpoint
  # en lugar de a la IP pública. La Lambda usa el nombre DNS público normalmente
  # (boto3 lo resuelve), pero el tráfico se queda dentro de la VPC.

  tags = { Name = "SafeDoc-Textract-Endpoint" }
}

# --- Bedrock Runtime Interface Endpoint ---
resource "aws_vpc_endpoint" "bedrock_runtime" {
  vpc_id              = aws_vpc.safedoc_vpc.id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.bedrock-runtime"
  # Nótese: es "bedrock-runtime" (no "bedrock") porque la Lambda usa
  # boto3.client("bedrock-runtime") para invoke_model().

  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  security_group_ids  = [aws_security_group.endpoints_sg.id]
  private_dns_enabled = true
  # Mismo patrón que Textract: crea ENIs privadas, permite DNS privado.

  tags = { Name = "SafeDoc-Bedrock-Endpoint" }
}

# --- CloudWatch Logs Interface Endpoint ---
resource "aws_vpc_endpoint" "logs" {
  vpc_id              = aws_vpc.safedoc_vpc.id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.logs"
  # Ej: "com.amazonaws.eu-west-1.logs"
  # Este endpoint es el habilitador clave de la arquitectura three-tier sin NAT Gateway.
  # Permite que las Lambdas en subredes privadas envíen logs a CloudWatch a través
  # de una ENI con IP privada, sin necesidad de ruta a internet.

  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  security_group_ids  = [aws_security_group.endpoints_sg.id]
  private_dns_enabled = true
  # Con private_dns_enabled, logs.eu-west-1.amazonaws.com resuelve a la IP privada
  # del endpoint. La Lambda llama a la API de CloudWatch Logs usando el DNS público,
  # pero el tráfico se mantiene dentro de la VPC, sin exposición a internet.

  tags = { Name = "SafeDoc-CloudWatch-Endpoint" }
}
```

**Por qué existen estos endpoints**: Una Lambda dentro de una VPC en subred privada no tiene acceso a internet público a menos que se configure un NAT Gateway (~$32/mes). Para garantizar conectividad privada sin ese coste, se despliegan VPC Interface Endpoints para Textract, Bedrock y CloudWatch Logs, más un Gateway Endpoint gratuito para S3. El tráfico Lambda→Textract, Lambda→Bedrock y Lambda→CloudWatch Logs viaja íntegramente por la red troncal de AWS mediante ENIs con IP privada, sin exposición a internet. El VPC Endpoint de CloudWatch Logs es el componente crítico que permite que ambas Lambdas —desplegadas en subredes privadas— envíen logs a CloudWatch sin necesidad de un NAT Gateway ni un Internet Gateway, manteniendo el aislamiento completo de los datos médicos en tránsito.

---

## 1.8 `compute.tf` — Instancia EC2 (Servidor Web)

```hcl
# Data source: obtiene la AMI más reciente de Amazon Linux 2023
data "aws_ami" "amazon_linux" {
  most_recent = true
  # Toma la AMI más reciente que coincida con los filtros.
  # Esto garantiza que siempre se use la última versión con parches de seguridad.

  owners      = ["amazon"]
  # Solo busca AMIs oficiales de Amazon (no de la comunidad).

  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
    # Filtra por nombre: solo AMIs de Amazon Linux 2023 para arquitectura x86_64.
    # Ej de nombre: "al2023-ami-2023.4.20240416.0-kernel-6.1-x86_64"
  }
}

# Instancia EC2 principal
resource "aws_instance" "safedoc_web" {
  ami           = data.aws_ami.amazon_linux.id  # La AMI obtenida arriba
  instance_type = var.instance_type             # "t2.micro" desde variables.tf

  iam_instance_profile = aws_iam_instance_profile.ec2_profile.name
  # Asigna el perfil IAM al EC2 (definido en iam.tf).
  # Esto otorga a la instancia permisos para S3 (PutObject/GetObject) y SQS
  # sin necesidad de access keys hardcodeadas. Las credenciales se rotan automáticamente.

  key_name = aws_key_pair.safedoc_key.key_name
  # Par de claves SSH generado en keys.tf. Permite conectar vía:
  # ssh -i safedoc-key.pem ec2-user@<IP_PUBLICA>

  vpc_security_group_ids      = [aws_security_group.web_sg.id]
  # Asigna el SG que permite HTTP (80) y SSH (22) entrante.

  subnet_id                   = aws_subnet.public_subnet_a.id
  # Desplegada en la subnet pública A (eu-west-1a).
  # Recibe IP pública automáticamente (map_public_ip_on_launch = true).

  associate_public_ip_address = true
  # Redundante con map_public_ip_on_launch, pero asegura IP pública.

  user_data_replace_on_change = true
  # Si el user_data cambia (ej: nuevas variables de entorno), Terraform
  # recrea la instancia para aplicar los cambios. Sin esto, terraform apply
  # no detectaría cambios en user_data.

  user_data = base64encode(templatefile("${path.module}/user_data.sh", {
    # templatefile() lee user_data.sh y sustituye ${db_endpoint}, ${db_user}, etc.
    # por los valores de las variables de Terraform.
    # base64encode() codifica el resultado en Base64, como requiere la API de EC2.
    # ${path.module} es la ruta al directorio del archivo .tf actual.

    db_endpoint      = aws_db_instance.safedoc_db.address
    # El endpoint de RDS (hostname sin puerto). Ej: safedoc-db.xxxxx.rds.amazonaws.com
    # Se inyecta en la línea 49 de user_data.sh: DB_HOST=${db_endpoint}

    db_user          = var.db_user                # "admin_user"
    db_pass          = var.db_password            # "PassDB2026$"
    bucket_docs      = aws_s3_bucket.safedoc_storage.id  # "safedoc-storage-proyecto-final"
    sqs_url          = aws_sqs_queue.safedoc_queue.url   # URL completa de la cola SQS
    FLASK_SECRET_KEY = var.flask_secret_key       # Se inyecta en la línea 56
    PORT             = "8000"                     # Puerto donde Gunicorn escucha
  }))

  tags = {
    Name = "${var.project_name}-Web-Node"
  }
}
```

**Flujo de datos**: Esta instancia EC2 es el punto de entrada del sistema. El usuario accede a `http://<IP_PUBLICA>` y la EC2 sirve:
1. El formulario de subida (`GET /`)
2. La subida de archivos a S3 (`POST /`)
3. El dashboard de resultados (`GET /dashboard`)

El `user_data` es un script bash que se ejecuta **una sola vez** al lanzar la instancia. Terraform inyecta las variables (endpoints, credenciales) en el script mediante `templatefile()`, y el script las escribe en `/etc/safedoc/env` como variables de entorno para Flask.

---

## 1.9 `database.tf` — Base de Datos RDS MySQL

```hcl
resource "aws_db_instance" "safedoc_db" {
  allocated_storage    = 20    # 20 GB de almacenamiento SSD gp2
  # Suficiente para almacenar metadatos de documentos (filas pequeñas).
  # Los documentos en sí se guardan en S3, no en RDS.

  db_name              = "safedocdb"
  # Nombre de la base de datos que se crea automáticamente al lanzar la instancia.
  # La Lambda y Flask usan este nombre en sus conexiones.

  engine               = "mysql"
  engine_version       = "8.0"
  # MySQL 8.0 — compatible con PyMySQL 1.1.x y sintaxis moderna.

  instance_class       = "db.t3.micro"
  # Clase más pequeña con burst capacity (2 vCPU, 1 GB RAM).
  # Modo burst: acumula créditos cuando está inactiva y los gasta en picos.

  username             = var.db_user       # "admin_user" desde terraform.tfvars
  password             = var.db_password   # "PassDB2026$"

  db_subnet_group_name   = aws_db_subnet_group.safedoc_db_subnet_group.name
  # Define en qué subnets se crean las interfaces de red de RDS.

  vpc_security_group_ids = [aws_security_group.db_sg.id]
  # Firewall: solo EC2 (web_sg) y Lambda (lambda_sg) pueden conectar al puerto 3306.

  skip_final_snapshot    = true
  # Al destruir con terraform destroy, no se crea un snapshot final.
  # Para entornos de demo: evita que Terraform se quede esperando 20+ minutos.
  # En producción se debe poner false para tener backup.

  publicly_accessible     = false
  # La RDS NO tiene IP pública. Solo es accesible desde recursos dentro de la VPC
  # que compartan los Security Groups autorizados (web_sg, lambda_sg, api_handler_sg).
  # Para datos médicos, esto es un requisito de seguridad: la BD nunca es alcanzable
  # desde internet, ni siquiera con credenciales válidas.
  # La EC2 y las Lambdas se conectan a través sus ENIs privadas dentro de la VPC.

  multi_az               = false
  # Single-AZ: sin réplica de lectura en otra zona.
  # Reduce costes. Para producción con datos médicos se debería activar.

  storage_encrypted      = true
  # Cifrado en reposo con KMS (AWS gestiona la clave).
  # Obligatorio para datos médicos (compliance HIPAA-like).

  tags = { Name = "SafeDoc-Database" }
}
```

**Flujo de datos**: RDS es el destino final del pipeline de procesamiento. La Lambda INSERTA registros en `document_analysis` y la EC2 los LEE para mostrarlos en el Dashboard. La tabla tiene índices en `file_name` y `created_at` (definidos en `schema.sql`) para optimizar las consultas `ORDER BY created_at DESC`.

---

## 1.10 `lambda.tf` — Funciones Lambda Serverless

```hcl
# --- 1. EMPAQUETADO DEL CÓDIGO ---

# Data source: empaqueta el código de la Lambda procesadora en un ZIP
data "archive_file" "lambda_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda_code/process_doc.py"
  # Toma el archivo Python y lo comprime. Lambda requiere que el código
  # esté en un ZIP con el handler en la raíz.
  output_path = "lambda_function_payload.zip"
  # El ZIP se genera en el directorio del proyecto. Se debe añadir a .gitignore.
}

# Data source: empaqueta el código de la Lambda API Handler en un ZIP
data "archive_file" "api_handler_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda_code/api_handler.py"
  # Toma el archivo Python del API handler. Sigue el mismo patrón que la
  # Lambda procesadora: código fuente individual empaquetado en un ZIP.
  output_path = "api_handler_payload.zip"
  # Archivo ZIP generado en el directorio del proyecto.
}

# Data source: empaqueta la capa de dependencias (carpeta ml_layer/)
data "archive_file" "layer_zip" {
  type        = "zip"
  source_dir  = "${path.module}/ml_layer"
  # Comprime toda la carpeta ml_layer, que contiene pymysql y sus dependencias.
  # La estructura debe ser: ml_layer/python/pymysql/...
  # Lambda busca las librerías en /opt/python/ al usar la capa.
  output_path = "ml_layer_payload.zip"
}

# --- 2. RECURSOS DE LA LAMBDA ---

# Capa (Layer) para incluir PyMySQL en el runtime
resource "aws_lambda_layer_version" "db_layer" {
  filename            = "ml_layer_payload.zip"
  layer_name          = "safedoc_dependencies"
  compatible_runtimes = ["python3.11"]   # Compatible con Python 3.11
  source_code_hash    = data.archive_file.layer_zip.output_base64sha256
  # Hash del contenido: si cambia pymysql, Terraform recrea la capa automáticamente.
}

# ====================================================================
# LAMBDA 1: SafeDoc_Processor — Procesador de documentos con IA
# ====================================================================
resource "aws_lambda_function" "safedoc_processor" {
  filename      = "lambda_function_payload.zip"
  function_name = "SafeDoc_Processor"    # Nombre visible en la consola AWS

  role          = aws_iam_role.lambda_ai_role.arn
  # Rol IAM que otorga permisos para: SQS, S3, Textract, Bedrock, CloudWatch Logs.
  # Definido en iam.tf — aplica el principio de mínimo privilegio.

  handler       = "process_doc.lambda_handler"
  # "archivo.función" — Lambda ejecuta process_doc.lambda_handler(event, context)
  # cuando recibe un evento de SQS.

  runtime       = "python3.11"
  # Misma versión que el entorno de desarrollo y las capas.

  timeout       = 180    # 3 minutos máximo de ejecución
  # Textract puede tardar entre 2-30 segundos por página. Bedrock entre 1-5s.
  # 180s da margen para documentos largos o reintentos.

  memory_size   = 512    # 512 MB de RAM
  # Suficiente para manejar el texto extraído por OCR y la respuesta de Bedrock.
  # Más memoria = más vCPU asignada proporcionalmente.

  source_code_hash = data.archive_file.lambda_zip.output_base64sha256
  # Detecta cambios en process_doc.py y fuerza actualización de la función.
  # Clave para idempotencia: sin este campo, modificar el código Python no
  # provocaría un redeploy de la Lambda. Terraform compararía el hash actual
  # con el anterior y recrearía el recurso si difieren.

  layers = [aws_lambda_layer_version.db_layer.arn]
  # Adjunta la capa con PyMySQL. Sin esto, `import pymysql` fallaría.
  # Ambas Lambdas comparten la misma capa — solo se crea una vez.

  # Configuración de VPC: Lambda dentro de la red privada
  vpc_config {
    subnet_ids         = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
    # La Lambda tendrá ENIs en subredes privadas (sin IP pública).
    # La conectividad a RDS, S3, Textract, Bedrock y CloudWatch Logs
    # se realiza íntegramente a través de VPC Endpoints internos.
    security_group_ids = [aws_security_group.lambda_sg.id]
    # Solo tráfico saliente permitido (egress total).
  }

  # Variables de entorno accesibles via os.environ en Python
  environment {
    variables = {
      DB_HOST     = aws_db_instance.safedoc_db.address
      # Ej: safedoc-db.xxxxx.eu-west-1.rds.amazonaws.com
      # La Lambda usa esto para conectarse a RDS en _get_connection().
      DB_NAME     = "safedocdb"
      DB_USER     = var.db_user
      DB_PASSWORD = var.db_password
      S3_BUCKET   = aws_s3_bucket.safedoc_storage.id
      # La Lambda lee el documento desde S3 usando este bucket name.
    }
  }
}

# ====================================================================
# LAMBDA 2: SafeDoc_APIHandler — API de consulta para apps externas
# ====================================================================
resource "aws_lambda_function" "api_handler" {
  filename      = "api_handler_payload.zip"
  function_name = "SafeDoc_APIHandler"   # Nombre visible en la consola AWS

  role          = aws_iam_role.lambda_ai_role.arn
  # Reutiliza el mismo rol IAM que la Lambda procesadora.
  # Comparten los permisos de VPC (CreateNetworkInterface) y CloudWatch Logs.
  # En un entorno de producción más estricto, se crearía un rol dedicado
  # con solo logs:PutLogEvents + ec2:CreateNetworkInterface.

  handler       = "api_handler.lambda_handler"
  # Lambda ejecuta api_handler.lambda_handler(event, context) al recibir
  # una petición HTTP desde API Gateway.

  runtime       = "python3.11"
  # Consistencia con la capa db_layer y la Lambda procesadora.
  # Python 3.11 ofrece mejor rendimiento en cold starts (~30%) vs 3.9.

  timeout       = 30     # 30 segundos máximo
  # Una consulta SELECT simple tarda < 1s. 30s es margen más que suficiente.
  # Contraste con la Lambda procesadora (180s) que hace OCR + IA.

  memory_size   = 256    # 256 MB de RAM
  # La mitad que la procesadora porque solo ejecuta SELECT, no carga modelos
  # de IA ni procesa imágenes. Menos memoria = menor coste por invocación.

  source_code_hash = data.archive_file.api_handler_zip.output_base64sha256
  # Mismo patrón de idempotencia: si api_handler.py cambia, el hash cambia,
  # Terraform detecta el cambio y redeploya la Lambda automáticamente.

  layers = [aws_lambda_layer_version.db_layer.arn]
  # Reutiliza la misma capa PyMySQL. Sin coste adicional.

  vpc_config {
    subnet_ids         = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
    # ARQUITECTURA THREE-TIER: La Lambda API Handler se despliega en subredes privadas.
    #
    # La conectividad se resuelve mediante VPC Endpoints:
    # 1. RDS (puerto 3306): tráfico interno de VPC, autorizado en db_sg via api_handler_sg.
    # 2. CloudWatch Logs (puerto 443): VPC Interface Endpoint (com.amazonaws.[region].logs).
    #    Este endpoint crea ENIs con IP privada en las subredes privadas. Con
    #    private_dns_enabled = true, el DNS logs.[region].amazonaws.com resuelve a la
    #    IP privada del endpoint, permitiendo que la Lambda envíe logs sin necesidad
    #    de NAT Gateway ni Internet Gateway.
    #
    # Eliminación del NAT Gateway:
    # - NAT Gateway costaría ~$32/mes por AZ (≈ $64/mes con 2 AZs).
    # - El VPC Interface Endpoint de CloudWatch Logs cuesta ~$7.20/mes por AZ.
    # - Ahorro directo: ~$50/mes manteniendo el aislamiento completo de red.
    # - El tráfico de logs nunca sale a internet público — viaja por la red troncal de AWS.

    security_group_ids = [aws_security_group.api_handler_sg.id]
    # SG dedicado para la API Handler: solo egress (como lambda_sg).
    # Separado de lambda_sg por principio de mínimo privilegio.
  }

  environment {
    variables = {
      DB_HOST     = aws_db_instance.safedoc_db.address
      # Endpoint de RDS. Mismo valor que la Lambda procesadora.
      # La Lambda API Handler SOLO lee (SELECT), no escribe.
      DB_NAME     = "safedocdb"
      DB_USER     = var.db_user
      DB_PASSWORD = var.db_password
      # Mismas credenciales que la Lambda procesadora.
      # En producción se usaría Secrets Manager para rotación automática.
    }
  }

  depends_on = [aws_iam_role_policy_attachment.attach_lambda_vpc]
  # Garantiza que la política AWSLambdaVPCAccessExecutionRole esté adjunta
  # al rol ANTES de crear la Lambda. Sin esto, la Lambda podría crearse antes
  # de que el rol tenga permisos de networking, causando error en la creación
  # de las ENIs dentro de la VPC.
}

# --- 3. DISPARADOR SQS → LAMBDA ---
resource "aws_lambda_event_source_mapping" "sqs_lambda_trigger" {
  event_source_arn = aws_sqs_queue.safedoc_queue.arn
  # ARN de la cola SQS. Cuando llega un mensaje a esta cola...

  function_name    = aws_lambda_function.safedoc_processor.arn
  # ...se invoca esta función Lambda automáticamente.

  batch_size       = 1
  # Procesa un mensaje por invocación. Cada mensaje = un documento.
  # Si batch_size > 1, Lambda recibe varios mensajes juntos,
  # pero el handler ya itera sobre event["Records"] para compatibilidad.
}
```

**Flujo de datos de ambas Lambdas**:

```
FLUJO 1 — Procesamiento (SafeDoc_Processor):
1. S3 notifica a SQS → mensaje con bucket/key del documento
2. SQS activa Lambda vía event source mapping
3. Lambda lee el mensaje (bucket, key)
4. Lambda descarga/analiza el documento de S3 con Textract (OCR)
5. Lambda envía el texto a Bedrock (Claude) para resumen
6. Lambda INSERTA el resultado en RDS

FLUJO 2 — API de consulta (SafeDoc_APIHandler):
1. App externa → GET https://{api-id}.execute-api.{region}.amazonaws.com/prod/resultados
2. API Gateway recibe la petición y la reenvía a Lambda vía AWS_PROXY
3. Lambda se conecta a RDS (reutilizando conexión en warm starts)
4. Lambda ejecuta SELECT * FROM document_analysis ORDER BY created_at DESC
5. Lambda devuelve JSON con statusCode, headers y body
6. API Gateway retorna la respuesta al cliente
```

---

## 1.11 `api_gateway.tf` — API REST Serverless

```hcl
# ============================================
# API Gateway — SafeDoc REST API
# ============================================

# Recurso principal: la API REST en sí
resource "aws_api_gateway_rest_api" "safedoc_api" {
  name        = "SafeDocAPI"
  description = "API serverless para consultar resultados de análisis médicos"

  endpoint_configuration {
    types = ["REGIONAL"]
    # Tipo "REGIONAL": la API se despliega en la región actual (eu-west-1).
    # Alternativas:
    # - EDGE: distribución global vía CloudFront (mayor latencia inicial, mejor caché).
    # - PRIVATE: solo accesible desde la VPC (requiere VPC Endpoint de API Gateway).
    # Para nuestro caso, REGIONAL es la opción óptima: baja latencia para clientes
    # en Europa, sin coste adicional de CloudFront, y endpoint público para apps externas.
  }

  tags = {
    Project = "Proyecto Final AWS"
    Name    = "${var.project_name}-API"  # Ej: "SafeDoc-API"
  }
}

# Recurso hijo del root: /resultados
resource "aws_api_gateway_resource" "resultados" {
  rest_api_id = aws_api_gateway_rest_api.safedoc_api.id
  parent_id   = aws_api_gateway_rest_api.safedoc_api.root_resource_id
  # root_resource_id es el recurso "/" que API Gateway crea automáticamente.
  # Al poner parent_id = root_resource_id, este recurso se crea como "/resultados".
  path_part   = "resultados"
  # La URL completa será: https://{api-id}.execute-api.{region}.amazonaws.com/prod/resultados
}

# Método HTTP GET sobre el recurso /resultados
resource "aws_api_gateway_method" "get_resultados" {
  rest_api_id   = aws_api_gateway_rest_api.safedoc_api.id
  resource_id   = aws_api_gateway_resource.resultados.id
  http_method   = "GET"
  authorization = "NONE"
  # Sin autorización: endpoint público para demo.
  # En producción se usaría COGNITO_USER_POOLS, IAM, o un autorizador Lambda personalizado
  # para autenticar a las aplicaciones externas que consultan datos médicos.
}

# Integración Lambda: conecta el método GET con la función api_handler
resource "aws_api_gateway_integration" "lambda_integration" {
  rest_api_id             = aws_api_gateway_rest_api.safedoc_api.id
  resource_id             = aws_api_gateway_resource.resultados.id
  http_method             = aws_api_gateway_method.get_resultados.http_method
  integration_http_method = "POST"
  # ¡IMPORTANTE! Aunque el método expuesto es GET, la integración Lambda usa POST.
  # Esto es un requisito de AWS: cuando type = "AWS_PROXY", API Gateway SIEMPRE
  # invoca la Lambda mediante POST, independientemente del método HTTP original.
  # La Lambda recibe el evento con el método real en event["httpMethod"].

  type = "AWS_PROXY"
  # AWS_PROXY (Lambda Proxy Integration): API Gateway envía la petición HTTP completa
  # como evento a la Lambda y espera una respuesta en formato específico:
  # {"statusCode": 200, "headers": {...}, "body": "..."}
  # Ventajas: la Lambda tiene control total sobre códigos HTTP, headers y body.
  # Desventajas: no se pueden usar plantillas de mapeo de API Gateway (no necesario aquí).

  uri = aws_lambda_function.api_handler.invoke_arn
  # ARN de invocación de la Lambda. Este valor conecta API Gateway con la Lambda.
  # Ej: arn:aws:apigateway:eu-west-1:lambda:path/2015-03-31/functions/arn:.../invocations
}

# Permiso explícito para que API Gateway pueda invocar la Lambda
resource "aws_lambda_permission" "api_gateway" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api_handler.function_name
  principal     = "apigateway.amazonaws.com"
  # Permite al servicio API Gateway (principal) invocar la Lambda.

  source_arn    = "${aws_api_gateway_rest_api.safedoc_api.execution_arn}/*/*"
  # Restringe qué API específica puede invocar la Lambda.
  # execution_arn: arn:aws:execute-api:eu-west-1:123456789:abc123defg/*
  # /*/* significa "cualquier stage, cualquier método".
  # Sin este permiso, API Gateway devolvería "500 Internal Server Error"
  # porque no tendría autorización para invocar la función.
}

# Despliegue de la API: crea una "snapshot" inmmutable de la configuración
resource "aws_api_gateway_deployment" "safedoc_deployment" {
  rest_api_id = aws_api_gateway_rest_api.safedoc_api.id

  triggers = {
    redeployment = sha1(jsonencode([
      aws_api_gateway_resource.resultados.id,
      aws_api_gateway_method.get_resultados.id,
      aws_api_gateway_integration.lambda_integration.id,
    ]))
    # IDEMPOTENCIA DEL DESPLIEGUE: Sin este trigger, Terraform no recrearía el
    # deployment cuando cambia la configuración de recursos/métodos/integraciones.
    #
    # ¿Cómo funciona?
    # 1. jsonencode([...]) serializa los IDs de los 3 recursos a un string JSON.
    # 2. sha1() calcula el hash SHA-1 de ese string.
    # 3. Si CUALQUIER recurso cambia (nuevo ID), el hash cambia.
    # 4. Terraform detecta el cambio en el mapa `triggers` y recrea el deployment.
    #
    # Sin esto, un cambio en el método o la integración NO se reflejaría en la API
    # hasta que se hiciera un redeploy manual desde la consola.
  }

  lifecycle {
    create_before_destroy = true
    # Crea el nuevo deployment ANTES de destruir el anterior.
    # Evita que la API quede sin deployment durante unos segundos,
    # lo que causaría errores 500 en las peticiones entrantes.
    # Con create_before_destroy, el nuevo deployment toma el control
    # del stage y luego se limpia el viejo.
  }
}

# Stage "prod": entorno de producción de la API
resource "aws_api_gateway_stage" "prod" {
  deployment_id = aws_api_gateway_deployment.safedoc_deployment.id
  rest_api_id   = aws_api_gateway_rest_api.safedoc_api.id
  stage_name    = "prod"
  # El stage determina la URL base de la API:
  # https://{api-id}.execute-api.{region}.amazonaws.com/prod
  #
  # En un pipeline CI/CD real, se tendrían stages separados:
  # - "dev": despliegue automático en cada push a develop
  # - "staging": despliegue manual para pruebas de integración
  # - "prod": despliegue manual con aprobación y rollback automático

  tags = {
    Environment = "Production"
  }
}
```

**Flujo de datos de API Gateway**:

```
App Externa → GET https://{api-id}.execute-api.{region}.amazonaws.com/prod/resultados
  → API Gateway recibe petición HTTP
  → Extrae: método (GET), path (/resultados), headers, query params, body
  → Busca el recurso /resultados y el método GET en la configuración
  → Encuentra la integración AWS_PROXY → Lambda api_handler
  → Invoca Lambda via POST con el evento completo (formato API Gateway Proxy)
  → Lambda procesa: SELECT → JSON
  → Lambda responde: {"statusCode": 200, "headers": {...}, "body": "[...]"}
  → API Gateway mapea la respuesta a HTTP 200 con body JSON
  → Cliente recibe JSON con los resultados
```

**Ciclo de vida del despliegue**: Cuando se modifica cualquier recurso de la API (añadir un query parameter, cambiar la integración, modificar el método), Terraform detecta el cambio en el hash SHA-1 del trigger `redeployment`. Esto fuerza la recreación del deployment, que a su vez actualiza el stage `prod` para apuntar al nuevo deployment. Sin el trigger, los cambios en la configuración de la API no se reflejarían en el endpoint hasta hacer un redeploy manual.

---

## 1.12 `s3.tf` — Almacenamiento de Documentos

```hcl
# --- Bucket S3 principal ---
resource "aws_s3_bucket" "safedoc_storage" {
  bucket = "safedoc-storage-proyecto-final"
  # Nombre del bucket. Debe ser único globalmente en AWS.
  # Aquí se almacenan:
  # - Documentos subidos por los usuarios (PDF, PNG, JPG)
  # - El bundle de la app (safedoc_app.zip) para despliegue en EC2

  force_destroy = true
  # Permite que `terraform destroy` borre el bucket aunque tenga objetos.
  # Sin esto, habría que vaciarlo manualmente antes de destruir.
  # Para entornos productivos se debe dejar en false.

  tags = {
    Name       = "SafeDoc-Storage"
    Enviroment = "Dev"
  }
}

# --- Bloqueo de acceso público (4 bloqueos combinados) ---
resource "aws_s3_bucket_public_access_block" "storage_block_public" {
  bucket = aws_s3_bucket.safedoc_storage.id

  block_public_acls       = true
  # Bloquea la aplicación de ACLs públicas nuevas en el bucket.

  block_public_policy     = true
  # Bloquea la adición de políticas de bucket públicas.

  ignore_public_acls      = true
  # Ignora cualquier ACL pública existente.

  restrict_public_buckets = true
  # Restringe el acceso al bucket solo a cuentas de AWS autorizadas.
  # Con estos 4 flags activados, NADIE puede acceder al bucket sin credenciales IAM.
  # Los documentos médicos nunca serán accesibles públicamente por error.
}

# --- Versionado ---
resource "aws_s3_bucket_versioning" "storage_versioning" {
  bucket = aws_s3_bucket.safedoc_storage.id

  versioning_configuration {
    status = "Enabled"
    # Cada vez que se sube un archivo con el mismo nombre, S3 guarda
    # una versión anterior en lugar de sobrescribir. Permite recuperar
    # versiones antiguas de documentos en caso de modificación accidental.
  }
}

# --- Cifrado en reposo (Server-Side Encryption) ---
resource "aws_s3_bucket_server_side_encryption_configuration" "storage_crypto" {
  bucket = aws_s3_bucket.safedoc_storage.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
      # Todo objeto subido al bucket se cifra automáticamente con AES-256.
      # Usa claves gestionadas por AWS (SSE-S3). Sin coste adicional.
      # Para datos médicos sensibles, se podría usar SSE-KMS con clave propia.
    }
  }
}

# --- Notificación S3 → SQS ---
resource "aws_s3_bucket_notification" "bucket_notification" {
  bucket = aws_s3_bucket.safedoc_storage.id

  queue {
    queue_arn = aws_sqs_queue.safedoc_queue.arn
    # Cuando ocurre un evento en este bucket, se envía un mensaje a esta cola SQS.

    events    = ["s3:ObjectCreated:*"]
    # Se dispara para CUALQUIER creación de objeto:
    # - PUT (subida normal)
    # - POST (subida multipart)
    # - COPY (copia dentro de S3)
    # - CompleteMultipartUpload (archivos grandes)
    # Esto cubre tanto la subida desde el formulario Flask como desde AWS CLI.
  }

  depends_on = [aws_sqs_queue_policy.safedoc_queue_policy]
  # Garantiza que la política de la cola SQS (que autoriza a S3 a enviar mensajes)
  # exista ANTES de configurar la notificación. Sin esto, la notificación fallaría
  # porque S3 no tendría permiso para escribir en la cola.
}
```

**Flujo de datos**: Este bucket es el "puente" entre la subida del usuario y el procesamiento.

```
Usuario sube archivo → Flask llama a s3.upload_fileobj() → bucket → S3 genera evento
"ObjectCreated" → S3 notifica a SQS → SQS activa Lambda
```

---

## 1.13 `sqs.tf` — Cola de Mensajes

```hcl
# --- Cola SQS ---
resource "aws_sqs_queue" "safedoc_queue" {
  name                       = "safedoc-document-queue"
  # Nombre descriptivo visible en la consola SQS.

  delay_seconds              = 0
  # Sin retraso: los mensajes están disponibles inmediatamente tras ser enviados.
  # El procesamiento debe ser lo más rápido posible para buena UX.

  message_retention_seconds  = 86400
  # Los mensajes se retienen 24 horas (86,400 segundos).
  # Si la Lambda falla o está saturada, los mensajes no se pierden.
  # Después de 24h, SQS los elimina automáticamente.

  receive_wait_time_seconds  = 10
  # Long polling: si no hay mensajes, la Lambda espera hasta 10 segundos
  # antes de devolver vacío. Reduce el número de llamadas vacías.

  visibility_timeout_seconds = 181
  # Tiempo que un mensaje permanece "invisible" tras ser leído por la Lambda.
  # 181s > 180s (timeout de Lambda): garantiza que si la Lambda falla a los 180s,
  # el mensaje NO se vuelva visible antes de que termine.
  # Si la Lambda tarda más de 181s, otra Lambda podría procesar el mismo mensaje (duplicado).
  # En producción se usaría una cola FIFO para evitar duplicados.

  tags = { Name = "SafeDoc-Queue" }
}

# --- Política de acceso: Permite a S3 escribir en la cola ---
data "aws_iam_policy_document" "sqs_policy" {
  statement {
    effect = "Allow"        # Permite...
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
      # ...al servicio S3 (no a un usuario específico)...
    }
    actions   = ["sqs:SendMessage"]
    # ...enviar mensajes a la cola.
    resources = [aws_sqs_queue.safedoc_queue.arn]
    # Solo a esta cola específica.

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.safedoc_storage.arn]
      # PERO SOLO si el mensaje proviene de nuestro bucket S3.
      # Sin esta condición, cualquier bucket de cualquier cuenta podría enviar
      # mensajes a nuestra cola. Con ArnLike, restringimos al ARN de nuestro bucket.
    }
  }
}

resource "aws_sqs_queue_policy" "safedoc_queue_policy" {
  queue_url = aws_sqs_queue.safedoc_queue.id
  policy    = data.aws_iam_policy_document.sqs_policy.json
  # Adjunta la política de arriba a la cola, convirtiéndola en JSON.
}
```

**Flujo de datos**: SQS actúa como buffer/desacoplador entre S3 y Lambda.

```
S3 (productor) → SQS (cola) → Lambda (consumidor)
```

Si Lambda falla (error de Textract, timeout), el mensaje vuelve a la cola tras el visibility timeout y se reintenta automáticamente (hasta 3 veces por defecto en Lambda con SQS). Si falla consistentemente, el mensaje se va a una DLQ (dead-letter queue) — pero en esta arquitectura simplificada no hay DLQ configurada.

---

## 1.14 `iam.tf` — Roles y Permisos (Mínimo Privilegio)

```hcl
# Data sources para construir ARNs dinámicos
data "aws_caller_identity" "current" {}
# Obtiene el ID de cuenta AWS actual: data.aws_caller_identity.current.account_id
# Usado para construir ARNs en las políticas de Lambda.

data "aws_region" "current" {}
# Obtiene la región actual: data.aws_region.current.name
# Usado en vpc_endpoints.tf y en los ARNs de CloudWatch Logs.

# ==========================================================================
# 1. ROL PARA LAS INSTANCIAS EC2 (WEB APP)
# ==========================================================================
resource "aws_iam_role" "ec2_safedoc_role" {
  name = "SafeDoc-EC2-Web-Role"

  assume_role_policy = jsonencode({
    # Política de confianza: ¿quién puede asumir este rol?
    Version = "2012-10-17"
    Statement = [
      {
        Action    = "sts:AssumeRole"
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        # Solo el servicio EC2 puede asumir este rol.
        # Esto significa que las instancias EC2 pueden usar este rol
        # para obtener credenciales temporales.
      },
    ]
  })
}

# Política inline: permisos para S3 y SQS desde la EC2
resource "aws_iam_policy" "ec2_app_policy" {
  name        = "SafeDoc-EC2-App-Policy"
  description = "Permite subir a S3 y notificar a la cola SQS"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # Permiso 1: Subir y leer objetos de S3
      {
        Effect = "Allow"
        Action = [
          "s3:PutObject",     # upload_fileobj() en app.py — subir documentos
          "s3:GetObject"      # generate_presigned_url() — generar URLs firmadas
        ]
        Resource = ["${aws_s3_bucket.safedoc_storage.arn}/*"]
        # Solo sobre objetos dentro de nuestro bucket (el /* cubre todos los objetos).
      },
      # Permiso 2: Listar objetos de S3
      {
        Effect = "Allow"
        Action   = ["s3:ListBucket"]
        # Necesario para que la app pueda verificar si un archivo existe.
        Resource = [aws_s3_bucket.safedoc_storage.arn]
        # Solo sobre el bucket raíz (sin /*).
      },
      # Permiso 3: Interactuar con SQS
      {
        Effect = "Allow"
        Action = [
          "sqs:SendMessage",          # Enviar mensajes a la cola (no usado actualmente en app.py)
          "sqs:ReceiveMessage",       # Leer mensajes (debugging)
          "sqs:GetQueueAttributes"    # Obtener metadatos de la cola
        ]
        Resource = [aws_sqs_queue.safedoc_queue.arn]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "attach_ec2_logic" {
  role       = aws_iam_role.ec2_safedoc_role.name
  policy_arn = aws_iam_policy.ec2_app_policy.arn
  # Vincula la política al rol EC2.
}

resource "aws_iam_instance_profile" "ec2_profile" {
  name = "SafeDoc-EC2-Instance-Profile"
  role = aws_iam_role.ec2_safedoc_role.name
  # El instance profile es el "contenedor" que la EC2 usa para obtener
  # las credenciales temporales del rol. Sin esto, la EC2 no puede asumir el rol.
}

# ==========================================================================
# 2. ROL PARA LA LAMBDA (PROCESADOR IA)
# ==========================================================================
resource "aws_iam_role" "lambda_ai_role" {
  name = "SafeDoc-Lambda-AI-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      # Solo el servicio Lambda puede asumir este rol.
    }]
  })
}

# Política de permisos para la Lambda (la más completa)
resource "aws_iam_policy" "lambda_ai_policy" {
  name        = "SafeDoc-Lambda-AI-Logic-Policy"
  description = "Permisos para procesar documentos con Textract y Bedrock"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # Permiso 1: CloudWatch Logs (PARA AMBAS LAMBDAS)
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",    # Crear grupo de logs automáticamente
          "logs:CreateLogStream",   # Crear stream de logs por invocación
          "logs:PutLogEvents"       # Escribir los print() como eventos de log
        ]
        Resource = [
          "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${aws_lambda_function.safedoc_processor.function_name}:*",
          "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${aws_lambda_function.api_handler.function_name}:*"
        ]
        # PRINCIPIO DE MÍNIMO PRIVILEGIO: Se listan explícitamente los ARNs
        # de los grupos de logs de cada Lambda en lugar de usar un wildcard.
        # Así, esta política no puede escribir logs de otras funciones Lambda.
        # - Primer ARN: /aws/lambda/SafeDoc_Processor (logs de procesamiento)
        # - Segundo ARN: /aws/lambda/SafeDoc_APIHandler (logs de la API)
        # Ambos ARNs son conocidos en tiempo de plan porque function_name
        # está hardcodeado en cada recurso aws_lambda_function.
        # NOTA: El valor de function_name es conocido antes de crear la Lambda
        # (es un argumento, no un atributo computed), por lo que no hay
        # dependencia circular Lambda → IAM → Lambda.
      },
      # Permiso 2: SQS (leer y borrar mensajes)
      {
        Effect = "Allow"
        Action = [
          "sqs:ReceiveMessage",       # Leer mensajes de la cola
          "sqs:DeleteMessage",        # Borrar mensaje tras procesarlo exitosamente
          "sqs:GetQueueAttributes"    # Verificar atributos de la cola
        ]
        Resource = [aws_sqs_queue.safedoc_queue.arn]
      },
      # Permiso 3: S3 (leer objetos para pasarlos a Textract)
      {
        Effect = "Allow"
        Action   = ["s3:GetObject"]
        # Textract lee el documento directamente de S3. La Lambda pasa la referencia
        # S3Object={"Bucket": bucket, "Name": key} y Textract lo descarga internamente.
        Resource = ["${aws_s3_bucket.safedoc_storage.arn}/*"]
      },
      # Permiso 4: Textract (OCR)
      {
        Effect = "Allow"
        Action = [
          "textract:DetectDocumentText",  # OCR síncrono de documentos (usado en el código)
          "textract:AnalyzeDocument"      # Análisis con tablas/formularios (no usado actualmente)
        ]
        Resource = "*"  # Textract no soporta restricción a nivel de recurso específico
      },
      # Permiso 5: Bedrock (IA Generativa)
      {
        Effect   = "Allow"
        Action   = [
          "bedrock:InvokeModel",
          # Invoca un modelo de Bedrock (Claude 3 Haiku) para generar el resumen.
          "aws-marketplace:ViewSubscriptions",
          "aws-marketplace:Subscribe",
          "aws-marketplace:GetAppliedLicenseConfiguration"
          # Permisos de marketplace necesarios para modelos de Anthropic vía Bedrock Marketplace.
        ]
        Resource = [
          "arn:aws:bedrock:*::foundation-model/anthropic.claude-*",
          # Permite usar cualquier modelo de Claude (Haiku, Sonnet, Opus).
          "arn:aws:bedrock:*:${data.aws_caller_identity.current.account_id}:inference-profile/*",
          # Permite usar perfiles de inferencia de Bedrock en nuestra cuenta.
          "*"  # Comodín necesario para los permisos de AWS Marketplace (no se puede restringir).
        ]
      },
      # Permiso 6: EC2 Networking (requerido para Lambda en VPC)
      {
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface",    # Crear ENI en la VPC al arrancar Lambda
          "ec2:DescribeNetworkInterfaces", # Describir ENIs existentes
          "ec2:DeleteNetworkInterface"     # Eliminar ENI al apagar Lambda
        ]
        Resource = "*"  # EC2 ENI management no se restringe fácilmente por recurso
      }
    ]
  })
}

# Vincula la política inline al rol de Lambda
resource "aws_iam_role_policy_attachment" "attach_lambda_ai" {
  role       = aws_iam_role.lambda_ai_role.name
  policy_arn = aws_iam_policy.lambda_ai_policy.arn
}

# Vincula la política gestionada de AWS para acceso a VPC
resource "aws_iam_role_policy_attachment" "attach_lambda_vpc" {
  role       = aws_iam_role.lambda_ai_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
  # Política gestionada por AWS que otorga los permisos mínimos de EC2 networking
  # para que Lambda pueda crear/gestionar ENIs en una VPC.
  # Es necesario además de los permisos explícitos de ec2:CreateNetworkInterface
  # que ya incluimos en la política inline.
}
```

---

## 1.15 `keys.tf` — Generación de Clave SSH

```hcl
# ============================================
# SSH KEY — Generación, registro y persistencia
# ============================================

# Genera una clave privada RSA de 4096 bits
resource "tls_private_key" "safedoc_ssh" {
  algorithm = "RSA"
  rsa_bits  = 4096
  # Clave de 4096 bits: más segura que el estándar 2048.
  # Se genera localmente con el provider "tls" de HashiCorp.
  # La clave privada se guarda en el estado de Terraform (¡ATENCIÓN! Se debe usar
  # backend remoto cifrado en producción).
}

# Registra la clave pública en AWS para EC2
resource "aws_key_pair" "safedoc_key" {
  key_name   = "safedoc-key-pair"
  public_key = tls_private_key.safedoc_ssh.public_key_openssh
  # La clave pública se registra en EC2. AWS la inyecta en la instancia
  # al lanzarla (en ~/.ssh/authorized_keys del usuario ec2-user).
  # Luego nos conectamos con: ssh -i safedoc-key.pem ec2-user@<IP>
}

# Persiste la clave privada en un archivo local
resource "local_file" "safedoc_private_key" {
  content         = tls_private_key.safedoc_ssh.private_key_pem
  filename        = "${path.module}/safedoc-key.pem"
  # Guarda la clave privada en el directorio del proyecto.
  # El provider "local" escribe en el sistema de archivos de la máquina
  # que ejecuta Terraform (nuestra laptop/CI).

  file_permission = "0400"
  # Solo lectura para el propietario (modo Unix: r--------).
  # SSH rechaza claves con permisos demasiado abiertos.
}
```

**Flujo de datos**: Esta clave SSH permite acceder a la EC2 para debugging. No forma parte del flujo de datos de la aplicación, pero es necesaria para mantenimiento. En el `compute.tf`, se referencia con `key_name = aws_key_pair.safedoc_key.key_name`.

---

## 1.16 `bundle.tf` — Empaquetado de la App Web

```hcl
# ============================================
# EMPAQUETADO Y DESPLIEGUE — App + Schema → S3
# ============================================

# Data source: crea un ZIP con los archivos de la aplicación web
data "archive_file" "safedoc_app" {
  type        = "zip"
  output_path = "${path.module}/safedoc_app.zip"
  # El ZIP se guarda localmente y luego se sube a S3.

  source {
    filename = "schema.sql"
    content  = file("${path.module}/schema.sql")
    # file() lee el contenido desde disco. El archivo se incluye en el ZIP
    # con el nombre "schema.sql" — así se mantiene el nombre original.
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
  # Estructura resultante dentro del ZIP:
  # safedoc_app.zip
  # ├── schema.sql
  # ├── app/
  # │   ├── app.py
  # │   ├── requirements.txt
  # │   └── templates/
  # │       ├── index.html
  # │       └── dashboard.html
}

# Sube el ZIP al bucket S3
resource "aws_s3_object" "safedoc_app_zip" {
  bucket      = aws_s3_bucket.safedoc_storage.id
  key         = "safedoc_app.zip"
  # El objeto se guarda con este nombre en S3. Es la misma ruta usada en
  # user_data.sh para la descarga: aws s3 cp "s3://.../safedoc_app.zip"

  source      = data.archive_file.safedoc_app.output_path
  # El archivo ZIP generado en el paso anterior.

  source_hash = data.archive_file.safedoc_app.output_base64sha256
  # Si el contenido de cualquier archivo fuente cambia, el hash cambia,
  # y Terraform vuelve a subir el ZIP. Garantiza que la EC2 siempre
  # descargue la versión más reciente del código.

  depends_on = [aws_s3_bucket_public_subnet_access_block.storage_block_public]
  # Espera a que el bloqueo de acceso público esté configurado antes de
  # subir el archivo. Aunque el bloqueo no afecta a subidas autenticadas
  # vía Terraform, es buena práctica asegurar el orden de creación.
}
```

**Flujo de datos**: `bundle.tf` automatiza el despliegue del código de la app web. En lugar de hacer SCP manual, Terraform empaqueta la app en un ZIP, lo sube a S3, y el `user_data.sh` de la EC2 lo descarga automáticamente durante el arranque con `aws s3 cp s3://.../safedoc_app.zip`.

Esto cierra el ciclo: **el código fuente local se despliega en la nube sin intervención manual**.

```
Código local → zip via Terraform → S3 → EC2 descarga en user_data → app Flask
```

---

# 2. CÓDIGO DE LA APLICACIÓN WEB (`app/`)

---

## 2.1 `app/app.py` — Servidor Flask

```python
import os                      # Para leer variables de entorno (os.environ)
import threading               # Para proteger la conexión a BD con un Lock (thread-safety)
import boto3                   # SDK de AWS para interactuar con S3
import pymysql                 # Conector MySQL puro en Python (no requiere librerías C)
from flask import Flask, flash, redirect, render_template, request, url_for
# Flask: framework web
# flash: mensajes temporales al usuario (feedback de acciones)
# redirect, url_for: redirección HTTP entre rutas
# render_template: renderiza HTML con Jinja2 (dashboard.html, index.html)
# request: acceso a datos de la petición HTTP (archivos subidos, método, parámetros)
from werkzeug.utils import secure_filename
# secure_filename(): sanitiza nombres de archivo (elimina .., /, caracteres peligrosos)

app = Flask(__name__)
# Crea la aplicación Flask. __name__ es el nombre del módulo actual ("app").

app.secret_key = os.environ.get("FLASK_SECRET_KEY", os.urandom(24).hex())
# Clave secreta para firmar cookies de sesión.
# 1. Intenta leer FLASK_SECRET_KEY de la variable de entorno (inyectada por Terraform → user_data.sh).
# 2. Si no existe, genera una clave aleatoria de 24 bytes (solo para desarrollo local).
# La misma clave debe usarse en todas las instancias para que las sesiones funcionen.

# --- Configuración básica ---
ALLOWED_EXTENSIONS = {"pdf", "png", "jpg", "jpeg"}
# Extensions permitidas para subida. Bloquea archivos potencialmente peligrosos (.exe, .sh, .php).

BUCKET = os.environ["S3_BUCKET"]
# Nombre del bucket S3 desde variable de entorno.
# os.environ["..."] lanza KeyError si no existe → la app falla al arrancar (fail-fast).
# Esto es intencional: sin bucket, la app no puede funcionar.

DB_NAME = os.environ.get("DB_NAME", "safedocdb")
# Nombre de la BD. Usa .get() con default: si no existe la variable, usa "safedocdb".

PAGE_SIZE = 50
# Número máximo de documentos a mostrar en el Dashboard.
# Paginación simple: solo los últimos 50.

s3 = boto3.client("s3")
# Crea un cliente de S3 reutilizable. Usa las credenciales del instance profile IAM
# (no necesita access key / secret key hardcodeadas).
# El cliente se crea a nivel de módulo — se reutiliza entre peticiones.

# --- Gestión de conexión a MySQL (patrón Singleton thread-safe) ---
_connection = None              # Variable global: almacena la única conexión a BD
_lock = threading.Lock()        # Lock para evitar condiciones de carrera entre hilos

def _get_connection():
    """
    Retorna una conexión a MySQL, creándola si no existe o reconectando si se perdió.
    Usa un Lock para que solo un hilo pueda crear/reconectar a la vez.
    Este patrón evita abrir una conexión nueva por cada petición HTTP.
    """
    global _connection
    with _lock:                 # Adquiere el lock — solo un hilo entra aquí a la vez
        if _connection is None or not _connection.open:
            # Si no hay conexión o se ha cerrado (ej: timeout de RDS), crea una nueva.
            _connection = pymysql.connect(
                host=os.environ["DB_HOST"],         # Endpoint de RDS (inyectada por Terraform)
                user=os.environ["DB_USER"],         # "admin_user"
                password=os.environ["DB_PASSWORD"], # Credencial de RDS
                database=DB_NAME,                   # "safedocdb"
                connect_timeout=10,                  # Timeout de 10s para la conexión TCP
                cursorclass=pymysql.cursors.DictCursor,
                # DictCursor: cada fila se devuelve como dict (columna: valor)
                # en lugar de tupla. Permite acceder row["file_name"] en lugar de row[1].
                autocommit=True,
                # Cada INSERT/UPDATE se confirma inmediatamente.
                # IMPORTANTE para que la Lambda y la EC2 vean los datos sin
                # necesidad de COMMIT explícito.
            )
        else:
            # La conexión existe pero podría estar inactiva.
            # ping(reconnect=True) verifica si el servidor sigue respondiendo
            # y reconecta automáticamente si se perdió la conexión.
            _connection.ping(reconnect=True)
    return _connection

def _allowed_file(filename):
    """
    Verifica que la extensión del archivo esté en ALLOWED_EXTENSIONS.
    Retorna True/False.
    """
    return "." in filename and filename.rsplit(".", 1)[1].lower() in ALLOWED_EXTENSIONS
    # "." in filename: ¿tiene extensión?
    # filename.rsplit(".", 1): divide por el ÚLTIMO punto (para archivos con múltiples puntos)
    # [1]: toma la extensión (lo que va después del último punto)
    # .lower(): convierte a minúsculas para comparación case-insensitive
    # in ALLOWED_EXTENSIONS: verifica que sea pdf, png, jpg o jpeg

def _presigned_url(filename, expires=3600):
    """
    Genera una URL prefirmada de S3 para que el usuario pueda descargar
    el documento aunque el bucket sea privado.
    expires: 3600 segundos = 1 hora de validez.
    """
    return s3.generate_presigned_url(
        "get_object",                           # Acción: obtener objeto
        Params={"Bucket": BUCKET, "Key": filename},  # Bucket y ruta del archivo
        ExpiresIn=expires,                      # Tiempo de expiración en segundos
    )
    # La URL resultante tiene el token de autenticación
    # incrustado como query parameter, por lo que el navegador
    # puede descargar el archivo sin credenciales AWS.

# --- Rutas de la aplicación ---

@app.route("/health")
def health():
    """
    Health check: responde "OK" con HTTP 200.
    Utilizado por load balancers o monitoreo para verificar que la app está viva.
    No requiere BD ni S3 — es una verificación mínima.
    """
    return "OK", 200

@app.route("/", methods=["GET", "POST"])
def index():
    """
    Ruta principal: muestra el formulario de subida (GET) o procesa la subida (POST).
    Esta es la puerta de entrada del pipeline SafeDoc.
    """
    if request.method == "POST":                # El usuario envió el formulario
        file = request.files.get("document")    # Obtiene el archivo del campo "document"
        if not file or file.filename == "":     # ¿No seleccionó archivo?
            flash("Por favor, seleccione un archivo.", "warning")
            # flash() guarda un mensaje en la sesión para mostrar en la siguiente petición.
            # "warning" = categoría (se traduce a clase CSS alert-warning de Bootstrap).
            return redirect(url_for("index"))
            # Redirige a GET / para mostrar el formulario con el mensaje flash.

        if not _allowed_file(file.filename):
            # ¿Extensión no permitida?
            flash("Formato no soportado. Use PDF, PNG o JPG.", "danger")
            return redirect(url_for("index"))

        filename = secure_filename(file.filename)
        # Sanitiza el nombre: elimina /, .., caracteres no ASCII problemáticos.
        # Ej: "../../../etc/passwd" → "etc_passwd"
        # Ej: "informe médico.pdf" → "informe_mdico.pdf"

        try:
            s3.upload_fileobj(file, BUCKET, filename)
            # Sube el archivo directamente desde el stream de Flask a S3.
            # NO guarda el archivo en disco de la EC2 (streaming directo).
            # file es un FileStorage de Werkzeug (stream del upload HTTP).
            # Esto dispara el evento s3:ObjectCreated:* → SQS → Lambda.

            flash(
                f'"{filename}" subido correctamente. El sistema está procesando '
                f"el documento con IA — revise el Dashboard en unos segundos.",
                "success",
            )
        except Exception as exc:
            flash(f"Error al subir el archivo: {exc}", "danger")
            # Captura cualquier error (S3 no disponible, permisos IAM, bucket no existe...)
            # y muestra el mensaje al usuario.

        return redirect(url_for("index"))
        # Tras procesar (éxito o error), redirige al formulario limpio.
        # Esto sigue el patrón PRG (Post/Redirect/Get) para evitar reenvíos del formulario.

    # GET: muestra el formulario de subida
    return render_template("index.html")
    # Jinja2 procesa index.html y lo devuelve como HTML.

@app.route("/dashboard")
def dashboard():
    """
    Dashboard de resultados: consulta RDS y muestra los últimos documentos procesados.
    Esta ruta cierra el ciclo del pipeline, mostrando al usuario lo que la IA generó.
    """
    documents = []                              # Lista vacía por defecto
    try:
        conn = _get_connection()                # Obtiene conexión (reutilizada o nueva)

        conn.commit()
        # Fuerza un COMMIT (aunque no haya transacción pendiente).
        # En MySQL con autocommit, esto refresca el "snapshot" de la conexión,
        # asegurando que vea los INSERT que la Lambda hizo desde otra conexión.
        # Sin esto, podría mostrar datos "antiguos" por el isolation level.

        with conn.cursor() as cursor:           # Context manager: cierra el cursor al salir
            cursor.execute(
                "SELECT id, file_name, summary, created_at "
                "FROM document_analysis "
                "ORDER BY created_at DESC "     # Más recientes primero
                "LIMIT %s",                      # Placeholder parametrizado (%s)
                (PAGE_SIZE,),                    # Tupla con el valor (evita SQL injection)
            )
            documents = cursor.fetchall()        # Obtiene todas las filas como lista de dicts
            # Ej: [{"id": 1, "file_name": "informe.pdf", "summary": "...", "created_at": datetime...}, ...]

        for doc in documents:
            doc["file_url"] = _presigned_url(doc["file_name"])
            # Añade la URL prefirmada a cada documento.
            # Esto permite que el template renderice enlaces clicables al documento original.

    except Exception as exc:
        flash(f"Error al consultar la base de datos: {exc}", "danger")
        # Si RDS no está disponible o hay error de consulta, muestra el error.

    return render_template("dashboard.html", documents=documents)
    # Pasa la lista de documentos al template Jinja2.

if __name__ == "__main__":
    # Este bloque solo se ejecuta al correr: python app.py
    # NO se ejecuta cuando se usa Gunicorn (gunicorn app:app).
    # Útil para desarrollo local.

    port = int(os.environ.get("PORT", 8000))
    # Puerto desde variable de entorno (inyectada por Terraform: PORT=8000)
    # o 8000 por defecto.

    app.run(host="0.0.0.0", port=port)
    # Escucha en todas las interfaces de red (0.0.0.0),
    # no solo localhost. Necesario para que Nginx pueda hacer proxy_pass.
```

---

## 2.2 `app/requirements.txt` — Dependencias Python

```
flask==3.1.0          # Framework web. Versión fija (pin) para reproducibilidad.
                       # Provee: rutas (@app.route), templates (Jinja2), flash messages.

boto3==1.36.26        # AWS SDK para Python. Versión fija.
                       # Usado para:
                       #   - s3.upload_fileobj() → subir documentos a S3
                       #   - s3.generate_presigned_url() → URLs temporales de descarga

pymysql==1.1.1        # Conector MySQL puro en Python (no requiere mysqlclient/libmysqlclient).
                       # Usado para:
                       #   - _get_connection() → conexión a RDS
                       #   - cursor.execute() → consultas SELECT e INSERT

gunicorn==23.0.0      # Servidor WSGI para producción. Reemplaza app.run() de Flask.
                       # Ejecutado por systemd: gunicorn --workers 2 --bind 127.0.0.1:8000 app:app
                       # 2 workers = 2 procesos para manejar peticiones concurrentes.
```

---

## 2.3 `app/setup.sh` — Script de Aprovisionamiento Manual (Alternativa a user_data.sh)

```bash
#!/bin/bash
# Shebang: indica que es un script de bash.

set -e
# set -e: el script se detiene inmediatamente si cualquier comando falla (exit != 0).
# Evita continuar la ejecución si dnf install falla, por ejemplo.

APP_DIR="/opt/safedoc"                          # Directorio donde vive la app Flask
SERVICE_NAME="safedoc"                          # Nombre del servicio systemd
VENV_DIR="$APP_DIR/venv"                        # Entorno virtual Python
ENV_FILE="/etc/safedoc/env"                     # Archivo de variables de entorno
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Obtiene el directorio donde está este script. cd + pwd es más robusto que dirname solo.

echo "[SafeDoc] Actualizando paquetes del sistema..."
dnf update -y                                   # Actualiza todos los paquetes instalados en AL2023

echo "[SafeDoc] Instalando dependencias..."
dnf install -y python3 python3-pip python3-virtualenv nginx mariadb105 git
# python3: intérprete de Python 3
# python3-pip: gestor de paquetes pip
# python3-virtualenv: herramienta para entornos virtuales
# nginx: servidor web / proxy reverso (:80 → :8000)
# mariadb105: cliente MySQL (mysql CLI) para importar schema.sql
# git: opcional, para clonar el repositorio si fuera necesario

echo "[SafeDoc] Creando directorio de la aplicacion..."
mkdir -p "$APP_DIR"                             # -p crea padres si no existen
cp -r "$SCRIPT_DIR"/* "$APP_DIR/"               # Copia TODO el contenido de app/ a /opt/safedoc/

echo "[SafeDoc] Creando archivo de variables de entorno..."
if [ -f "$ENV_FILE" ]; then
    echo "[SafeDoc]   $ENV_FILE ya existe — se conserva."
    # Si ya existe (por un despliegue previo), NO sobrescribe.
else
    cat > "$ENV_FILE" << ENVEOF                 # Heredoc: escribe contenido hasta ENVEOF
DB_HOST=${DB_HOST:-<rds-endpoint>}              # Usa variable de entorno o placeholder
DB_USER=${DB_USER:-admin_user}
DB_PASSWORD=${DB_PASSWORD:-<db-password>}
DB_NAME=${DB_NAME:-safedocdb}
S3_BUCKET=${S3_BUCKET:-<s3-bucket-name>}
AWS_DEFAULT_REGION=$(curl -s http://169.254.169.254/latest/meta-data/placement/region || echo "eu-west-1")
# Obtiene la región de la metadata de EC2 (IMDSv1). Si falla, default eu-west-1.
PORT=8000
ENVEOF
    echo "[SafeDoc]   $ENV_FILE creado con placeholders — edite los valores reales."
fi
chmod 600 "$ENV_FILE"
# Permisos restrictivos: solo root puede leer (600). Las credenciales no deben ser visibles.

echo "[SafeDoc] Creando entorno virtual..."
python3 -m venv "$VENV_DIR"                     # Crea el venv
source "$VENV_DIR/bin/activate"                 # Activa el venv en el shell actual

echo "[SafeDoc] Instalando dependencias Python..."
pip install --upgrade pip                       # Actualiza pip a la última versión
pip install -r "$APP_DIR/requirements.txt"      # Instala Flask, boto3, pymysql, gunicorn

echo "[SafeDoc] Configurando servicio systemd..."
cat > /etc/systemd/system/${SERVICE_NAME}.service << SYSEOF
[Unit]
Description=SafeDoc Flask Application
After=network.target                             # Espera a que la red esté lista

[Service]
Type=simple                                      # Proceso simple (no forking)
User=ec2-user                                    # Ejecuta como ec2-user, no root (seguridad)
Group=ec2-user
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE                        # Carga variables desde /etc/safedoc/env
ExecStart=$VENV_DIR/bin/gunicorn --workers 2 --bind 127.0.0.1:\${PORT} --access-logfile - --log-level info app:app
# gunicorn escucha en 127.0.0.1 (localhost) — solo Nginx puede alcanzarlo.
# --workers 2: dos procesos worker para manejar peticiones concurrentes mínimas.
# --access-logfile -: logs de acceso a stdout (visible en journalctl).
# app:app: módulo "app" (app.py), variable "app" (Flask(__name__)).
Restart=always                                   # Reinicia si crashea
RestartSec=5                                     # Espera 5s antes de reintentar

[Install]
WantedBy=multi-user.target                       # Se inicia en el nivel de ejecución multiusuario
SYSEOF

echo "[SafeDoc] Configurando Nginx..."
cat > /etc/nginx/conf.d/safedoc.conf << NGXEOF
server {
    listen 80;                                   # Escucha en el puerto HTTP estándar
    server_name _;                               # _ = cualquier nombre de host (catch-all)
    client_max_body_size 50m;                    # Permite subidas de hasta 50 MB

    location / {
        proxy_pass http://127.0.0.1:8000;        # Redirige a Gunicorn
        proxy_set_header Host \$host;             # Pasa el header Host original
        proxy_set_header X-Real-IP \$remote_addr; # Pasa la IP real del cliente
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        # Añade la IP del cliente a la cadena X-Forwarded-For.
    }
}
NGXEOF

echo "[SafeDoc] Asignando permisos..."
chown -R ec2-user:ec2-user "$APP_DIR"
# La app debe pertenecer a ec2-user porque systemd ejecuta como ese usuario.

echo "[SafeDoc] Recargando servicios..."
systemctl daemon-reload                         # Recarga la configuración de systemd
systemctl enable ${SERVICE_NAME}                # Inicio automático al arrancar la EC2
systemctl restart ${SERVICE_NAME}               # Inicia/reinicia SafeDoc Flask
systemctl enable nginx                          # Inicio automático de Nginx
systemctl restart nginx                         # Inicia/reinicia Nginx

echo "[SafeDoc] Despliegue completado."
```

---

## 2.4 `app/templates/index.html` — Página de Subida

```html
<!DOCTYPE html>
<html lang="es">  <!-- Idioma español para accesibilidad y SEO -->
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <!-- viewport: responsive design en móviles -->
    <title>SafeDoc — Subir Documento</title>
    <link href="https://cdn.jsdelivr.net/npm/bootstrap@5.3.2/dist/css/bootstrap.min.css" rel="stylesheet">
    <!-- Bootstrap 5.3.2 desde CDN — framework CSS para diseño responsive -->
    <link href="https://cdn.jsdelivr.net/npm/bootstrap-icons@1.11.3/font/bootstrap-icons.css" rel="stylesheet">
    <!-- Bootstrap Icons — iconos vectoriales -->
</head>
<body class="bg-light">  <!-- Fondo gris claro -->

<nav class="navbar navbar-dark" style="background-color: #232f3e;">
    <!-- #232f3e = azul oscuro corporativo estilo AWS -->
    <div class="container">
        <a class="navbar-brand fw-bold" href="/">
            <i class="bi bi-shield-check"></i> SafeDoc
            <!-- Ícono de escudo verificador + nombre de la app -->
        </a>
        <a class="btn btn-outline-light btn-sm" href="/dashboard">
            <i class="bi bi-table"></i> Dashboard
            <!-- Botón secundario que lleva al Dashboard -->
        </a>
    </div>
</nav>

<div class="container py-5">  <!-- py-5 = padding vertical grande -->
    <div class="row justify-content-center">  <!-- Centra el contenido horizontalmente -->
        <div class="col-lg-6">  <!-- Ancho: 50% en pantallas grandes -->
            <div class="text-center mb-4">
                <h1 class="fw-bold" style="color: #232f3e;">
                    <i class="bi bi-cloud-upload display-4 d-block mb-2"></i>
                    <!-- Ícono grande de subida a la nube -->
                    Procesamiento Seguro de Documentos
                </h1>
                <p class="text-muted">
                    Suba un informe médico en PDF o imagen. SafeDoc extraerá el texto
                    con OCR y generará un resumen inteligente usando IA.
                </p>
            </div>

            <!-- BLOQUE JINJA2: muestra mensajes flash (éxito, warning, error) -->
            {% with messages = get_flashed_messages(with_categories=true) %}
            <!-- get_flashed_messages() obtiene los mensajes guardados con flash() -->
            <!-- with_categories=true → devuelve (categoria, mensaje) -->
            {% if messages %}
            {% for category, message in messages %}
            <!-- Itera sobre cada mensaje flash -->
            <div class="alert alert-{{ category }} alert-dismissible fade show" role="alert">
                <!-- alert-success (verde), alert-warning (amarillo), alert-danger (rojo) -->
                <!-- alert-dismissible: permite cerrar la alerta con X -->
                {{ message }}
                <!-- Jinja2 imprime el mensaje aquí -->
                <button type="button" class="btn-close" data-bs-dismiss="alert"></button>
                <!-- Botón X para cerrar (Bootstrap JS) -->
            </div>
            {% endfor %}
            {% endif %}
            {% endwith %}

            <div class="card shadow-sm border-0">  <!-- Tarjeta con sombra sutil -->
                <div class="card-body p-4">
                    <form method="POST" enctype="multipart/form-data">
                    <!-- POST: envía el archivo al backend -->
                    <!-- enctype=multipart/form-data: necesario para subir archivos -->
                        <div class="mb-3">
                            <label for="document" class="form-label fw-semibold">
                                <i class="bi bi-file-earmark-medical"></i> Seleccionar documento
                            </label>
                            <input class="form-control form-control-lg" type="file"
                                   id="document" name="document"
                                   accept=".pdf,.png,.jpg,.jpeg" required>
                            <!-- accept: restringe las extensiones visibles en el diálogo -->
                            <!-- required: HTML5 validación — no permite enviar sin archivo -->
                            <div class="form-text">Formatos aceptados: PDF, PNG, JPG</div>
                        </div>
                        <button type="submit" class="btn btn-lg w-100 text-white fw-bold"
                                style="background-color: #ff9900;">
                            <!-- #ff9900 = naranja AWS -->
                            <i class="bi bi-upload"></i> Subir Informe
                        </button>
                    </form>
                </div>
            </div>

            <!-- Footer informativo con el pipeline visual -->
            <div class="card mt-4 border-0 bg-transparent">
                <div class="card-body text-center text-muted small">
                    <i class="bi bi-info-circle"></i>
                    Al subir un documento, S3 notifica a SQS &rarr;
                    Lambda ejecuta Textract + Bedrock &rarr;
                    Resultado en RDS &rarr; Dashboard.
                    <!-- Explica el flujo de procesamiento al usuario -->
                </div>
            </div>
        </div>
    </div>
</div>

<script src="https://cdn.jsdelivr.net/npm/bootstrap@5.3.2/dist/js/bootstrap.bundle.min.js"></script>
<!-- Bootstrap JS + Popper para componentes interactivos (alerts dismiss, tooltips) -->
</body>
</html>
```

---

## 2.5 `app/templates/dashboard.html` — Tabla de Resultados

```html
<!DOCTYPE html>
<html lang="es">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>SafeDoc — Dashboard de Resultados</title>
    <link href="https://cdn.jsdelivr.net/npm/bootstrap@5.3.2/dist/css/bootstrap.min.css" rel="stylesheet">
    <link href="https://cdn.jsdelivr.net/npm/bootstrap-icons@1.11.3/font/bootstrap-icons.css" rel="stylesheet">
    <style>
        table { table-layout: auto; }
        /* La tabla ajusta columnas automáticamente */
        td { vertical-align: top !important; }
        /* Contenido alineado arriba para celdas con mucho texto */
        .summary-text {
            white-space: pre-wrap;    /* Respeta saltos de línea del resumen de IA */
            word-break: break-word;   /* Rompe palabras largas para evitar overflow */
            min-width: 350px;         /* Ancho mínimo para la columna de resumen */
            color: #444;
            line-height: 1.5;         /* Interlineado cómodo para lectura */
        }
        .navbar-amazon { background-color: #232f3e; }
        .badge-amazon { background-color: #ff9900; color: #000; }
    </style>
</head>
<body class="bg-light">

<nav class="navbar navbar-dark navbar-amazon">
    <div class="container">
        <a class="navbar-brand fw-bold" href="/">
            <i class="bi bi-shield-check"></i> SafeDoc
        </a>
        <a class="btn btn-outline-light btn-sm" href="/">
            <i class="bi bi-cloud-upload"></i> Subir documento
            <!-- Enlace de vuelta a la página de subida -->
        </a>
    </div>
</nav>

<div class="container py-4">
    <div class="d-flex justify-content-between align-items-center mb-4">
        <!-- Flexbox: título a la izquierda, badge a la derecha -->
        <h2 class="fw-bold m-0" style="color: #232f3e;">
            <i class="bi bi-clipboard2-pulse"></i> Resultados de IA
        </h2>
        <span class="badge badge-amazon fs-6">
            {{ documents|length }} documento(s)
            <!-- Jinja2: |length = filtro que cuenta elementos en la lista -->
            <!-- Muestra "3 documento(s)" por ejemplo -->
        </span>
    </div>

    <!-- Bloque de mensajes flash (igual que en index.html) -->
    {% with messages = get_flashed_messages(with_categories=true) %}
    {% if messages %}
    {% for category, message in messages %}
    <div class="alert alert-{{ category }} alert-dismissible fade show" role="alert">
        {{ message }}
        <button type="button" class="btn-close" data-bs-dismiss="alert"></button>
    </div>
    {% endfor %}
    {% endif %}
    {% endwith %}

    <!-- CONDICIONAL JINJA2: ¿hay documentos? -->
    {% if documents %}
    <!-- Bloque cuando SÍ hay resultados -->
    <div class="card shadow-sm border-0">
        <div class="card-body p-0">  <!-- Sin padding para tabla edge-to-edge -->
            <div class="table-responsive">  <!-- Scroll horizontal en móviles -->
                <table class="table table-hover align-middle mb-0">
                    <!-- table-hover: resalta fila al pasar el mouse -->
                    <thead class="table-dark">  <!-- Encabezado oscuro -->
                        <tr>
                            <th class="ps-4">#</th>          <!-- ID numérico -->
                            <th>Archivo</th>                  <!-- Nombre (enlace) -->
                            <th>Resumen del análisis</th>     <!-- Texto generado por IA -->
                            <th class="pe-4 text-end">Fecha</th>  <!-- Timestamp -->
                        </tr>
                    </thead>
                    <tbody>
                        <!-- BUCLE JINJA2: itera sobre la lista documents -->
                        {% for doc in documents %}
                        <tr>
                            <td class="ps-4 fw-semibold text-muted">{{ doc.id }}</td>
                            <!-- ID del registro en RDS -->

                            <td style="min-width: 200px;">
                                <i class="bi bi-file-earmark-text me-1" style="color: #ff9900;"></i>
                                <!-- Ícono de documento en naranja -->
                                <a href="{{ doc.file_url }}" target="_blank"
                                   class="text-decoration-none fw-medium"
                                   title="Abrir documento original (válido 1 hora)">
                                    <!-- doc.file_url fue añadido en app.py línea 104 como URL prefirmada -->
                                    <!-- target="_blank": abre en pestaña nueva -->
                                    {{ doc.file_name }}
                                    <i class="bi bi-box-arrow-up-right small ms-1"></i>
                                    <!-- Ícono de "abrir en nueva pestaña" -->
                                </a>
                            </td>

                            <td>
                                <div class="summary-text py-2">
                                    {{ doc.summary }}
                                    <!-- Texto completo del resumen generado por Bedrock -->
                                    <!-- CSS pre-wrap respeta saltos de línea del resumen -->
                                </div>
                            </td>

                            <td class="pe-4 text-end text-muted small" style="white-space: nowrap;">
                                {{ doc.created_at.strftime('%d/%m/%Y %H:%M') }}
                                <!-- Jinja2 permite llamar métodos: .strftime() formatea la fecha -->
                                <!-- Ej: "05/04/2026 14:30" -->
                            </td>
                        </tr>
                        {% endfor %}
                    </tbody>
                </table>
            </div>
        </div>
    </div>

    {% else %}
    <!-- Bloque cuando NO hay documentos (estado vacío) -->
    <div class="text-center py-5">
        <i class="bi bi-inbox display-1 text-muted"></i>
        <!-- Ícono gigante de bandeja vacía -->
        <h4 class="text-muted mt-3">No hay documentos procesados aún</h4>
        <p class="text-muted">Suba un informe médico para ver los resultados aquí.</p>
        <a href="/" class="btn btn-lg text-white fw-bold" style="background-color: #ff9900;">
            <i class="bi bi-upload"></i> Subir primer documento
            <!-- CTA (call to action) para guiar al usuario -->
        </a>
    </div>
    {% endif %}
</div>

<script src="https://cdn.jsdelivr.net/npm/bootstrap@5.3.2/dist/js/bootstrap.bundle.min.js"></script>
</body>
</html>
```

---

### 2.5.1 Optimización UI/UX — Espacio en Blanco en Resúmenes del Dashboard

**Problema encontrado**: Durante las pruebas de aceptación del Dashboard, los resúmenes generados por Bedrock aparecían con un espacio en blanco excesivo al inicio del texto. El contenido del resumen, que debería comenzar pegado al borde izquierdo de la celda de la tabla, se mostraba con una indentación visible de varios espacios. Esto degradaba la legibilidad y daba una impresión de falta de profesionalidad en la interfaz clínica.

**Causa raíz — Interacción CSS + Jinja2**: El problema surge de la combinación de dos factores técnicos:

1. **CSS `white-space: pre-wrap`** (línea 22 de `dashboard.html`): Esta regla indica al navegador que preserve los espacios en blanco y saltos de línea del texto fuente. Es necesaria para que los resúmenes generados por la IA (que incluyen saltos de línea intencionales entre párrafos) se muestren correctamente. Sin embargo, `pre-wrap` también preserva los espacios de indentación del código HTML.

2. **Indentación del código fuente HTML**: Para mantener el código legible y bien formateado, las plantillas Jinja2 usan indentación jerárquica con 4 espacios por nivel. Esto produce que la etiqueta `<div>` que contiene `{{ doc.summary }}` aparezca indentada múltiples niveles dentro de la estructura de `<table> → <tbody> → <tr> → <td>`.

La interacción fatal es:

```html
<!-- Código fuente con indentación (lo que escribe el desarrollador) -->
<td>
    <div class="summary-text py-2">{{ doc.summary }}</div>
</td>

<!-- Texto renderizado (lo que ve el navegador con pre-wrap) -->
"                    El paciente presenta dolor abdominal agudo..."
│←── indentación ──→│←── contenido real del resumen ──→│
```

El navegador, obedeciendo `pre-wrap`, incluye los 20 espacios de indentación del `<div>` como parte del texto visible, desplazando el resumen hacia la derecha.

**Solución aplicada**: Eliminar los espacios en blanco entre las etiquetas HTML que envuelven el contenido del resumen. En lugar de tener el `{{ doc.summary }}` en una línea indentada dentro del `<div>`, se coloca **inmediatamente después de la apertura de la etiqueta**, sin espacios ni saltos de línea:

```html
<!-- ❌ ANTES — Espacio en blanco visible con pre-wrap -->
                                    <td>
                                        <div class="summary-text py-2">
                                            {{ doc.summary }}
                                        </div>
                                    </td>

<!-- ✅ DESPUÉS — Sin espacio, resumen pegado al borde -->
                                    <td>
                                        <div class="summary-text py-2">{{ doc.summary }}</div>
                                    </td>
```

Al escribir `>{{ doc.summary }}</div>` en una sola línea sin espacios entre `>` y `{{`, el texto renderizado comienza exactamente donde termina la etiqueta HTML, eliminando la indentación no deseada. La regla `pre-wrap` sigue funcionando para los saltos de línea internos del resumen (los que Bedrock generó con `\n`), pero ya no arrastra los espacios de formato del HTML.

**Impacto en la experiencia del usuario clínico**: Un dashboard médico debe priorizar la legibilidad inmediata. Un resumen desplazado 20 espacios a la derecha obliga al ojo a "buscar" el inicio del texto, añadiendo fricción cognitiva innecesaria en un entorno donde cada segundo cuenta. Con la corrección, el resumen aparece alineado al margen izquierdo de la celda, permitiendo una lectura rápida y natural.

**Lección de arquitectura frontend**: Cuando se usa `white-space: pre-wrap` por necesidad funcional (preservar formato de texto generado por IA), el formateo del código fuente HTML debe sacrificar la indentación en las etiquetas que envuelven contenido dinámico. Esta es una compensación aceptable entre "código fuente bonito" y "experiencia de usuario correcta". Una alternativa más robusta para proyectos grandes sería usar un filtro Jinja2 personalizado que elimine la indentación inicial del texto antes de renderizarlo (`{{ doc.summary | trim_indent }}`), permitiendo mantener la indentación del HTML sin afectar la salida.

---

# 3. CÓDIGO DE LA FUNCIÓN LAMBDA

---

## 3.1 `lambda_code/process_doc.py` — Procesador de Documentos

```python
import json         # Para parsear el body del mensaje SQS y la respuesta de Bedrock
import os           # Para leer variables de entorno (DB_HOST, DB_PASSWORD, etc.)
import time         # Para medir tiempos de ejecución (Textract, Bedrock)

import boto3        # SDK de AWS: clientes para Textract y Bedrock
import pymysql      # Conector MySQL para escribir resultados en RDS

# --- Clientes de AWS reutilizados (fuera del handler para warm starts) ---
# Al declararlos fuera de lambda_handler(), se crean una vez cuando Lambda
# inicia (cold start) y se reutilizan en invocaciones posteriores (warm start).
# Esto ahorra entre 0.5-1 segundo por invocación.
textract = boto3.client("textract")
# Cliente para Amazon Textract (OCR). Se usa detect_document_text().

bedrock = boto3.client("bedrock-runtime")
# Cliente para Amazon Bedrock Runtime. Se usa invoke_model() con Claude.

# --- Conexión a BD reutilizada (warm invocations) ---
_connection = None
# Mismo patrón que en app.py: conexión global que sobrevive entre invocaciones.
# En Lambda, las variables globales persisten mientras el entorno de ejecución
# esté "caliente" (warm). Después de ~5-10 min sin uso, el entorno se destruye.

def _get_connection():
    """
    Retorna una conexión a MySQL (RDS), reutilizándola si existe y está viva.
    Lambda no usa threading.Lock porque es single-threaded por invocación.
    """
    global _connection
    if _connection is None or not _connection.open:
        # Si no hay conexión o se cerró (timeout de RDS, Lambda se congeló...)
        _connection = pymysql.connect(
            host=os.environ["DB_HOST"],          # Endpoint de RDS
            user=os.environ["DB_USER"],          # "admin_user"
            password=os.environ["DB_PASSWORD"],  # Credencial de RDS
            database=os.environ["DB_NAME"],      # "safedocdb"
            connect_timeout=10,
            cursorclass=pymysql.cursors.DictCursor,
        )
    else:
        # La conexión existe. Verificamos que el servidor siga respondiendo.
        _connection.ping(reconnect=True)
        # ping() envía un paquete ligero. Si el servidor no responde,
        # reconnect=True fuerza una reconexión automática.
    return _connection


def lambda_handler(event, context):
    """
    Punto de entrada de la Lambda. AWS invoca esta función por cada lote
    de mensajes SQS (batch_size=1 → un mensaje por invocación).

    event: dict con la estructura del evento SQS.
    context: objeto de Lambda runtime (tiempo restante, request ID, etc.).
    """
    connection = _get_connection()
    # Obtiene conexión a RDS. La conexión se mantiene abierta para la siguiente
    # invocación (warm start), evitando el overhead de TCP handshake + MySQL auth.

    try:
        # Itera sobre los registros del evento.
        # Aunque batch_size=1, event["Records"] es una lista por especificación.
        for record in event.get("Records", []):
            # .get("Records", []) evita KeyError si el evento no tiene Records.

            # Cada registro SQS tiene un campo "body" con el mensaje en JSON.
            body = json.loads(record.get("body", "{}"))
            # json.loads() convierte el string JSON del body a un dict de Python.
            # El body contiene el evento de S3 (si viene de notificación de bucket)
            # o campos custom como {"bucket": ..., "key": ...}.

            bucket = None   # Inicializa: se llenará desde el mensaje
            key = None      # Inicializa: se llenará desde el mensaje

            # Compatibilidad con dos formatos de mensaje:
            # FORMATO 1: Evento de notificación S3 (estructura anidada con "Records")
            if "Records" in body:
                # El body contiene un evento de notificación de S3.
                # Ej de estructura: {"Records": [{"s3": {"bucket": {"name": "..."}, "object": {"key": "..."}}}]}
                s3_records = body.get("Records", [])
                if s3_records:
                    s3_event = s3_records[0]   # Toma el primer evento S3 del array
                    # Navega por la estructura anidada para extraer bucket y key
                    bucket = s3_event.get("s3", {}).get("bucket", {}).get("name")
                    key = s3_event.get("s3", {}).get("object", {}).get("key")
                    # El uso encadenado de .get() con defaults {} evita KeyError
                    # si algún nivel intermedio falta.
            else:
                # FORMATO 2: Mensaje custom con bucket/key en el nivel raíz.
                # Ej: {"bucket": "mi-bucket", "key": "informe.pdf"}
                bucket = body.get("bucket")
                key = body.get("key")

            # Validación: ¿tenemos bucket y key?
            if not bucket or not key:
                print(f"[SafeDoc] Mensaje ignorado — falta bucket o key. Body: {json.dumps(body)}")
                # Si falta información, se ignora este mensaje y se continúa
                # con el siguiente (si hubiera más de uno).
                # SQS eliminará el mensaje porque la Lambda no lanzó excepción.
                continue

            print(f"[SafeDoc] Procesando: s3://{bucket}/{key}")
            # Log visible en CloudWatch. Útil para debugging y monitoreo.

            # ============================================================
            # PASO 1: OCR con Amazon Textract
            # ============================================================
            start = time.time()
            # Marca de tiempo para medir duración.

            textract_resp = textract.detect_document_text(
                Document={"S3Object": {"Bucket": bucket, "Name": key}}
            )
            # Llamada SÍNCRONA a Textract. La Lambda se bloquea hasta que Textract responde.
            # Textract lee el documento directamente desde S3 (no hay que descargarlo).
            # Soporta PDF (multipágina) e imágenes (PNG, JPEG).
            # Límite: documentos de hasta ~5 MB.

            print(f"[SafeDoc] Textract tardó {time.time() - start:.1f}s")
            # Log del tiempo de OCR. Ej: "Textract tardó 3.2s"

            # Extrae y concatena todo el texto detectado como líneas
            full_text = " ".join(
                item["Text"]
                # item["Text"] es el texto de un bloque individual.
                for item in textract_resp["Blocks"]
                # textract_resp["Blocks"] contiene todos los bloques detectados
                # (líneas, palabras, tablas, formularios...).
                if item["BlockType"] == "LINE"
                # Filtra solo bloques de tipo "LINE". Descarta "WORD" (más granular)
                # para evitar duplicados. Cada LINE ya contiene el texto completo de una línea.
            )
            # " ".join() une todas las líneas con espacios entre ellas.

            # Validación: ¿se extrajo texto?
            if not full_text.strip():
                # Si el texto está vacío o solo tiene espacios...
                print(f"[SafeDoc] Sin texto en {key}, omitiendo")
                continue  # Salta al siguiente registro sin guardar en RDS.

            # ============================================================
            # PASO 2: Resumen con Amazon Bedrock (Claude)
            # ============================================================
            prompt = (
                f"Resume el siguiente informe médico. IMPORTANTE: Empieza directamente "
                f"con el resumen, NO incluyas títulos como '# Resumen Profesional', "
                f"ni introducciones, ni saludos. Solo el contenido: \n\n"
                f"{full_text[:10000]}"
                # Trunca el texto a 10,000 caracteres.
                # Claude 3 Haiku soporta hasta 200K tokens (~150K palabras), pero
                # truncar ahorra costes y latencia. 10K caracteres es suficiente
                # para informes médicos típicos.
            )

            start = time.time()
            try:
                bedrock_resp = bedrock.invoke_model(
                    modelId="eu.anthropic.claude-haiku-4-5-20251001-v1:0",
                    # Modelo específico de Claude Haiku. Se usa el ARN regional
                    # con prefijo "eu" por la región eu-west-1.

                    body=json.dumps({
                        # json.dumps() serializa el dict a string JSON.
                        "anthropic_version": "bedrock-2023-05-31",
                        # Versión de la API de Anthropic en Bedrock.

                        "max_tokens": 500,
                        # Máximo de tokens en la respuesta. Un resumen médico
                        # típico es de 100-250 tokens (unas 2-4 frases).

                        "temperature": 0,
                        # 0 = respuestas deterministas (sin creatividad).
                        # Para uso médico, queremos respuestas precisas y consistentes,
                        # no creativas.

                        "messages": [{"role": "user", "content": prompt}],
                        # Lista de mensajes en formato conversacional.
                        # role: "user" = mensaje del usuario.
                        # content: el prompt completo (texto médico a resumir).
                    }),
                )

                # La respuesta de Bedrock viene en el campo "body" como un stream.
                result = json.loads(bedrock_resp["body"].read())
                # .read() consume el stream binario.
                # json.loads() convierte el JSON a dict.

                summary = result["content"][0]["text"]
                # Estructura de respuesta de Claude:
                # {
                #   "content": [
                #     {"type": "text", "text": "Resumen del informe médico aquí..."}
                #   ],
                #   "stop_reason": "end_turn", ...
                # }
                # [0] = primer bloque de contenido
                # ["text"] = el texto generado

                print(f"[SafeDoc] Bedrock tardó {time.time() - start:.1f}s")

            except Exception as e:
                print(f"[SafeDoc] Error llamando a Bedrock: {e}")
                summary = "Error al generar resumen inteligente."
                # Si Bedrock falla (rate limit, modelo no disponible, error de API),
                # guarda un mensaje de error en lugar del resumen.
                # La Lambda NO lanza excepción — procesa el error gracefulmente.

            # ============================================================
            # PASO 3: Guardar en RDS
            # ============================================================
            with connection.cursor() as cursor:
                # with = context manager, cierra el cursor al salir.
                cursor.execute(
                    "INSERT INTO document_analysis (file_name, summary) VALUES (%s, %s)",
                    (key, summary),
                    # Consulta PARAMETRIZADA: %s son placeholders que pymysql
                    # escapa automáticamente. Esto PREVIENE SQL injection.
                    # (file_name, summary) = tupla con valores a insertar.
                )
            connection.commit()
            # Confirma la transacción. Necesario porque _get_connection NO usa
            # autocommit=True (a diferencia de app.py).
            # Sin commit(), el INSERT no se persiste.

            print(f"[SafeDoc] Resumen guardado para {key}")
            # Log de éxito en CloudWatch.

    except Exception as exc:
        print(f"[SafeDoc] ERROR: {exc}")
        raise
        # Re-lanza la excepción. Lambda interpreta esto como fallo y:
        # 1. No elimina el mensaje de SQS (se vuelve visible tras visibility timeout)
        # 2. Reintenta la invocación (hasta el máximo configurado)
        # 3. Tras varios fallos, el mensaje podría ir a una DLQ (no configurada aquí)

    return {"statusCode": 200, "body": "Procesado y guardado con éxito"}
    # Respuesta exitosa. Lambda elimina el mensaje de SQS automáticamente.
```

**Flujo completo de Lambda**:

```
SQS Message → lambda_handler()
  → _get_connection() → RDS (conexión reutilizada)
  → for record in event["Records"]
    → json.loads(body)
    → Extraer bucket/key del evento S3 (anidado o plano)
    → VALIDAR: ¿bucket y key presentes?
    → PASO 1: textract.detect_document_text(S3Object) → full_text
    → VALIDAR: ¿full_text no vacío?
    → PASO 2: bedrock.invoke_model(Claude, prompt + full_text[:10000]) → summary
    → PASO 3: cursor.execute(INSERT ... VALUES (key, summary)) → connection.commit()
  → return 200 (éxito)
```

---

## 3.2 `lambda_code/api_handler.py` — API Handler para Consultas HTTP

```python
import json         # Para serializar la respuesta a JSON (json.dumps)
import os           # Para leer variables de entorno (DB_HOST, DB_PASSWORD, etc.)

import pymysql      # Conector MySQL para leer resultados desde RDS

# --- Conexión a BD reutilizada entre warm invocations ---
_connection = None
# Mismo patrón que process_doc.py y app.py: la conexión se crea una vez
# durante el cold start y se reutiliza en invocaciones posteriores.
# Esto evita el overhead de TCP handshake + MySQL auth (~100-300ms)
# en cada petición HTTP. En producción con mucho tráfico, RDS Proxy
# sería una alternativa mejor para gestionar el pool de conexiones.

def _get_connection():
    """
    Retorna una conexión a MySQL. Si no existe o está cerrada, la crea.
    Si existe y está viva, la reutiliza tras verificar con ping().
    Lambda es single-threaded por invocación → no necesita threading.Lock.
    """
    global _connection
    if _connection is None or not _connection.open:
        # Cold start: primera invocación o conexión cerrada por timeout de RDS.
        _connection = pymysql.connect(
            host=os.environ["DB_HOST"],          # Endpoint de RDS
            user=os.environ["DB_USER"],          # "admin_user"
            password=os.environ["DB_PASSWORD"],  # Credencial de RDS
            database=os.environ["DB_NAME"],      # "safedocdb"
            connect_timeout=5,                    # Timeout menor que process_doc (5s vs 10s)
            # La API debe responder rápido. Si RDS no está disponible en 5s,
            # es mejor fallar rápido y que API Gateway devuelva 500.
            cursorclass=pymysql.cursors.DictCursor,
            # DictCursor: cada fila se obtiene como {"id": 1, "file_name": "...", ...}
            # Esto permite que json.dumps() serialice las filas directamente a JSON
            # sin necesidad de transformación manual (dict → dict es directo).
        )
    else:
        # Warm start: la conexión ya existe. Verificar que siga viva.
        _connection.ping(reconnect=True)
        # ping(): envía un paquete ligero al servidor MySQL.
        # reconnect=True: si el servidor no responde, crea una nueva conexión.
        # Esto maneja el caso de que RDS haya rotado el backend por mantenimiento.
    return _connection


def lambda_handler(event, context):
    """
    Punto de entrada invocado por API Gateway.
    
    Parámetros del evento (formato API Gateway Proxy Integration):
    - event["httpMethod"]: "GET"
    - event["path"]: "/resultados"
    - event["queryStringParameters"]: {...} (no usado actualmente, pero extensible)
    - event["headers"]: {...}
    
    Retorna un dict con el formato que API Gateway Proxy espera:
    {
        "statusCode": 200,
        "headers": {"Content-Type": "application/json", ...},
        "body": "{\"count\": 5, \"results\": [...]}"
    }
    """
    connection = _get_connection()

    try:
        with connection.cursor() as cursor:
            # Context manager: garantiza que cursor.close() se llame al salir,
            # incluso si ocurre una excepción. Evita leaks de cursores.
            
            cursor.execute(
                "SELECT * FROM document_analysis ORDER BY created_at DESC"
            )
            # SELECT *: obtiene todas las columnas (id, file_name, summary, created_at).
            # No se usa LIMIT: la API devuelve TODO el historial de análisis.
            # En producción se añadiría paginación vía query params (?limit=50&offset=0)
            # para evitar respuestas enormes y sobrecargar la BD.
            #
            # ORDER BY created_at DESC: resultados más recientes primero.
            # El índice idx_created_at (definido en schema.sql) acelera esta consulta.
            
            rows = cursor.fetchall()
            # fetchall(): carga TODAS las filas en memoria.
            # rows es una lista de dicts: [{"id": 1, "file_name": "...", ...}, ...]
            #
            # NOTA: Si hubiera millones de registros, fetchall() agotaría la memoria
            # de Lambda (256 MB). En ese caso, se usaría un cursor server-side
            # (pymysql.cursors.SSCursor) para iterar sin cargar todo en RAM.

        # Construcción de la respuesta en formato API Gateway Proxy Integration
        return {
            "statusCode": 200,
            # HTTP 200 OK: la consulta se ejecutó correctamente.
            
            "headers": {
                "Content-Type": "application/json",
                # Indica que el body es JSON. Sin este header, algunos clientes
                # interpretarían la respuesta como texto plano.
                
                "Access-Control-Allow-Origin": "*",
                # CORS: permite que cualquier origen (dominio web, app móvil)
                # pueda llamar a esta API desde el navegador.
                # Sin este header, las peticiones desde JavaScript en un dominio
                # distinto al de API Gateway serían bloqueadas por el navegador
                # con el error: "No 'Access-Control-Allow-Origin' header present".
                # En producción se restringiría a dominios específicos.
            },
            
            "body": json.dumps(
                {"count": len(rows), "results": rows},
                default=str
            ),
            # json.dumps() serializa el dict a string JSON.
            # 
            # Estructura de la respuesta:
            # {
            #   "count": 3,
            #   "results": [
            #     {
            #       "id": 1,
            #       "file_name": "informe.pdf",
            #       "summary": "El paciente presenta...",
            #       "created_at": "2026-04-05 14:30:00"
            #     },
            #     ...
            #   ]
            # }
            #
            # default=str: si algún valor no es serializable directamente
            # (ej: objetos datetime de MySQL), se convierte a string.
            # PyMySQL con DictCursor ya devuelve datetime como objeto Python,
            # y json.dumps lo serializa correctamente a string ISO.
            # default=str es un safety net para tipos inesperados.
        }

    except Exception as exc:
        # Gestión de errores graceful: en lugar de lanzar una excepción
        # (que API Gateway convertiría en un error 502 opaco), atrapamos
        # el error y devolvemos un JSON estructurado con HTTP 500.
        print(f"[SafeDoc-API] Error: {exc}")
        # Log en CloudWatch para debugging operacional.
        
        return {
            "statusCode": 500,
            # HTTP 500 Internal Server Error: algo falló en el servidor.
            # Puede ser: RDS no disponible, credenciales incorrectas,
            # timeout de conexión, tabla no existe, etc.
            
            "headers": {"Content-Type": "application/json"},
            # Sin CORS en error para simplificar.
            
            "body": json.dumps({"error": str(exc)}),
            # Mensaje de error legible para el cliente.
            # En producción se devolvería un mensaje genérico para no
            # exponer detalles internos (ej: nombres de tablas, estructura de BD).
        }
```

**Flujo de la API Handler**:

```
API Gateway → lambda_handler(event, context)
  → _get_connection() → RDS (conexión reutilizada, warm start < 1ms)
  → cursor.execute(SELECT * FROM document_analysis ORDER BY created_at DESC)
  → cursor.fetchall() → lista de dicts [{"id": 1, ...}, ...]
  → json.dumps({"count": N, "results": rows})
  → return {"statusCode": 200, "headers": {...}, "body": "..."}
  → API Gateway recibe la respuesta → HTTP 200 + JSON → Cliente

En caso de error:
  → pymysql.connect() falla (RDS caído, credenciales mal)
  → Exception capturada
  → return {"statusCode": 500, "body": '{"error": "..."}'}
  → API Gateway → HTTP 500 + JSON → Cliente
```

**Decisiones de diseño**:

1. **DictCursor**: Permite serializar filas directamente a JSON. Si se usara el cursor por defecto (tuplas), habría que mapear manualmente cada columna: `{"id": row[0], "file_name": row[1], ...}`. DictCursor elimina ese boilerplate.

2. **CORS abierto**: `Access-Control-Allow-Origin: *` permite que cualquier aplicación web (React, Angular, app móvil) consuma la API sin configuración adicional. En producción con datos médicos, se restringiría al dominio específico de la aplicación cliente.

3. **Sin paginación**: La versión actual devuelve todos los registros. Para un sistema en producción, se implementaría paginación basada en cursor (`?limit=50&last_id=123`) para manejar grandes volúmenes de datos sin agotar la memoria de Lambda.

4. **Error 500 estructurado**: En lugar de lanzar una excepción no controlada, se captura el error y se devuelve un JSON con `{"error": "..."}`. Esto permite que el cliente muestre un mensaje útil en lugar de un error genérico "Internal Server Error".

---

# 4. SCRIPTS Y CONFIGURACIÓN

---

## 4.1 `schema.sql` — Esquema de Base de Datos MySQL

```sql
-- ============================================
-- SafeDoc — Esquema de Base de Datos
-- ============================================

USE safedocdb;
-- Selecciona la base de datos. Asume que ya fue creada por RDS al lanzar la instancia.
-- RDS crea automáticamente la BD especificada en db_name = "safedocdb".

CREATE TABLE IF NOT EXISTS document_analysis (
  -- IF NOT EXISTS: idempotente. Si la tabla ya existe (ej: re-ejecución del script),
  -- no lanza error. Seguro para ejecutar múltiples veces.

  id         INT AUTO_INCREMENT PRIMARY KEY,
  -- INT: entero de 4 bytes (hasta ~2 billones de registros).
  -- AUTO_INCREMENT: se incrementa automáticamente con cada INSERT.
  -- PRIMARY KEY: clave primaria = índice único + NOT NULL.
  -- Esta columna se usa en el Dashboard como "#" (identificador numérico).

  file_name  VARCHAR(255) NOT NULL,
  -- VARCHAR(255): texto de longitud variable, máximo 255 caracteres.
  -- NOT NULL: campo obligatorio. No se permiten NULL.
  -- Almacena el nombre del archivo en S3 (ej: "informe_apendicectomia.pdf").
  -- 255 caracteres es suficiente para nombres de archivo con rutas.

  summary    TEXT NOT NULL,
  -- TEXT: hasta 65,535 caracteres. Para resúmenes generados por IA.
  -- Aunque el resumen típico es de 500-2000 caracteres, TEXT da margen.
  -- NOT NULL: siempre debe haber un resumen (o mensaje de error).

  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  -- TIMESTAMP: fecha y hora (formato: '2026-04-05 14:30:00').
  -- DEFAULT CURRENT_TIMESTAMP: si no se especifica, usa la fecha/hora actual.
  -- Se usa en el Dashboard para mostrar "05/04/2026 14:30".
  -- Se ordena con ORDER BY created_at DESC (más recientes primero).

  INDEX idx_file_name (file_name),
  -- Índice secundario en file_name. Acelera búsquedas por nombre de archivo.
  -- Ej: SELECT * FROM document_analysis WHERE file_name = 'informe.pdf'.

  INDEX idx_created_at (created_at)
  -- Índice secundario en created_at. Acelera el ORDER BY created_at DESC
  -- que se ejecuta en cada carga del Dashboard.
  -- Sin este índice, MySQL haría un file sort sobre toda la tabla.

) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
-- ENGINE=InnoDB: motor transaccional con soporte para FOREIGN KEYs (no usadas aquí).
-- CHARSET=utf8mb4: soporta emojis y caracteres especiales (4 bytes por carácter).
-- COLLATE=utf8mb4_unicode_ci: ordenamiento case-insensitive para español.
```

**Flujo de datos**: Esta tabla es el destino final del procesamiento. La Lambda INSERTA y la EC2 SELECT. Es el punto de intercambio de datos entre el componente serverless (Lambda) y el componente web (Flask).

---

## 4.2 `user_data.sh` — Script de Arranque de la EC2

```bash
#!/bin/bash
# Ejecutado automáticamente por EC2 al lanzar la instancia (cloud-init).
# En Amazon Linux 2023, se ejecuta como root.

set -e
# Detiene el script si cualquier comando falla.

# Redirección de logs: captura toda la salida a un archivo y a syslog.
exec > >(tee /var/log/user-data.log | logger -t user-data -s) 2>&1
# tee: escribe en archivo Y en stdout simultáneamente.
# logger: envía al syslog de systemd (visible con journalctl).
# 2>&1: redirige stderr a stdout (todo va al mismo destino).
# Resultado: todo el output del script se guarda en /var/log/user-data.log
# y también es visible en la consola EC2 y CloudWatch Logs.

APP_DIR="/opt/safedoc"                    # Directorio de la app Flask
ENV_DIR="/etc/safedoc"                    # Directorio de configuración
ENV_FILE="$ENV_DIR/env"                   # Archivo de variables de entorno
UNZIP_DIR="/home/ec2-user/safedoc"        # Donde se descomprime el bundle
SCHEMA_FILE="$UNZIP_DIR/schema.sql"       # Ubicación del schema SQL
ZIP_FILE="/home/ec2-user/safedoc_app.zip" # Bundle descargado de S3

echo "[SafeDoc] Limpiando procesos previos..."
# Por si la EC2 se está recreando sobre una AMI o volumen persistente.
sudo systemctl stop safedoc || true       # || true: no falla si el servicio no existe
sudo pkill -f gunicorn || true            # Mata procesos gunicorn residuales
sudo pkill -f python3 || true             # Mata procesos python residuales

echo "[SafeDoc] === INICIO user-data $(date) ==="

# ====================================================================
# OBTENCIÓN DE TOKEN IMDSv2 (Instance Metadata Service v2)
# Amazon Linux 2023 requiere tokens para acceder a los metadatos.
# ====================================================================
echo "[SafeDoc] Obteniendo token IMDSv2..."
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
# curl -X PUT con header especial para obtener un token.
# 169.254.169.254 es la IP del servicio de metadatos de EC2.
# TTL de 6 horas (21600s). El token se usará para consultas subsiguientes.

_imds() {
    # Función helper para consultar metadatos con el token.
    curl -s -H "X-aws-ec2-metadata-token: $TOKEN" \
        "http://169.254.169.254/latest/meta-data/$1"
    # $1 es el path del metadato (ej: "placement/region", "public-ipv4").
    # -s: silencioso (no muestra progreso de descarga).
}

AWS_REGION=$(_imds placement/region)
# Obtiene la región de la instancia. Ej: "eu-west-1".
# Se usa para configurar AWS_DEFAULT_REGION en el env file.
PUBLIC_IP=$(_imds public-ipv4)
# Obtiene la IP pública. Se muestra al final del script para comodidad.
echo "[SafeDoc]   Region=$AWS_REGION  PublicIP=$PUBLIC_IP"

echo "[SafeDoc] Instalando paquetes del sistema..."
dnf update -y
# Actualiza todos los paquetes instalados a las últimas versiones.
dnf install -y python3 python3-pip python3-virtualenv nginx mariadb105 nano unzip
# python3, pip, virtualenv: runtime de Python
# nginx: proxy reverso (puerto 80 → puerto 8000)
# mariadb105: cliente mysql CLI para importar schema.sql
# nano: editor de texto para debugging manual
# unzip: para descomprimir el bundle de la app

echo "[SafeDoc] Creando directorio de configuracion..."
mkdir -p "$ENV_DIR"
chown -R ec2-user:ec2-user "$ENV_DIR"

echo "[SafeDoc] Escribiendo variables de entorno..."
cat > "$ENV_FILE" << ENVEOF
# Las variables ${db_endpoint}, ${db_user}, etc. son SUSTITUIDAS por Terraform
# mediante templatefile() en compute.tf:24.
# No son variables de bash — solo placeholders reemplazados antes de que el script
# llegue a la EC2.
DB_HOST=${db_endpoint}
DB_USER=${db_user}
DB_PASSWORD=${db_pass}
DB_NAME=safedocdb
S3_BUCKET=${bucket_docs}
SQS_URL=${sqs_url}
AWS_DEFAULT_REGION=$AWS_REGION
# $AWS_REGION es una variable de bash (definida en línea 35 de este script).
FLASK_SECRET_KEY=${FLASK_SECRET_KEY}
PORT=8000
ENVEOF
chmod 600 "$ENV_FILE"
# Permisos restrictivos: solo root puede leer credenciales.

echo "[SafeDoc] Descargando app bundle desde S3..."
aws s3 cp "s3://${bucket_docs}/safedoc_app.zip" "$ZIP_FILE" \
    && echo "[SafeDoc]   Descargado $(du -h "$ZIP_FILE" | cut -f1)" \
    || echo "[SafeDoc]   ATENCION: Fallo la descarga desde S3."
# aws s3 cp: descarga desde S3 usando credenciales del instance profile.
# bucket_docs fue inyectado por Terraform: es el nombre del bucket.
# du -h: muestra tamaño en formato humano (ej: "12K").

echo "[SafeDoc] Descomprimiendo app bundle..."
mkdir -p "$UNZIP_DIR"
unzip -o "$ZIP_FILE" -d "$UNZIP_DIR"
# -o: sobrescribe archivos existentes sin preguntar.
# -d: directorio destino.
rm -f "$ZIP_FILE"
# Elimina el ZIP para liberar espacio.

if [ -d "$UNZIP_DIR/app" ]; then
    cp -r "$UNZIP_DIR/app" "$APP_DIR"
    # Copia la carpeta app/ (con app.py, templates/, requirements.txt)
    # a /opt/safedoc.
    echo "[SafeDoc]   app/ copiada a $APP_DIR"
else
    echo "[SafeDoc]   ATENCION: No se encontro la carpeta app/ en el zip."
    mkdir -p "$APP_DIR"/templates
fi

echo "[SafeDoc] Verificando schema.sql..."
if [ -f "$SCHEMA_FILE" ]; then
    echo "[SafeDoc]   $SCHEMA_FILE listo para importar."
else
    echo "[SafeDoc]   ATENCION: schema.sql no encontrado."
fi

echo "[SafeDoc] Creando entorno virtual Python..."
python3 -m venv "$APP_DIR/venv"
source "$APP_DIR/venv/bin/activate"
pip install --upgrade pip
pip install -r "$APP_DIR/requirements.txt"
# Instala Flask 3.1.0, boto3 1.36.26, pymysql 1.1.1, gunicorn 23.0.0

echo "[SafeDoc] Configurando systemd (safedoc.service)..."
cat > /etc/systemd/system/safedoc.service << SYSEOF
[Unit]
Description=SafeDoc Flask Application
After=network.target

[Service]
Type=simple
User=ec2-user
Group=ec2-user
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
# Carga DB_HOST, DB_USER, etc. como variables de entorno para el proceso.
Environment="PATH=$APP_DIR/venv/bin:/usr/local/bin:/usr/bin:/bin"
# PATH modificado para usar el Python del venv prioritariamente.
ExecStart=$APP_DIR/venv/bin/gunicorn --workers 2 --bind 127.0.0.1:\${PORT} --access-logfile - --log-level info app:app
# \${PORT} — escapado para que systemd expanda la variable, no el heredoc.
Restart=always
RestartSec=5
StartLimitIntervalSec=0
# Sin límite de reinicios (importante para entornos de demo).

[Install]
WantedBy=multi-user.target
SYSEOF

echo "[SafeDoc] Configurando Nginx (reverse proxy :80 → :8000)..."
cat > /etc/nginx/conf.d/safedoc.conf << NGXEOF
server {
    listen 80;
    server_name _;
    client_max_body_size 50m;          # Límite de subida: 50 MB

    location / {
        proxy_pass http://127.0.0.1:8000;
        # Nginx recibe en :80 y reenvía a Gunicorn en :8000.
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        # Headers para que Flask sepa la IP real del cliente.
    }
}
NGXEOF

echo "[SafeDoc] Asignando permisos..."
chown -R ec2-user:ec2-user "$APP_DIR"

echo "[SafeDoc] Esperando a que RDS este disponible..."
for i in $(seq 1 30); do
    # Bucle: intenta hasta 30 veces (30 × 10s = 5 minutos máximo).
    if timeout 3 bash -c "echo >/dev/tcp/${db_endpoint}/3306" 2>/dev/null; then
        # Test de conectividad TCP: intenta abrir conexión al puerto 3306.
        # /dev/tcp/HOST/PORT es un feature de bash para testear conectividad.
        # timeout 3: máximo 3 segundos por intento.
        echo "[SafeDoc]   RDS responde en puerto 3306 (intento $i)."
        break  # Sale del bucle si RDS responde.
    fi
    echo "[SafeDoc]   Intento $i/30 — esperando RDS..."
    sleep 10  # Espera 10 segundos antes de reintentar.
done
# La RDS tarda entre 5-10 minutos en crearse. Este bucle espera pacientemente.

echo "[SafeDoc] Verificando / importando base de datos..."
if [ -f "$SCHEMA_FILE" ]; then
    MYSQL_PWD="${db_pass}" mysql -h "${db_endpoint}" -u "${db_user}" safedocdb < "$SCHEMA_FILE" 2>/dev/null || true
    # MYSQL_PWD es la variable de entorno que mysql CLI usa como contraseña.
    # < schema.sql: redirige el contenido del archivo a mysql (ejecución batch).
    # 2>/dev/null: suprime errores (ej: tabla ya existe).
    # || true: no falla el script si mysql falla.
else
    echo "[SafeDoc]   ATENCION: schema.sql no existe."
fi

chmod 644 "$ENV_FILE"  # Permite lectura a ec2-user

sync    # Fuerza escritura de buffers a disco
sleep 2 # Pequeña pausa para estabilidad

systemctl daemon-reload
systemctl enable safedoc   # Inicio automático al arrancar
systemctl start safedoc    # Inicia Flask/Gunicorn AHORA
systemctl enable nginx
systemctl start nginx      # Inicia Nginx AHORA

echo "[SafeDoc] Haciendo las variables permanentes para ec2-user..."
sed 's/^/export /' "$ENV_FILE" >> /home/ec2-user/.bashrc
# sed añade "export " al inicio de cada línea del env file.
# Ej: "DB_HOST=xxx" → "export DB_HOST=xxx"
# >> .bashrc: añade al final del archivo (no sobrescribe).
# Así, cuando ec2-user hace SSH, tiene las variables disponibles automáticamente.
chown ec2-user:ec2-user /home/ec2-user/.bashrc

echo ""
echo "=============================================="
echo " SafeDoc Lite — EC2 aprovisionada"
echo "=============================================="
echo " Accede a:      http://$PUBLIC_IP"
echo " Dashboard:     http://$PUBLIC_IP/dashboard"
echo " Health check:  http://$PUBLIC_IP/health"
echo " Logs:          /var/log/user-data.log"
echo "=== FIN user-data $(date) ==="
```

---

## 4.3 `deploy.txt` — Instrucciones de Despliegue Manual (Legacy)

```
# 1. Copiar app a la EC2
scp -r app/ ec2-user@<IP_PUBLICA>:~/
# scp: secure copy sobre SSH. Copia la carpeta app/ al home del usuario ec2-user.
# Requiere safedoc-key.pem configurada en ~/.ssh/config o ssh-agent.

# 2. Ejecutar setup (con sudo)
ssh ec2-user@<IP_PUBLICA>      # Conecta por SSH a la EC2
sudo mv ~/app /opt/safedoc      # Mueve la app a /opt (directorio estándar para apps)
sudo /opt/safedoc/setup.sh      # Ejecuta setup.sh como root
# setup.sh instala dependencias, crea venv, configura systemd + Nginx.

# 3. Cargar la tabla en RDS (una sola vez)
mysql -h <rds-endpoint> -u admin -p safedocdb < schema.sql
# mysql CLI: conecta a RDS y ejecuta schema.sql.
# -p: pide contraseña interactivamente (más seguro que pasarla en línea de comandos).
# Este comando crea la tabla document_analysis si no existe.
```

**Nota**: Este archivo es **legacy** — el despliegue real se hace 100% con Terraform + `user_data.sh`. Las instrucciones manuales son un plan B para debug o entornos locales.

---

# 5. ARCHIVOS DE DOCUMENTACIÓN

---

## 5.1 `ARCHITECTURE.md` — Documentación de Arquitectura (314 líneas)

Documento exhaustivo que cubre:
- Resumen ejecutivo del proyecto
- Diagrama del flujo de datos (5 etapas)
- Desglose detallado de cada componente (red, cómputo, BD, serverless, almacenamiento)
- Estructura del proyecto (árbol de directorios)
- Correspondencia flujo ↔ archivos (tabla de mapeo)
- Descripción de la interfaz de usuario (pantallas, ejemplos de resúmenes)
- Estado del entorno de desarrollo (alertas IDE, versiones)
- Anexo de dimensionamiento y límites

---

## 5.2 `DEMO_GUIDE.md` — Guión de Presentación (236 líneas)

Guión detallado para una demo de 15-20 minutos:
- **Fase 1** (5-8 min): `terraform init → plan → apply` con comentarios para llenar el silencio
- **Fase 2** (2 min): Explicación del diagrama de flujo
- **Fase 3** (5 min): Demo en vivo (subir PDF, mostrar CloudWatch, ver Dashboard)
- **Fase 4** (2 min): Cierre con resumen de costes (~$0.03 por demo) y `terraform destroy`
- Plan B con soluciones rápidas para problemas comunes

---

# 6. ARCHIVOS DE ESTADO Y SISTEMA

---

## 6.1 `.terraform/` — Directorio de Estado Local

```
Contenido:
├── providers/          # Binarios de los providers descargados (aws, tls, local, archive)
├── modules/            # Módulos Terraform (si se usaran, no es el caso)
└── terraform.tfstate   # NO está aquí — está en la raíz del proyecto (estado local)
```

**Propósito**: Terraform descarga aquí los binarios de los providers durante `terraform init`. Los providers son los plugins que traducen código HCL a llamadas API de AWS (o TLS, Local, Archive). No se debe versionar (está en `.gitignore`). En producción se migraría a un backend remoto (S3 + DynamoDB para state locking).

---

## 6.2 `terraform.tfstate` — Archivo de Estado

```json
{
  "version": 4,
  "terraform_version": "1.10.5",
  "serial": 11,
  "resources": [
    {
      "type": "aws_vpc",
      "name": "safedoc_vpc",
      "instances": [{
        "attributes": {
          "id": "vpc-0abc123...",
          "cidr_block": "10.0.0.0/16",
          ...
        }
      }]
    }
    // ... ~35 recursos
  ]
}
```

**Propósito**: Archivo JSON que mapea recursos de Terraform a IDs reales de AWS. Es el "puente" entre el código HCL y el estado real de la infraestructura. Cuando ejecutas `terraform plan`, Terraform compara el código HCL con el `tfstate` para determinar qué necesita crear, modificar o destruir. Para equipos, debe migrarse a backend remoto (S3) con state locking (DynamoDB) para evitar conflictos.

---

## 6.3 `terraform.tfstate.backup` — Respaldo del Estado

Copia de seguridad del archivo de estado antes de la última modificación. Si `terraform apply` corrompe el estado, se puede restaurar desde este backup.

---

## 6.4 `terraform.tfvars` — Ya analizado en §1.3

---

# 7. CAPA DE DEPENDENCIAS LAMBDA (`ml_layer/`)

```
ml_layer/
└── python/
    ├── pymysql/           # Librería PyMySQL (conector MySQL puro)
    │   ├── __init__.py
    │   ├── connections.py # Lógica de conexión TCP a MySQL
    │   ├── cursors.py     # Implementaciones de cursores (DictCursor, etc.)
    │   ├── protocol.py    # Implementación del protocolo MySQL wire
    │   ├── charset.py     # Manejo de conjuntos de caracteres
    │   ├── converters.py  # Conversión de tipos Python ↔ MySQL
    │   ├── err.py         # Clases de excepción (MySQLError, etc.)
    │   ├── times.py       # Manejo de fechas/horas
    │   ├── constants/     # Constantes del protocolo MySQL
    │   │   ├── CLIENT.py  # Flags de capacidad del cliente
    │   │   ├── COMMAND.py # Códigos de comando (QUERY, PING, etc.)
    │   │   ├── CR.py      # Códigos de respuesta del servidor
    │   │   ├── ER.py      # Códigos de error del servidor
    │   │   ├── FIELD_TYPE.py # Tipos de campo (INT, VARCHAR, TEXT...)
    │   │   ├── FLAG.py    # Flags de columna (NOT NULL, PRIMARY KEY...)
    │   │   └── SERVER_STATUS.py # Flags de estado del servidor
    │   └── ...
    └── pymysql-1.1.3.dist-info/  # Metadatos del paquete (PEP 376)
        ├── METADATA       # Nombre, versión, autor, dependencias
        ├── RECORD         # Lista de archivos + hashes
        ├── WHEEL          # Formato del paquete
        └── LICENSE        # Licencia MIT de PyMySQL
```

**Propósito**: Esta carpeta contiene PyMySQL y sus dependencias empaquetadas para ser usadas como **Lambda Layer**. Cuando Lambda ejecuta `import pymysql`, busca en `/opt/python/` (si la capa está adjunta) y encuentra los módulos allí. La estructura `python/pymysql/` es obligatoria — Lambda monta la capa en `/opt/` y Python busca en `/opt/python/` por convención.

**Flujo de datos**: Sin esta capa, `process_doc.py` no podría conectarse a MySQL. La capa se construye localmente con `pip install -t ml_layer/python pymysql` y se empaqueta como ZIP en `lambda.tf`.

---

### 7.1 Lección Aprendida — Estructura de Carpetas en Lambda Layers

**Problema encontrado**: Durante el despliegue inicial, la Lambda lanzaba `ModuleNotFoundError: No module named 'pymysql'` a pesar de tener la capa adjunta y el `pip install` ejecutado correctamente. El error se debía a una estructura de carpetas incorrecta dentro del ZIP de la capa.

**Causa raíz**: Lambda monta el contenido de la capa en el directorio `/opt/` del sistema de archivos de la función. Python, al buscar módulos, añade automáticamente `/opt/python/` a su `sys.path`, pero **no** añade `/opt/` directamente. Esto significa que la estructura del ZIP debe respetar **exactamente** la jerarquía esperada:

```
❌ INCORRECTO — ModuleNotFoundError:
ml_layer_payload.zip
├── __init__.py
├── connections.py
├── cursors.py
└── ... (pymysql en la raíz del ZIP)
   → Lambda monta en /opt/ → Python busca en /opt/python/ → NO encuentra nada

✅ CORRECTO — Funciona:
ml_layer_payload.zip
└── python/
    └── pymysql/
        ├── __init__.py
        ├── connections.py
        └── ...
   → Lambda monta en /opt/ → Python busca en /opt/python/ → encuentra pymysql/
```

**Solución aplicada**: Se creó la carpeta `ml_layer/python/` y se ejecutó:

```bash
pip install -t ml_layer/python/ pymysql
```

El flag `-t` (target) de pip instala el paquete en el directorio especificado en lugar del `site-packages` global. Al apuntar a `ml_layer/python/`, pip coloca `pymysql/` y sus metadatos (`pymysql-1.1.3.dist-info/`) dentro de `python/`, respetando la jerarquía que Lambda espera. El comando `data.archive_file.layer_zip` en `lambda.tf` comprime el contenido de `ml_layer/` preservando esta estructura.

**Caso análogo con psycopg2**: Si el proyecto migrara a PostgreSQL (Aurora), la misma regla aplica. `pip install -t ml_layer/python/ psycopg2-binary` colocaría el paquete en la ruta correcta. La diferencia clave es que `psycopg2` tiene dependencias binarias compiladas en C — requiere que el `pip install` se ejecute en un entorno Amazon Linux 2/2023 (el mismo que usa Lambda) para que los binarios sean compatibles. PyMySQL no sufre esta limitación porque está escrito puramente en Python.

**Verificación en tiempo de despliegue**: Para confirmar que la capa está correctamente estructurada, se puede inspeccionar el ZIP:

```bash
unzip -l ml_layer_payload.zip | head -20
# Debe mostrar:
#   python/pymysql/__init__.py
#   python/pymysql/connections.py
#   ...
```

Si la primera línea del listado muestra `pymysql/__init__.py` sin el prefijo `python/`, la capa está mal construida y la Lambda fallará con `ModuleNotFoundError`.

---

# 8. RESUMEN DEL FLUJO DE DATOS COMPLETO

```
┌─────────────────────────────────────────────────────────────────────────┐
│ ETAPA 1: SUBIDA DEL DOCUMENTO                                           │
│                                                                         │
│ Usuario → Navegador → HTTP :80 → Nginx → proxy_pass :8000 → Gunicorn   │
│ → Flask app.py:index() POST                                             │
│ → secure_filename() sanitiza el nombre                                  │
│ → _allowed_file() valida extensión (pdf/png/jpg/jpeg)                   │
│ → s3.upload_fileobj() → streaming directo a S3 (sin disco EC2)         │
│ → Retorna HTML con mensaje flash de éxito                               │
└─────────────────────────────────────────────────────────────────────────┘
                                      │
                                      ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ ETAPA 2: NOTIFICACIÓN ASÍNCRONA S3 → SQS                                │
│                                                                         │
│ S3 recibe PUT → genera evento s3:ObjectCreated:*                        │
│ → aws_s3_bucket_notification → envía mensaje a cola SQS                │
│ → Mensaje SQS: {"Records": [{"s3": {"bucket": {"name": "..."},         │
│     "object": {"key": "informe.pdf"}}}]}                                │
│ → La política de la cola (sqs.tf) autoriza a S3 vía ArnLike             │
└─────────────────────────────────────────────────────────────────────────┘
                                      │
                                      ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ ETAPA 3: PROCESAMIENTO SERVERLESS (LAMBDA)                              │
│                                                                         │
│ Event Source Mapping (lambda.tf) → Lambda recibe mensaje SQS            │
│ → lambda_handler(event, context)                                        │
│ → _get_connection() → pymysql.connect(RDS)                             │
│ → json.loads(body) → extrae bucket, key                                │
│ → textract.detect_document_text(S3Object) → OCR                        │
│ → " ".join(Blocks[BlockType=="LINE"]) → full_text                     │
│ → bedrock.invoke_model(Claude Haiku, full_text[:10000]) → summary     │
│ → cursor.execute(INSERT INTO document_analysis (key, summary))         │
│ → connection.commit() → datos persistidos                              │
│ → return {"statusCode": 200} → mensaje eliminado de SQS                │
└─────────────────────────────────────────────────────────────────────────┘
                                      │
                                      ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ ETAPA 4: VISUALIZACIÓN EN DASHBOARD                                     │
│                                                                         │
│ Usuario → Navegador → /dashboard                                        │
│ → Flask app.py:dashboard()                                              │
│ → _get_connection() → conn.commit() (refresca snapshot)                │
│ → cursor.execute(SELECT ... ORDER BY created_at DESC LIMIT 50)         │
│ → Para cada doc: doc["file_url"] = _presigned_url(file_name)           │
│ → render_template("dashboard.html", documents=documents)               │
│ → Jinja2 itera {% for doc in documents %} y renderiza tabla            │
│ → Enlaces clicables abren PDF original vía presigned URL               │
└─────────────────────────────────────────────────────────────────────────┘
                                      │
                                      ▼ (ruta alternativa, acceso externo)
┌─────────────────────────────────────────────────────────────────────────┐
│ ETAPA 5: API SERVERLESS PARA APLICACIONES EXTERNAS                       │
│                                                                         │
│ App Externa → GET https://{api-id}.execute-api.{region}.amazonaws.com   │
│                    /prod/resultados                                      │
│ → API Gateway recibe petición HTTP GET                                  │
│ → Busca recurso /resultados → método GET → integración AWS_PROXY        │
│ → Invoca Lambda api_handler (POST al plano de control de Lambda)        │
│ → lambda_handler(event, context)                                        │
│ → _get_connection() → pymysql.connect(RDS)                             │
│ → cursor.execute(SELECT * FROM document_analysis ORDER BY created_at)  │
│ → cursor.fetchall() → lista de dicts con id, file_name, summary, etc.  │
│ → json.dumps({"count": N, "results": rows})                            │
│ → return {"statusCode": 200, "headers": {...}, "body": "..."}          │
│ → API Gateway mapea la respuesta a HTTP 200 con body JSON               │
│ → Cliente recibe JSON estructurado con los resultados                   │
└─────────────────────────────────────────────────────────────────────────┘
```

Este diagrama muestra los **dos caminos independientes** para consultar los resultados:

- **Camino 1 (Usuario final)**: Dashboard web en Flask/EC2 → visualización HTML con enlaces a documentos vía presigned URLs. Ideal para médicos y personal clínico.
- **Camino 2 (Aplicaciones externas)**: API REST vía API Gateway + Lambda → respuesta JSON estructurada. Ideal para integración con EHR (Electronic Health Records), apps móviles, o sistemas de terceros.

Ambos caminos leen de la misma tabla `document_analysis` en RDS, garantizando consistencia de datos. La separación permite escalar cada capa independientemente según la demanda.

---

## Conexiones entre Archivos (Matriz de Dependencias)

| Componente | Lee de / Depende de | Produce / Escribe a |
|---|---|---|
| `variables.tf` | `terraform.tfvars` (valores concretos) | Todos los `.tf` que usan `var.*` |
| `vpc.tf` | — | VPC, subnets (usadas por security.tf, compute.tf, database.tf, lambda.tf, api_gateway.tf, vpc_endpoints.tf) |
| `security.tf` | `vpc.tf` (vpc_id) | 4 SGs: web_sg, lambda_sg, api_handler_sg, endpoints_sg, db_sg (usados por compute.tf, database.tf, lambda.tf, vpc_endpoints.tf) |
| `vpc_endpoints.tf` | `vpc.tf`, `security.tf`, `iam.tf` (region) | Endpoints usados por Lambda para Textract/Bedrock/S3 |
| `compute.tf` | `vpc.tf`, `security.tf`, `keys.tf`, `iam.tf`, `database.tf` (endpoint), `user_data.sh` (templatefile) | Instancia EC2 con Flask |
| `database.tf` | `vpc.tf`, `security.tf` (db_sg con 3 reglas ingress) | RDS MySQL (usada por app.py, process_doc.py y api_handler.py) |
| `lambda.tf` | `vpc.tf`, `security.tf`, `iam.tf`, `database.tf` (endpoint), `lambda_code/`, `ml_layer/` | 2 funciones Lambda: SafeDoc_Processor (SQS) y SafeDoc_APIHandler (API Gateway) |
| `api_gateway.tf` | `lambda.tf` (api_handler ARN e invoke_arn), `iam.tf` (Lambda permission) | REST API + stage prod + endpoint /resultados GET |
| `s3.tf` | — | Bucket S3 (usado por EC2 y Lambda procesadora), notificación a SQS |
| `sqs.tf` | `s3.tf` (politica condicionada) | Cola SQS (activada por S3, leída por Lambda procesadora) |
| `iam.tf` | `s3.tf`, `sqs.tf`, `lambda.tf` (ambas funciones) | Roles y políticas para EC2 y Lambda (logs para ambas) |
| `bundle.tf` | `s3.tf`, `app/`, `schema.sql` | ZIP en S3 (descargado por user_data.sh) |
| `app/app.py` | `s3.tf` (bucket), `database.tf` (RDS), `schema.sql` (tabla) | Páginas web HTML (vía templates) |
| `process_doc.py` | `s3.tf`, `database.tf`, `vpc_endpoints.tf` | Registros INSERT en RDS |
| `api_handler.py` | `database.tf` (RDS), `api_gateway.tf` (invocación) | Respuestas JSON con resultados SELECT de RDS |
| `user_data.sh` | `compute.tf` (variables), `bundle.tf` (ZIP), `schema.sql` | EC2 configurada + BD inicializada |
| `schema.sql` | `database.tf` (RDS) | Tabla `document_analysis` |
| `outputs.tf` | `compute.tf`, `sqs.tf`, `database.tf`, `api_gateway.tf` | IP EC2, URL SQS, endpoint RDS, URL API |

---

# 9. BITÁCORA DE RESOLUCIÓN DE PROBLEMAS

Esta sección documenta los desafíos técnicos encontrados durante el despliegue real de SafeDoc Lite y las decisiones tomadas para resolverlos. Cada entrada sigue el formato **Problema → Causa → Solución → Prevención Futura**, constituyendo un registro de ingeniería auditable para el cliente o un tribunal de arquitectura.

---

## 9.1 Conectividad RDS — Error "Unknown Host" por Puerto en el Endpoint

**Síntoma**: Al intentar conectar DBeaver (cliente SQL de escritorio) a la instancia RDS recién creada, se recibía el error `Unknown database host 'safedoc-db.xxxxx.eu-west-1.rds.amazonaws.com:3306'`. El mismo error ocurría al usar el valor de `rds_endpoint` del output de Terraform en el cliente MySQL CLI.

**Causa raíz**: El output `rds_endpoint` de Terraform (`aws_db_instance.safedoc_db.endpoint`) devuelve el endpoint en formato `hostname:puerto` (ej: `safedoc-db.xxxxx.eu-west-1.rds.amazonaws.com:3306`). Al copiar este valor completo en el campo "Host" de DBeaver, el cliente intentaba resolver `hostname:3306` como un nombre DNS único, incluyendo el puerto como parte del hostname. Ningún servidor DNS puede resolver ese nombre porque `:3306` no es parte del FQDN — es una anotación de puerto para consumo humano.

**Solución aplicada**:
- En **DBeaver**: Separar manualmente el hostname del puerto. El campo "Host" debe contener solo `safedoc-db.xxxxx.eu-west-1.rds.amazonaws.com` y el campo "Port" debe ser `3306`.
- En **Terraform**: Para las variables de entorno de las Lambdas (`lambda.tf`) y la EC2 (`compute.tf`), se usa `aws_db_instance.safedoc_db.address` en lugar de `.endpoint`. El atributo `.address` devuelve solo el hostname sin puerto:

```hcl
# ❌ INCORRECTO — Incluye :3306 en el string
DB_HOST = aws_db_instance.safedoc_db.endpoint
# Resultado: "safedoc-db.xxxxx.eu-west-1.rds.amazonaws.com:3306"

# ✅ CORRECTO — Solo el hostname, limpio
DB_HOST = aws_db_instance.safedoc_db.address
# Resultado: "safedoc-db.xxxxx.eu-west-1.rds.amazonaws.com"
```

- En **user_data.sh**: Misma corrección — el template de Terraform inyecta `${db_endpoint}` que a su vez recibe `aws_db_instance.safedoc_db.address`. La conexión MySQL desde pymysql no necesita puerto explícito porque usa el puerto por defecto (3306), pero si se requiriera un puerto no estándar, se pasaría como variable separada `DB_PORT`.

**Prevención futura**: Documentar en el `outputs.tf` que `.endpoint` es informativo (para humanos) y `.address` es operativo (para código). Añadir un output separado para el puerto si se usa uno no estándar:

```hcl
output "rds_endpoint" {
  description = "Endpoint completo de RDS (hostname:puerto) — uso informativo, NO usar en conexiones de código"
  value       = aws_db_instance.safedoc_db.endpoint
}

output "rds_host" {
  description = "Hostname de RDS sin puerto — usar en DB_HOST de aplicaciones"
  value       = aws_db_instance.safedoc_db.address
}
```

---

## 9.2 Permisos IAM — Principio de Mínimo Privilegio en CloudWatch Logs

**Síntoma**: Tras añadir la segunda función Lambda (`SafeDoc_APIHandler`), sus logs no aparecían en CloudWatch. La Lambda se ejecutaba correctamente (devuelve 200 a API Gateway), pero las llamadas a `print()` no generaban entradas de log. La Lambda procesadora original (`SafeDoc_Processor`) sí logueaba correctamente.

**Causa raíz**: La política IAM `SafeDoc-Lambda-AI-Logic-Policy` (definida en `iam.tf`) tenía un permiso de CloudWatch Logs acotado **explícitamente** a un solo ARN de grupo de logs:

```json
{
  "Effect": "Allow",
  "Action": ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"],
  "Resource": "arn:aws:logs:eu-west-1:123456789:log-group:/aws/lambda/SafeDoc_Processor:*"
}
```

Este ARN solo cubría el grupo de logs de `SafeDoc_Processor`. Cuando `SafeDoc_APIHandler` intentaba escribir en su propio grupo (`/aws/lambda/SafeDoc_APIHandler`), la llamada a la API de CloudWatch Logs era rechazada por IAM con un error silencioso (`AccessDeniedException`). Lambda no propaga este error al código Python — simplemente descarta el log.

**Solución aplicada — Lista explícita de ARNs**: En lugar de usar un wildcard `*` (que violaría el principio de mínimo privilegio), se lista explícitamente el ARN de cada función Lambda en la política:

```json
"Resource": [
  "arn:aws:logs:eu-west-1:123456789:log-group:/aws/lambda/SafeDoc_Processor:*",
  "arn:aws:logs:eu-west-1:123456789:log-group:/aws/lambda/SafeDoc_APIHandler:*"
]
```

**Justificación ante un tribunal de arquitectura**: Esta decisión sigue el principio de **least privilege** del AWS Well-Architected Framework (pilar de seguridad SEC-2: "Implement least privilege access"). Un wildcard `*` habría sido más sencillo pero habría concedido a ambas Lambdas permiso para escribir en los logs de **cualquier** función Lambda de la cuenta — un vector de riesgo innecesario. La lista explícita de ARNs:
- Limita el alcance a exactamente 2 grupos de logs.
- Es mantenible: añadir una tercera Lambda requiere añadir una línea a la política.
- Es auditable: un revisor puede ver exactamente qué funciones tienen permisos de logueo.
- No introduce dependencia circular: `function_name` está hardcodeado en cada recurso `aws_lambda_function`, por lo que Terraform conoce el valor durante la fase de plan sin necesidad de crear el recurso primero.

**Lección operativa**: Cada vez que se añade un nuevo recurso serverless a un proyecto, se debe auditar la política IAM asociada para verificar que cubre explícitamente el ARN del nuevo recurso. Esta auditoría debe ser parte del checklist de despliegue, no una ocurrencia tardía.

---

# 10. ANÁLISIS DE COSTES Y DECISIONES DE RED (Arquitectura Three-Tier)

SafeDoc Lite fue diseñado bajo la restricción presupuestaria de un proyecto demo/académico (~$0.03 por ejecución de demo completa), pero sus decisiones de red fueron deliberadamente orientadas a producción para demostrar que una arquitectura correcta no tiene por qué ser cara. Esta sección justifica cada decisión de red desde la perspectiva de coste total de propiedad (TCO).

---

## 10.1 Arquitectura Three-Tier con VPC Endpoints — Aislamiento sin NAT Gateway

**Decisión**: Desplegar RDS y ambas funciones Lambda (`SafeDoc_Processor` y `SafeDoc_APIHandler`) en subredes **privadas** sin NAT Gateway, utilizando exclusivamente VPC Endpoints para toda conectividad a servicios AWS.

**Arquitectura de red resultante**:

```
                   ┌──────────────────────────────────────────┐
                   │            VPC 10.0.0.0/16               │
                   │                                          │
                   │  ┌─ Public Subnets (10.0.1.0/24, .2.0)  │
                   │  │  EC2 (Web) ← IGW → Usuario HTTP       │
                   │  │                                        │
                   │  ┌─ Private Subnets (10.0.3.0/24, .4.0)  │
                   │  │  RDS MySQL + Lambda Processor          │
                   │  │  + Lambda API Handler                  │
                   │  │       │                                │
                   │  │       ├─→ VPC Endpoint (Textract)      │
                   │  │       ├─→ VPC Endpoint (Bedrock)       │
                   │  │       ├─→ VPC Endpoint (CloudWatch)    │
                   │  │       └─→ Gateway Endpoint (S3)        │
                   │  └──────────────────────────────────────  │
                   └──────────────────────────────────────────┘
```

**Análisis de costes comparativo**:

| Componente | Coste mensual | Coste anual |
|---|---|---|
| NAT Gateway (1 AZ) | $32.85/mes | $394.20 |
| NAT Gateway (2 AZs, HA) | $65.70/mes | $788.40 |
| 3 VPC Interface Endpoints (Textract + Bedrock + CloudWatch) | ~$21.60/mes | ~$259.20 |
| **Ahorro vs NAT Gateway (1 AZ)** | **$11.25/mes** | **$135.00/año** |
| **Ahorro vs NAT Gateway (2 AZs)** | **$44.10/mes** | **$529.20/año** |

**El VPC Endpoint de CloudWatch Logs como habilitador**: Sin este endpoint, una Lambda en subred privada no puede enviar logs a CloudWatch (el servicio de logs requiere conectividad IP). Las opciones eran:

1. **NAT Gateway**: ~$32.85/mes. Coste fijo 24/7, tráfico de logs expuesto a internet (aunque cifrado).
2. **Subredes públicas con IGW**: Coste $0 en infraestructura, pero las Lambdas quedan en subredes con ruta a internet — rompe el modelo de segmentación three-tier.
3. **VPC Interface Endpoint para CloudWatch Logs**: ~$7.20/mes por AZ. Las ENIs se crean en subredes privadas, el tráfico viaja por la red troncal de AWS, nunca sale a internet. Es la opción que permite el aislamiento completo manteniendo observabilidad.

**Lo que se gana con esta arquitectura**:
- **Aislamiento real de datos médicos**: RDS sin IP pública, Lambdas sin ruta a internet, todo el tráfico a servicios AWS encapsulado en VPC Endpoints.
- **Cumplimiento normativo**: La arquitectura satisface los requisitos de segmentación de red de HIPAA, GDPR y SOC 2 sin sobrecoste.
- **Simplicidad operativa**: Sin NAT Gateway que mantener, monitorizar o escalar. Los VPC Endpoints son componentes gestionados por AWS.

---

## 10.2 VPC Gateway Endpoint para S3 — Tráfico Gratuito y Seguro

**Decisión**: Usar un **Gateway Endpoint** para S3 en lugar de permitir que la EC2 y las Lambdas accedan a S3 a través de internet.

**Análisis de costes**:

| Método de acceso a S3 | Coste del endpoint | Coste de transferencia |
|---|---|---|
| VPC Gateway Endpoint | **$0.00/hora** | **$0.00/GB** (tráfico interno de AWS) |
| VPC Interface Endpoint | $7.20/mes por AZ ($14.40 con 2 AZs) | $0.01/GB procesado |
| Internet (vía IGW) | $0.00 | $0.00 hacia S3 en misma región, pero tráfico expuesto a internet |
| NAT Gateway + S3 | $32.85/mes (NAT) | $0.045/GB procesado |

El Gateway Endpoint es la opción óptima porque:
- **Coste cero**: No tiene tarifa por hora ni por GB. AWS lo ofrece como servicio gratuito.
- **Seguridad integrada**: El tráfico nunca sale a internet — viaja por la red interna de AWS.
- **Simplicidad**: Se configura con una ruta en la route table (una línea de Terraform) en lugar de crear ENIs en cada subnet.

**Alcance en SafeDoc**:
- La EC2 usa el Gateway Endpoint para `s3.upload_fileobj()` (subida de documentos) y `s3.generate_presigned_url()` (URLs de descarga).
- La Lambda procesadora lo usa indirectamente cuando pasa `S3Object={"Bucket": ..., "Name": ...}` a Textract (Textract lee el documento de S3 internamente a través de la red de AWS).
- La notificación `s3:ObjectCreated:* → SQS` no depende del endpoint — es una llamada interna del servicio S3 a SQS.
- La EC2 también se beneficia del Gateway Endpoint: el tráfico EC2→S3 no sale a internet, permanece en la red interna de AWS.

---

## 10.3 Costes Totales Estimados del Proyecto (Demo de 20 minutos)

| Recurso | Coste por demo | Notas |
|---|---|---|
| EC2 t2.micro | ~$0.002 | 20 min de las 750h gratuitas/mes (si no se ha agotado capa gratuita) |
| RDS db.t3.micro | ~$0.003 | 20 min de uptime |
| Lambda (2 funciones) | ~$0.000 | 1-2 invocaciones por demo, ampliamente dentro del millón gratuito/mes |
| API Gateway | ~$0.000 | 1-2 peticiones, ampliamente dentro del millón gratuito/mes |
| Textract | ~$0.0015 | Por página procesada |
| Bedrock (Claude Haiku) | ~$0.0003 | ~500 tokens de salida por resumen |
| S3 | ~$0.000 | Almacenamiento negligible para 1-2 documentos |
| SQS | ~$0.000 | 1-2 mensajes, primer millón gratuito |
| **TOTAL por demo** | **~$0.007** | Menos de 1 céntimo de dólar |

**Nota sobre la capa gratuita**: Todos los servicios utilizados tienen capa gratuita que cubre ampliamente el uso de demo. El coste real solo se materializaría si se exceden los límites (750h EC2/mes, 20GB RDS, 1M invocaciones Lambda, 1M peticiones API Gateway).

---

# 11. ESCALABILIDAD FUTURA

SafeDoc Lite fue diseñado como proyecto demo, pero su arquitectura contiene las semillas para escalar a un sistema de procesamiento de documentos médicos de nivel producción. Esta sección describe las tres mejoras arquitectónicas de mayor impacto que se implementarían en la siguiente fase.

---

## 11.1 RDS Proxy — Gestión de Conexiones para Alta Concurrencia

**Problema actual**: Cada función Lambda que consulta RDS (`SafeDoc_Processor` y `SafeDoc_APIHandler`) abre y mantiene su propia conexión MySQL mediante el patrón de conexión persistente (`_connection` global). Esto funciona para tráfico bajo (< 10 invocaciones concurrentes), pero presenta problemas a escala:

- **Límite de conexiones de RDS**: Una instancia `db.t3.micro` soporta ~60 conexiones simultáneas. Si 100 usuarios llaman a la API simultáneamente, 40 recibirán error.
- **Cold starts con conexión**: Cada nueva instancia de Lambda (cold start) abre una conexión TCP + autenticación MySQL (100-300ms). A 1000 invocaciones concurrentes, RDS se satura con handshakes.
- **Timeout de conexiones**: Las conexiones persistentes en Lambdas warm se cierran tras 5-10 minutos de inactividad, forzando reconexiones.

**Solución propuesta — Amazon RDS Proxy**:

```
ANTES (sin RDS Proxy):               DESPUÉS (con RDS Proxy):
Lambda 1 ──┐                          Lambda 1 ──┐
Lambda 2 ──┼──→ RDS (60 conexiones)  Lambda 2 ──┼──→ RDS Proxy ──→ RDS
Lambda 3 ──┤                          Lambda 3 ──┤    (pool 10)    (10 conexiones)
Lambda N ──┘                          Lambda N ──┘
```

RDS Proxy actúa como un **pool de conexiones gestionado**:
- Mantiene un número fijo de conexiones a RDS (ej: 10) y las multiplexa entre cientos de Lambdas.
- Recicla conexiones caídas automáticamente, reduciendo el tiempo de failover de minutos a segundos.
- Soporta autenticación IAM (las Lambdas se autentican con su rol en lugar de credenciales de BD).
- Coste: ~$7.20/mes por instancia proxy (más barato que escalar RDS verticalmente).

**Cambios en Terraform**:
```hcl
resource "aws_db_proxy" "safedoc_proxy" {
  name                   = "safedoc-proxy"
  engine_family          = "MYSQL"
  role_arn               = aws_iam_role.rds_proxy_role.arn
  vpc_subnet_ids         = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  vpc_security_group_ids = [aws_security_group.rds_proxy_sg.id]

  auth {
    auth_scheme = "SECRETS"  # Usa Secrets Manager para credenciales
    secret_arn  = aws_secretsmanager_secret.db_creds.arn
  }
}
```

---

## 11.2 Amazon Cognito — Autenticación de la API para Datos Médicos

**Problema actual**: El endpoint `GET /resultados` de API Gateway no tiene autenticación (`authorization = "NONE"`). Cualquier persona con la URL puede consultar el historial completo de análisis médicos, lo que es inaceptable en un entorno clínico real.

**Solución propuesta — Cognito User Pools + API Gateway Authorizer**:

```
Flujo de autenticación:
1. App médica → POST /oauth2/token (client_id + client_secret) → Cognito
2. Cognito → JWT (access_token)
3. App médica → GET /prod/resultados (Header: Authorization: Bearer <JWT>)
4. API Gateway → Cognito Authorizer valida JWT → Lambda (solo si token válido)
5. Lambda → SELECT (sin cambios en el código Python)
```

**Cambios en api_gateway.tf**:
```hcl
# Cognito User Pool para médicos registrados
resource "aws_cognito_user_pool" "safedoc_pool" {
  name = "safedoc-medical-users"

  password_policy {
    minimum_length    = 12          # Contraseñas fuertes para datos médicos
    require_lowercase = true
    require_numbers   = true
    require_symbols   = true
  }
}

# Authorizer en API Gateway
resource "aws_api_gateway_authorizer" "cognito" {
  name          = "SafeDoc-Cognito-Authorizer"
  rest_api_id   = aws_api_gateway_rest_api.safedoc_api.id
  type          = "COGNITO_USER_POOLS"
  provider_arns = [aws_cognito_user_pool.safedoc_pool.arn]
}

# Método GET ahora requiere autenticación
resource "aws_api_gateway_method" "get_resultados" {
  # ... (resto igual)
  authorization = "COGNITO_USER_POOLS"
  authorizer_id = aws_api_gateway_authorizer.cognito.id
}
```

**Impacto en cliente**: Las aplicaciones externas deben implementar el flujo OAuth 2.0 Client Credentials (machine-to-machine). Esto es estándar en la industria y compatible con cualquier EHR moderno.

---

## 11.3 Amazon CloudFront — Distribución Global de Contenido

**Problema actual**: La EC2 sirve el contenido web directamente desde `eu-west-1` (Irlanda) y los documentos en S3 están en la misma región. Un médico en Singapur o São Paulo experimentaría latencia de 200-300ms solo en el viaje de red.

**Solución propuesta — CloudFront CDN ante S3 y API Gateway**:

```
                ┌─────────────┐
   Usuario ───→ │ CloudFront  │ ───→ S3 (documentos vía OAC)
   (global)     │ (edge POP)  │ ───→ API Gateway (resultados vía GET)
                └─────────────┘
```

**Beneficios**:
- **Latencia reducida**: CloudFront cachea contenido en 400+ puntos de presencia globales. Un médico en Tokio obtiene el Dashboard en <50ms en lugar de 250ms.
- **Seguridad reforzada**: Los documentos de S3 se sirven vía **Origin Access Control (OAC)** — el bucket permanece completamente privado (sin políticas públicas) y solo CloudFront puede leerlo.
- **Caché de resultados API**: El endpoint `/resultados` puede cachearse por 60 segundos en CloudFront, reduciendo invocaciones de Lambda y consultas a RDS para tráfico repetido.
- **WAF integrado**: Se puede asociar AWS WAF al CloudFront para bloquear ataques comunes (SQL injection, XSS, rate limiting).

**Cambios en Terraform**:
```hcl
resource "aws_cloudfront_distribution" "safedoc_cdn" {
  # Origen 1: S3 para documentos
  origin {
    domain_name = aws_s3_bucket.safedoc_storage.bucket_regional_domain_name
    origin_id   = "S3Origin"
    # OAC para acceso privado (sin bucket policies públicas)
  }

  # Origen 2: API Gateway para /resultados
  origin {
    domain_name = aws_api_gateway_stage.prod.invoke_url
    origin_id   = "APIGOrigin"
  }

  # Cache behavior para API
  ordered_cache_behavior {
    path_pattern     = "/prod/resultados"
    allowed_methods  = ["GET", "HEAD"]
    cached_methods   = ["GET", "HEAD"]
    default_ttl      = 60  # Cache de 60 segundos
  }

  enabled = true
}
```

**Coste adicional**: CloudFront tiene una capa gratuita de 1TB de transferencia/mes durante el primer año. Para un proyecto médico regional, el coste incremental sería mínimo (<$5/mes para tráfico moderado).

---

**Fin del análisis.** Este documento cubre el 100% de los archivos del proyecto SafeDoc Lite — 16 archivos Terraform, 3 scripts Python, 4 archivos de configuración, y 7 archivos de infraestructura/documentación — con comentarios línea por línea, trazabilidad completa del flujo de datos a través de ambos caminos arquitectónicos (Flask/EC2 y API Gateway/Lambda), bitácora de problemas resueltos, análisis de costes y hoja de ruta de escalabilidad.
