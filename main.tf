provider "aws" {
  region = "us-east-1"
}

# ---------------------------------------------------------
# 1. VARIABLES Y SECRETOS
# ---------------------------------------------------------

# Nota: Eliminé 'db_url' porque la generamos automáticamente con la IP privada

variable "db_user" {
  description = "Usuario de Base de Datos"
  type        = string
  sensitive   = true
  default     = "postgres"
}

variable "db_pass" {
  description = "Contraseña de Base de Datos"
  type        = string
  sensitive   = true
}

variable "db_name" {
  description = "Nombre de la Base de Datos"
  type        = string
  default     = "diagnostic_db"
}

variable "gemini_key" { 
  description = "API KEY GEMINI"
  type        = string
  sensitive   = true
}

variable "jwt_token" {
  description = "TOKEN JWT SIGNING"
  type        = string
  sensitive   = true
}

variable "mi_ami_id" {
  description = "AMI con Docker pre-instalado (Amazon Linux 2 recomendado)"
  default     = "ami-0a10234deb17c2b4d" 
}

# ---------------------------------------------------------
# 2. DATA SOURCES (RED)
# ---------------------------------------------------------

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# ---------------------------------------------------------
# 3. SECURITY GROUPS
# ---------------------------------------------------------

# A. SG para el Load Balancer (Público)
resource "aws_security_group" "alb_sg" {
  name        = "fullstack-alb-sg"
  description = "Permitir trafico web al LB"
  vpc_id      = data.aws_vpc.default.id

  # Trafico Frontend (Usuario final)
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  # Trafico Backend (API Calls desde el front o postman)
  ingress {
    from_port   = 8080
    to_port     = 8080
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

# B. SG para las Instancias de Aplicación (Privado al ALB)
resource "aws_security_group" "app_sg" {
  name        = "fullstack-app-sg"
  description = "Permitir trafico solo desde el ALB"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }
  ingress {
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }
  # SSH (Opcional)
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

# C. SG para la Base de Datos (Privado a la App)
resource "aws_security_group" "db_sg" {
  name        = "postgres-db-sg"
  description = "Permitir trafico solo desde la App"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port       = 5432 # Puerto Postgres
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.app_sg.id]
  }
  
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# ---------------------------------------------------------
# 4. INSTANCIA DE BASE DE DATOS (POSTGRES)
# ---------------------------------------------------------

resource "aws_instance" "db_server" {
  ami                    = var.mi_ami_id
  instance_type          = "t2.micro"
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  
  tags = {
    Name = "Postgres-DB-Server"
  }

  # Script para instalar Docker y levantar Postgres
  user_data = base64encode(<<-EOF
              #!/bin/bash
              service docker start
              
              # Crear carpeta para persistencia
              mkdir -p /home/ec2-user/pgdata

              docker run -d \
                --name postgres-db \
                --restart always \
                -p 5432:5432 \
                -e POSTGRES_USER="${var.db_user}" \
                -e POSTGRES_PASSWORD="${var.db_pass}" \
                -e POSTGRES_DB="${var.db_name}" \
                -v /home/ec2-user/pgdata:/var/lib/postgresql/data \
                postgres:15-alpine
              EOF
  )
}

# ---------------------------------------------------------
# 5. LOAD BALANCER & TARGET GROUPS
# ---------------------------------------------------------

# Target Group Frontend
resource "aws_lb_target_group" "tg_front" {
  name     = "tg-frontend"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id
  
  health_check {
    path = "/" 
    healthy_threshold = 2
  }
}

# Target Group Backend
resource "aws_lb_target_group" "tg_back" {
  name     = "tg-backend"
  port     = 8080
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id
  
  health_check {
    path = "/swagger-ui/index.html" # Ajusta segun tu Spring Boot
    healthy_threshold = 2
  }
}

# Application Load Balancer
resource "aws_lb" "main_alb" {
  name               = "fullstack-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = data.aws_subnets.default.ids
}

# Listener 80 (Frontend)
resource "aws_lb_listener" "listener_front" {
  load_balancer_arn = aws_lb.main_alb.arn
  port              = "80"
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tg_front.arn
  }
}

# Listener 8080 (Backend)
resource "aws_lb_listener" "listener_back" {
  load_balancer_arn = aws_lb.main_alb.arn
  port              = "8080"
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tg_back.arn
  }
}

# ---------------------------------------------------------
# 6. AUTO SCALING (APP: FRONT + BACK)
# ---------------------------------------------------------

resource "aws_launch_template" "app_lt" {
  name_prefix   = "fullstack-app-"
  image_id      = var.mi_ami_id
  instance_type = "t2.micro"

  vpc_security_group_ids = [aws_security_group.app_sg.id]

  # IMPORTANTE: Terraform inyectará la IP Privada de la instancia DB creada arriba
  user_data = base64encode(<<-EOF
              #!/bin/bash
              service docker start
              
              # 1. Configurar Variables de entorno para Backend
              DB_HOST="${aws_instance.db_server.private_ip}"
              JDBC_URL="jdbc:postgresql://$${DB_HOST}:5432/${var.db_name}"

              # 2. Descargar Imagenes (Ajusta los nombres si es necesario)
              docker pull jpmorillom1/dt-backend:latest
              docker pull jpmorillom1/vanilla-front:latest
              
              # 3. Correr Backend (Puerto 8080)
              docker run -d \
                --name backend \
                --restart always \
                -p 8080:8080 \
                -e DATASOURCE_URL="$JDBC_URL" \
                -e DATASOURCE_USERNAME="${var.db_user}" \
                -e DATASOURCE_PASSWORD="${var.db_pass}" \
                -e GEMINI_API_KEY="${var.gemini_key}" \
                -e JWT_TOKEN="${var.jwt_token}" \
                jpmorillom1/dt-backend:latest

              # 4. Correr Frontend (Puerto 80)
              docker run -d \
                --name frontend \
                --restart always \
                -p 80:80 \
                jpmorillom1/vanilla-front:latest
              EOF
  )
}

resource "aws_autoscaling_group" "app_asg" {
  vpc_zone_identifier = data.aws_subnets.default.ids
  desired_capacity    = 2
  max_size            = 4
  min_size            = 2

  # Adjuntamos AMBOS target groups para balancear los dos puertos
  target_group_arns = [
    aws_lb_target_group.tg_front.arn, 
    aws_lb_target_group.tg_back.arn
  ]

  launch_template {
    id      = aws_launch_template.app_lt.id
    version = "$Latest"
  }
}

# ---------------------------------------------------------
# 7. OUTPUTS
# ---------------------------------------------------------

output "load_balancer_dns" {
  description = "Accede a tu app aqui"
  value       = "http://${aws_lb.main_alb.dns_name}"
}

output "backend_api_url" {
  description = "Tu API esta en"
  value       = "http://${aws_lb.main_alb.dns_name}:8080"
}