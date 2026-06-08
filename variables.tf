variable "region" {
  description = "Región de AWS"
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Nombre del proyecto para prefijos"
  type        = string
  default     = "safedoc"
}

variable "instance_type" {
  description = "Tipo de instancia EC2"
  type        = string
  default     = "t2.micro"
}

variable "db_user" {
  description = "Usuario maestro de la base de datos"
  type        = string
  default     = "admin"
}

variable "db_password" {
  description = "Contraseña de la RDS"
  type        = string
  sensitive   = true # Esto oculta la contraseña en la pantalla
}

variable "flask_secret_key" {
  description = "Clave secreta para las sesiones de Flask"
  type        = string
  sensitive   = true # Esto oculta la contraseña en la pantalla
}