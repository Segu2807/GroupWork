terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 4.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# --- 1. Obtener VPC y Subnets por defecto ---
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# --- 2. Buscar la última imagen de Ubuntu (AMI) ---
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }
}

# --- 3. Security Groups ---

# SG para el Load Balancer (Abierto al mundo)
resource "aws_security_group" "lb_sg" {
  name        = "app-lb-sg"
  description = "Permitir HTTP desde internet"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# SG para las Apps (Solo tráfico desde el LB)
resource "aws_security_group" "app_sg" {
  name        = "app-instances-sg"
  description = "Permitir HTTP desde el LB"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.lb_sg.id]
  }
  
  # Permitimos SSH para debug (opcional)
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# SG para la Base de Datos (Solo tráfico desde las Apps)
resource "aws_security_group" "db_sg" {
  name        = "db-instance-sg"
  description = "Permitir Postgres desde la App"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.app_sg.id]
  }

  # Permitimos SSH para debug (opcional)
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# --- 4. Base de Datos (1 EC2 con Docker/Postgres) ---
resource "aws_instance" "database" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = "t2.micro"
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  
  tags = {
    Name = "DB-Server-Postgres"
  }

  user_data = <<-EOF
              #!/bin/bash
              apt-get update
              apt-get install -y docker.io
              systemctl start docker
              systemctl enable docker
              docker run -d --name postgres-db \
                -p 5432:5432 \
                -e POSTGRES_PASSWORD=password \
                postgres:13
              EOF
}

# --- 5. Load Balancer (ALB) ---
resource "aws_lb" "app_lb" {
  name               = "app-load-balancer"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.lb_sg.id]
  subnets            = data.aws_subnets.default.ids
}

resource "aws_lb_target_group" "app_tg" {
  name     = "app-target-group"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id

  health_check {
    path                = "/"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "front_end" {
  load_balancer_arn = aws_lb.app_lb.arn
  port              = "80"
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app_tg.arn
  }
}

# --- 6. Launch Template (Configuración de la App) ---
resource "aws_launch_template" "app_lt" {
  name_prefix   = "app-template-"
  image_id      = data.aws_ami.ubuntu.id
  instance_type = "t2.micro"

  network_interfaces {
    associate_public_ip_address = true
    security_groups             = [aws_security_group.app_sg.id]
  }

  # --- AQUÍ CREAMOS LA APP ON-THE-FLY ---
  # Terraform reemplaza ${aws_instance.database.private_ip} con la IP real de la DB
  user_data = base64encode(<<-EOF
    #!/bin/bash
    apt-get update
    apt-get install -y docker.io npm
    systemctl start docker
    systemctl enable docker

    # Crear directorio de la app
    mkdir -p /home/ubuntu/app
    cd /home/ubuntu/app

    # Crear package.json
    cat <<EOT >> package.json
    {
      "name": "demo-aws",
      "version": "1.0.0",
      "main": "server.js",
      "dependencies": {
        "express": "^4.18.2",
        "pg": "^8.11.0"
      }
    }
    EOT

    # Crear server.js (La aplicación)
    cat <<EOT >> server.js
    const express = require('express');
    const { Client } = require('pg');
    const os = require('os');
    const app = express();
    const port = 80;

    const dbConfig = {
      user: 'postgres',
      host: '${aws_instance.database.private_ip}',
      database: 'postgres',
      password: 'password',
      port: 5432,
    };

    app.get('/', async (req, res) => {
      let dbStatus = "Desconectado";
      let visits = "Error";
      
      try {
        const client = new Client(dbConfig);
        await client.connect();
        await client.query('CREATE TABLE IF NOT EXISTS visits (count INT)');
        const check = await client.query('SELECT * FROM visits');
        if (check.rowCount === 0) await client.query('INSERT INTO visits (count) VALUES (0)');
        await client.query('UPDATE visits SET count = count + 1');
        const result = await client.query('SELECT count FROM visits');
        visits = result.rows[0].count;