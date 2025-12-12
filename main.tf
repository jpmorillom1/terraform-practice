
# --- SECRETS

variable "db_url" {
  description = "URL DB"
  type        = string
  sensitive   = true
}

variable "db_user" {
  description = "DB USER"
  type        = string
  sensitive   = true
}

variable "db_pass" {
  description = "DB PASS"
  type        = string
  sensitive   = true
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

provider "aws" {
  region = "us-east-1"
}




variable "mi_ami_id" {
  description = "AMI W/ DOCKER AND GIT INSTALLED"
  default     = "ami-0a10234deb17c2b4d" 
}


data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}


# SG Load Balancer
resource "aws_security_group" "alb_sg" {
  name        = "backend-alb-sg"
  description = "Permitir trafico HTTP al Load Balancer"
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

# SG  EC2 INSTANCES
resource "aws_security_group" "instance_sg" {
  name        = "backend-instance-sg"
  description = "Permitir trafico solo desde el ALB"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port       = 8080           
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id] 
  }
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"] 
  }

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

# ---------------------------------------------------------
# LOAD BALANCER & TARGET GROUP
# ---------------------------------------------------------

resource "aws_lb_target_group" "backend_tg" {
  name     = "spring-backend-tg"
  port     = 8080
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id

  health_check {
    path                = "/swagger-ui/index.html"
    healthy_threshold   = 2
    unhealthy_threshold = 10
  }
}

resource "aws_lb" "backend_alb" {
  name               = "spring-backend-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = data.aws_subnets.default.ids
}

resource "aws_lb_listener" "front_end" {
  load_balancer_arn = aws_lb.backend_alb.arn
  port              = "80"
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.backend_tg.arn
  }
}

# ---------------------------------------------------------
#  AUTO SCALING (Launch Template + ASG)
# ---------------------------------------------------------

resource "aws_launch_template" "backend_lt" {
  name_prefix   = "backend-app-"
  image_id      = var.mi_ami_id
  instance_type = "t2.micro"

  vpc_security_group_ids = [aws_security_group.instance_sg.id]

  # ENV VARIABLES AND DOCKER RUN COMMAND
user_data = base64encode(<<-EOF
              #!/bin/bash
              service docker start
              
              # Pull de la imagen más reciente
              docker pull jpmorillom1/dt-backend:latest
              
              docker run -d \
                --restart always \
                -p 8080:8080 \
                -e DATASOURCE_URL="${var.db_url}" \
                -e DATASOURCE_USERNAME="${var.db_user}" \
                -e DATASOURCE_PASSWORD="${var.db_pass}" \
                -e GEMINI_API_KEY="${var.gemini_key}" \
                -e JWT_TOKEN="${var.jwt_token}" \
                jpmorillom1/dt-backend:latest

                
              EOF
  )
}



resource "aws_autoscaling_group" "backend_asg" {
  vpc_zone_identifier = data.aws_subnets.default.ids
  desired_capacity    = 4
  max_size            = 6
  min_size            = 4

  target_group_arns = [aws_lb_target_group.backend_tg.arn] 

  launch_template {
    id      = aws_launch_template.backend_lt.id
    version = "$Latest"
  }
}


#policy to scale based on CPU utilization
resource "aws_autoscaling_policy" "cpu_target_tracking" {
  name                   = "policy-cpu-50-percent"
  policy_type            = "TargetTrackingScaling"
  autoscaling_group_name = aws_autoscaling_group.backend_asg.name

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }

    target_value = 10.0
    
  }
}

output "load_balancer_dns" {
  description = "La URL publica de tu Load Balancer"
  value       = aws_lb.backend_alb.dns_name
}