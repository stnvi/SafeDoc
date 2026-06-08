# ============================================
# SSH KEY — Generación, registro y persistencia
# ============================================

resource "tls_private_key" "safedoc_ssh" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "aws_key_pair" "safedoc_key" {
  key_name   = "safedoc-key-pair"
  public_key = tls_private_key.safedoc_ssh.public_key_openssh
}

resource "local_file" "safedoc_private_key" {
  content         = tls_private_key.safedoc_ssh.private_key_pem
  filename        = "${path.module}/safedoc-key.pem"
  file_permission = "0400"
}
