-- ============================================
-- SafeDoc — Esquema de Base de Datos
-- Ejecutar manualmente tras terraform apply
-- ============================================
-- Modo de uso:
--   mysql -h <rds-endpoint> -u admin -p safedocdb < schema.sql
-- ============================================

USE safedocdb;

CREATE TABLE IF NOT EXISTS document_analysis (
  id         INT AUTO_INCREMENT PRIMARY KEY,
  file_name  VARCHAR(255) NOT NULL,
  summary    TEXT NOT NULL,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  INDEX idx_file_name (file_name),
  INDEX idx_created_at (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
