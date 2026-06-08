# Guía Estratégica de Demo — SafeDoc Lite

**Fecha objetivo:** 17 de junio | **Rol:** Senior Solutions Architect
**Arquitectura:** Híbrida EC2 + Serverless para procesamiento de documentos médicos con IA

---

## 1. GUIÓN DE LA DEMO (Paso a Paso)

### 1.1 Preparación previa (no mostrar)

```bash
# Abrir 6 pestañas del navegador antes de empezar:
# P1 → Consola S3: bucket safedoc-storage-proyecto-final
# P2 → Consola SQS: cola safedoc-document-queue
# P3 → CloudWatch Logs: /aws/lambda/SafeDoc_Processor
# P4 → Consola RDS: Connectivity & security (mostrar publicly_accessible = false)
# P5 → Dashboard Flask: http://<EC2_PUBLIC_IP>/dashboard
# P6 → API Gateway: https://<api-id>.execute-api.eu-west-1.amazonaws.com/prod/resultados
```

Ejecutar en EC2 vía SSH antes de la demo para tener el log fresco:

```bash
sudo journalctl -u safedoc -f &
```

### 1.2 Acto I — Subida de documento (Flujo Asíncrono)

| Paso | Acción | Pantalla | Lo que dices |
|------|--------|----------|-------------|
| 1 | Abrir `http://<IP>/` | Pestaña index | "El usuario sube un informe médico desde el portal Flask alojado en EC2" |
| 2 | Seleccionar `informe_prueba.pdf` y pulsar "Subir Informe" | Index → flash success | "La app valida extensión (PDF/PNG/JPG), sanitiza el nombre con `secure_filename` y hace `s3.upload_fileobj` al bucket" |
| 3 | Cambiar a **S3** | Mostrar objeto creado en `safedoc-storage-proyecto-final` | "El documento llega a S3 con cifrado SSE-AES256, versionado activo y bloqueo público total" |
| 4 | Cambiar a **SQS** | Mostrar mensaje en `safedoc-document-queue` | "S3 notifica automáticamente a SQS vía `s3:ObjectCreated:*`. La cola tiene visibility timeout de 181s — sincronizado con los 180s de timeout de Lambda" |
| 5 | Cambiar a **CloudWatch** | Mostrar logs de `SafeDoc_Processor` en tiempo real | "Lambda recibe el mensaje vía event source mapping. Tres pasos: Textract OCR, Bedrock Claude resume, INSERT en RDS. Los logs llegan desde una subred PRIVADA gracias al VPC Interface Endpoint de CloudWatch Logs — sin NAT Gateway, sin IGW" |
| 6 | Cambiar a **RDS (consola)** | Connectivity & security > Public accessibility = **No** | "La base de datos NO tiene IP pública. `publicly_accessible = false`. Solo accesible desde recursos dentro de la VPC que compartan los Security Groups internos. Esto es requisito mínimo para datos médicos" |
| 7 | Volver al **Dashboard** | Refrescar página, mostrar nueva fila con resumen IA | "El dashboard consulta RDS con `SELECT...ORDER BY created_at DESC LIMIT 50` y genera URL prefirmada S3 para descargar el original" |

### 1.3 Acto II — API Serverless (Flujo Síncrono)

| Paso | Acción | Pantalla | Lo que dices |
|------|--------|----------|-------------|
| 7 | Abrir URL de API Gateway en navegador/curl | Pestaña API | "Una app externa consulta `GET /prod/resultados`. API Gateway Regional invoca `SafeDoc_APIHandler` vía AWS_PROXY. La Lambda está en subred privada — se conecta a RDS vía ENI interna y envía logs a CloudWatch a través del VPC Interface Endpoint, sin exposición a internet" |
| 8 | Mostrar JSON de respuesta | `{"count": N, "results": [...]}` con todos los documentos | "La Lambda API Handler ejecuta `SELECT * FROM document_analysis ORDER BY created_at DESC` y devuelve JSON con CORS abierto" |

### 1.4 Acto III — Arquitectura bajo el capó (PowerPoint/VSCode)

- Mostrar `vpc.tf`: VPC 10.0.0.0/16, arquitectura three-tier con 2 subredes públicas (EC2) y 2 subredes privadas (RDS + Lambdas)
- Mostrar `database.tf`: `publicly_accessible = false` y `storage_encrypted = true` — la RDS no tiene IP pública. Validar en consola AWS: Connectivity & security > Public accessibility = No
- Mostrar `security.tf`: 5 Security Groups con `security_groups = [lambda_sg.id]` como source en lugar de CIDRs. Ningún SG de BD acepta `0.0.0.0/0`
- Mostrar `vpc_endpoints.tf`: 4 VPC Endpoints (S3 Gateway gratuito + Textract/Bedrock/CloudWatch Logs Interface). El endpoint de CloudWatch Logs es el habilitador de la arquitectura privada sin NAT Gateway
- Mostrar `iam.tf`: Política Lambda con permisos granulares sobre ARNs específicos (`textract:DetectDocumentText`, `bedrock:InvokeModel` sobre `anthropic.claude-*`)
- Mostrar `sqs.tf`: Política SQS con condición `ArnLike` sobre `aws:SourceArn`

---

## 2. JUSTIFICACIÓN DE ARQUITECTURA (El "Por qué")

### 2.1 Desacoplamiento con SQS

La EC2 **nunca invoca Lambda directamente**. El flujo es:

```
EC2 → S3 (PutObject) → S3 Notification → SQS → Lambda (Event Source Mapping)
```

Esto da tres ventajas:
- **Resiliencia**: Si Lambda falla, el mensaje permanece en cola 86400s (`message_retention_seconds = 86400`). SQS reintenta automáticamente.
- **Control de concurrencia**: `batch_size = 1` evita saturar Textract/Bedrock con cuotas de API. El `visibility_timeout_seconds = 181` está calibrado contra el timeout de Lambda (180s) para evitar doble procesamiento.
- **Política SQS condicionada**: Solo S3 del bucket específico puede escribir (`ArnLike` sobre `aws:SourceArn`), no cualquier principal.

### 2.2 Seguridad con VPC Endpoints — Tráfico 100% interno sin exposición a internet

Textract, Bedrock y CloudWatch Logs **nunca se invocan sobre internet público**. Los tres Interface Endpoints residen en subredes privadas con ENIs que solo tienen IP privada:

```hcl
# vpc_endpoints.tf — Textract Interface Endpoint
resource "aws_vpc_endpoint" "textract" {
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [private_subnet_a, private_subnet_b]  # Subredes privadas
  security_group_ids  = [endpoints_sg.id]  # Solo HTTPS desde lambda_sg
  private_dns_enabled = true
}

# vpc_endpoints.tf — CloudWatch Logs Interface Endpoint (HABILITADOR CLAVE)
resource "aws_vpc_endpoint" "logs" {
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [private_subnet_a, private_subnet_b]
  security_group_ids  = [endpoints_sg.id]
  private_dns_enabled = true
  # Este endpoint permite que las Lambdas en subredes privadas
  # envíen logs a CloudWatch sin NAT Gateway ni IGW.
  # El tráfico viaja por la red troncal de AWS.
}
```

El SG `endpoints_sg` solo acepta tráfico entrante en 443 desde `lambda_sg`. Las Lambdas no pueden recibir tráfico entrante (sin reglas ingress en sus SGs). Esto crea un **perímetro de seguridad Defense in Depth**:

```
Lambda (sin ingress) → endpoints_sg:443 (solo desde lambda_sg) → VPC Endpoint → Servicio AWS
```

S3 se accede vía **Gateway Endpoint** (gratuito), sin ENIs ni coste por hora:

```hcl
# vpc_endpoints.tf — S3 Gateway Endpoint (COSTE $0)
resource "aws_vpc_endpoint" "s3" {
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [public_rt.id]
}
```

### 2.3 Arquitectura Three-Tier sin NAT Gateway — Aislamiento real con ahorro de costes

Las Lambdas y RDS están desplegadas en **subredes privadas** (`private_subnet_a` y `private_subnet_b`), no en públicas:

```hcl
# lambda.tf — Ambas Lambdas en subredes privadas
vpc_config {
  subnet_ids = [private_subnet_a.id, private_subnet_b.id]
}
# database.tf — RDS en subredes privadas, sin IP pública
db_subnet_group_name = aws_db_subnet_group.safedoc_db_subnet_group.name  # apunta a private_subnets
publicly_accessible = false
```

Esto elimina la necesidad de NAT Gateway (~$32/mes por AZ). El VPC Interface Endpoint de CloudWatch Logs (~$7.20/mes por AZ) habilita la observabilidad sin romper el aislamiento: las Lambdas envían logs a través de ENIs con IP privada, el tráfico nunca sale a internet.

**Coste mensual estimado (eu-west-1):**
- EC2 t2.micro: ~$8.50
- RDS db.t3.micro (single-AZ, cifrada, sin IP pública): ~$12.50
- Lambda (esporádica): ~$0
- S3 (<1GB): ~$0.02
- SQS (<1M req): ~$0
- 3 Interface Endpoints (Textract + Bedrock + CloudWatch Logs): ~$21.60
- **TOTAL: ~$42.60/mes**

**Ahorro vs arquitectura con NAT Gateway:** ~$44/mes (2 AZs) manteniendo el **aislamiento completo de red** para datos médicos.

---

## 3. DEFENSA ANTE EL JURADO (Preguntas Trampa)

### P1: "¿Cómo garantizas la confidencialidad de datos médicos?"

**Respuesta:** La arquitectura implementa **defense in depth** con tres capas de protección para los datos médicos:

1. **Aislamiento de red (Capa 1)**: La RDS tiene `publicly_accessible = false` y reside en subredes privadas. No tiene IP pública — es inalcanzable desde internet incluso con credenciales válidas. Las Lambdas también están en subredes privadas, sin ruta a internet (sin NAT Gateway, sin IGW).

2. **Security Groups (Capa 2)**: El SG `db_sg` solo acepta tráfico MySQL (3306) desde tres orígenes internos: `web_sg`, `lambda_sg` y `api_handler_sg`. Ningún CIDR `0.0.0.0/0` aparece en las reglas de ingreso de `db_sg`. La EC2 es el único recurso con IP pública, y su SG solo expone puerto 80 (HTTP) y 22 (SSH para mantenimiento):

```hcl
# security.tf — Solo orígenes internos
ingress {
  from_port       = 3306
  to_port         = 3306
  protocol        = "tcp"
  security_groups = [web_sg.id]          # Solo EC2
}
ingress {
  from_port       = 3306
  ...             = [lambda_sg.id]       # Solo Lambda procesadora
}
ingress {
  from_port       = 3306
  ...             = [api_handler_sg.id]  # Solo API Handler
}
```

3. **Cifrado (Capa 3)**: 
   - RDS: `storage_encrypted = true` (cifrado en reposo con KMS)
   - S3: SSE-AES256 + 4 bloqueos de acceso público activos (`block_public_acls`, `block_public_policy`, `ignore_public_acls`, `restrict_public_buckets`)
   - Tráfico en tránsito: todo el tráfico Lambda→servicios AWS viaja por VPC Endpoints (HTTPS/TLS) a través de la red troncal de AWS, sin exposición a internet
   - Las conexiones a RDS desde Lambdas y EC2 se realizan dentro de la VPC mediante ENIs privadas

Para producción, añadiría Secrets Manager para rotación de credenciales y SSL/TLS en la conexión PyMySQL (`ssl={"ca": "rds-ca-2019-root.pem"}`).

### P2: "Si la Lambda tarda 180s con Textract + Bedrock, ¿no se bloquea la cola SQS?"

**Respuesta:** No, porque `visibility_timeout_seconds = 181` es **1s mayor** que el timeout de Lambda (`timeout = 180`). Si Lambda termina en 180s, elimina el mensaje vía `sqs:DeleteMessage` antes de que expire la visibilidad. Si crashea, el mensaje reaparece en la cola tras 181s para reintento. Además, `batch_size = 1` procesa un documento a la vez, lo que evita que un mensaje lento bloquee a otros.

### P3: "¿Cómo escala esto a 10.000 documentos diarios con RDS db.t3.micro?"

**Respuesta:** db.t3.micro tiene 1 vCPU y 1 GB RAM — no escala horizontalmente en esta demo. Para producción propondría tres mejoras incrementales:

1. **Inmediato**: Añadir RDS Proxy (`aws_db_proxy`) para gestionar el connection pooling. Las Lambdas actuales usan conexiones persistentes reutilizadas vía `_connection = None` y `ping(reconnect=True)`, pero en frío abren una conexión nueva cada vez. Con 10K documentos/día y cold starts, saturarías `max_connections` de MySQL rápido.
2. **Siguiente paso**: Read Replica para el Dashboard y la API Gateway. El endpoint de lectura (`reader_endpoint`) descarga las SELECT del writer.
3. **Pico extremo**: Aurora Serverless v2 para autoescalado o migrar a DynamoDB si el esquema es clave-valor.

### P4: "¿Por qué no usas Cognito en el API Gateway si expones datos médicos?"

**Respuesta:** La decisión fue deliberada para esta fase de demo (`authorization = "NONE"`). La API actual es un endpoint de **solo lectura** (`GET /resultados`) diseñado para integración con sistemas internos. Añadir Cognito está en la hoja de ruta inmediata (ver sección 4.2). La justificación técnica: con el Authorizer de Cognito en API Gateway, el flujo sería `JWT → API Gateway → Lambda Authorizer → Lambda API Handler`. No hay latencia extra porque el authorizer corre en la misma región y su respuesta se cachea.

### P5: "Textract + Bedrock son servicios caros. ¿Cómo controlas costes con documentos ilimitados?"

**Respuesta:** La Lambda procesadora impone dos límites implícitos:
- `batch_size = 1` en SQS — procesamiento secuencial, no en ráfaga.
- El prompt de Bedrock trunca el texto a 10.000 caracteres (`full_text[:10000]`), limitando tokens de entrada.

Para producción, añadiría:
- **Validación pre-Lambda**: Una segunda cola SQS con DLQ (Dead Letter Queue). Si Textract falla 3 veces, el mensaje va a DLQ para inspección manual — no se gasta dinero en reintentos infinitos.
- **Cuotas de servicio**: Service Quotas en Textract y Bedrock para limitar TPS máximo.
- **Pre-procesado**: Si el documento es imagen, validar tamaño/resolución antes de Textract para evitar costes por páginas vacías.

---

## 4. HOJA DE RUTA (Escalabilidad)

### 4.1 RDS Proxy — Connection pooling serverless

**Problema actual:** Las Lambdas `process_doc.py` y `api_handler.py` abren conexiones directas a RDS MySQL. Con múltiples cold starts concurrentes, cada Lambda abre su propia conexión TCP + handshake MySQL + autenticación. MySQL 8.0 en db.t3.micro maneja ~30-60 conexiones simultáneas antes de saturarse.

**Implementación en Terraform:**

```hcl
resource "aws_db_proxy" "safedoc_proxy" {
  name                   = "safedoc-proxy"
  engine_family          = "MYSQL"
  role_arn               = aws_iam_role.rds_proxy_role.arn
  vpc_subnet_ids         = [aws_subnet.private_subnet_a.id, aws_subnet.private_subnet_b.id]
  vpc_security_group_ids = [aws_security_group.db_sg.id]

  auth {
    auth_scheme = "SECRETS"
    secret_arn  = aws_secretsmanager_secret.db_creds.arn
  }

  require_tls = true
}
```

Las Lambdas apuntarían a `DB_HOST = aws_db_proxy.endpoint` en vez de `aws_db_instance.address`. RDS Proxy mantiene un pool de conexiones calientes, multiplexa conexiones Lambda→MySQL, y reduce el tiempo de cold start de ~5s a <1s para la parte de BD.

### 4.2 Amazon Cognito — Autenticación en API Gateway

**Problema actual:** `authorization = "NONE"` en `aws_api_gateway_method.get_resultados`. Cualquiera con la URL puede leer resultados médicos.

**Implementación:**

```hcl
resource "aws_cognito_user_pool" "safedoc_pool" {
  name = "safedoc-users"
  alias_attributes = ["email"]
}

resource "aws_api_gateway_authorizer" "cognito" {
  name          = "safedoc-cognito-authorizer"
  rest_api_id   = aws_api_gateway_rest_api.safedoc_api.id
  type          = "COGNITO_USER_POOLS"
  provider_arns = [aws_cognito_user_pool.safedoc_pool.arn]
}

# Actualizar método:
resource "aws_api_gateway_method" "get_resultados" {
  authorization = "COGNITO_USER_POOLS"
  authorizer_id = aws_api_gateway_authorizer.cognito.id
}
```

El flujo pasa a: Cliente → Cognito Hosted UI (login) → JWT → API Gateway (validación automática) → Lambda API Handler. Sin código extra en la Lambda — API Gateway rechaza requests sin token válido antes de invocarla.

---

## 5. CHEAT SHEET — Respuestas rápidas

| Pregunta | Keyword |
|----------|---------|
| ¿Cómo se comunican S3 y SQS? | S3 Notification `s3:ObjectCreated:*` + SQS Policy con `ArnLike` |
| ¿Por qué Lambdas en subredes privadas sin NAT? | VPC Endpoints (Textract, Bedrock, CloudWatch Logs, S3) — tráfico 100% interno |
| ¿Cómo llegan los logs a CloudWatch? | VPC Interface Endpoint `com.amazonaws.[region].logs` — ENIs privadas sin IGW |
| ¿RDS tiene IP pública? | No: `publicly_accessible = false` + SG solo permite orígenes internos |
| ¿Cómo escala la BD? | RDS Proxy + Read Replica → Aurora Serverless v2 |
| ¿Cifrado en tránsito? | Pendiente: PyMySQL con `ssl={"ca": "rds-ca-2019-root.pem"}` + RDS Proxy con `require_tls = true` |
| ¿Qué pasa si Textract falla? | Lambda lanza excepción → mensaje vuelve a SQS tras 181s → reintento automático |
| ¿Modelo de IA usado? | Bedrock `anthropic.claude-haiku-4-5-20251001-v1:0` con temperatura 0 y max_tokens 500 |
| ¿Índices en BD? | `idx_file_name` + `idx_created_at` sobre `document_analysis` |
| ¿Ahorro vs NAT Gateway? | ~$44/mes (2 AZs) usando 3 Interface Endpoints en lugar de NAT Gateways |

---

## 6. ORDEN DE DEMOSTRACIÓN VISUAL (PowerPoint/Estructura)

1. **Diapositiva 1**: Diagrama de arquitectura three-tier completo (EC2 → S3 → SQS → Lambda → Textract/Bedrock → RDS + API Gateway + VPC Endpoints)
2. **Diapositiva 2**: VPC y subredes segmentadas: públicas (EC2) vs privadas (RDS, Lambdas). Tabla de CIDRs, AZs, IGW, Route Tables
3. **Diapositiva 3**: Security Groups y VPC Endpoints — matriz de tráfico con ENIs privadas. CloudWatch Logs endpoint como habilitador de observabilidad privada
4. **Diapositiva 4**: IAM Roles (mínimo privilegio por servicio)
5. **Demo en vivo**: Subida → S3 → SQS → CloudWatch (con explicación del endpoint privado) → RDS sin IP pública → Dashboard → API Gateway
6. **Diapositiva 5**: Roadmap (RDS Proxy + Cognito + CloudFront)

---

*Documento generado a partir del análisis de 16 archivos Terraform, 3 módulos Python, 2 templates HTML, 1 schema SQL y 1 script user-data del proyecto SafeDoc Lite.*
