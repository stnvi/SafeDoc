# Obtener la última imagen oficial de Amazon Linux 2023
data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

# Instancia EC2 única (Lite: sin ASG ni ALB)
resource "aws_instance" "safedoc_web" {
  ami           = data.aws_ami.amazon_linux.id
  instance_type = var.instance_type

  iam_instance_profile = aws_iam_instance_profile.ec2_profile.name
  key_name              = aws_key_pair.safedoc_key.key_name

  vpc_security_group_ids      = [aws_security_group.web_sg.id]
  subnet_id                   = aws_subnet.public_subnet_a.id
  associate_public_ip_address = true
  user_data_replace_on_change = true

  user_data = base64encode(templatefile("${path.module}/user_data.sh", {
    db_endpoint      = aws_db_instance.safedoc_db.address
    db_user          = var.db_user
    db_pass          = var.db_password
    bucket_docs      = aws_s3_bucket.safedoc_storage.id
    sqs_url          = aws_sqs_queue.safedoc_queue.url
    FLASK_SECRET_KEY = var.flask_secret_key
    PORT             = "8000"
  }))

  tags = {
    Name = "${var.project_name}-Web-Node"
  }
}
