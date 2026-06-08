resource "aws_db_instance" "safedoc_db" {
  allocated_storage    = 20            # 20GB 
  db_name              = "safedocdb"   # Nombre de la base de datos inicial
  engine               = "mysql"       # El motor
  engine_version       = "8.0"         # Versión de MySQL
  instance_class       = "db.t3.micro" # Tamaño pequeño para pruebas
  
  # Credenciales (Para el proyecto, pero en el trabajo real van en Secrets Manager)
  username             = var.db_user
  password             = var.db_password
  
  # --- CONEXIÓN Y SEGURIDAD ---
  db_subnet_group_name   = aws_db_subnet_group.safedoc_db_subnet_group.name
  vpc_security_group_ids = [aws_security_group.db_sg.id] # El portero 
  skip_final_snapshot    = true # Para que al borrar el proyecto no se quede colgado haciendo backup

  # --- ACCESO PÚBLICO (Lambda fuera de VPC) ---
  publicly_accessible     = false

  # --- ALTA DISPONIBILIDAD ---
  multi_az               = false # Demo: sin réplica para ahorrar costes

  # --- CIFRADO ---
  storage_encrypted      = true

  tags = { Name = "SafeDoc-Database" }
}