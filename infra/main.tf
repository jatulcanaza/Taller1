############################################
# PROVIDER
############################################

provider "aws" {
  region = "us-east-1"
}

############################################
# VARIABLES
############################################

variable "mi_ami_id" {
  description = "AMI con Docker instalado"
  default     = "ami-0d09466a3d57137ab"
}

variable "db_name" {
  default = "appdb"
}

variable "db_user" {
  default = "postgres"
}

variable "db_password" {
  default   = "postgres"
  sensitive = true
}

variable "db_port" {
  default = 5432
}

variable "key_name" {
  default = "NewKey"
}

variable "domain_name" {
  default = "midominio.com"
}

############################################
# DATA
############################################

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

############################################
# SECURITY GROUPS
############################################

resource "aws_security_group" "alb_sg" {
  name   = "alb-sg"
  vpc_id = data.aws_vpc.default.id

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

resource "aws_security_group" "backend_sg" {
  name   = "backend-sg"
  vpc_id = data.aws_vpc.default.id

  ingress {
    from_port       = 3000
    to_port         = 3000
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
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

resource "aws_security_group" "db_sg" {
  name   = "db-sg"
  vpc_id = data.aws_vpc.default.id

  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.backend_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

############################################
# LOAD BALANCER
############################################

resource "aws_lb_target_group" "backend_tg" {
  name     = "backend-tg"
  port     = 3000
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id

  health_check {
    path = "/"
  }
}

resource "aws_lb" "backend_alb" {
  name               = "backend-alb"
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = data.aws_subnets.default.ids
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.backend_alb.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.backend_tg.arn
  }
}

############################################
# LAUNCH TEMPLATE BACKEND
############################################

resource "aws_launch_template" "backend_lt" {
  name_prefix   = "backend-lt-"
  image_id      = var.mi_ami_id
  instance_type = "t2.micro"
  key_name      = var.key_name
  vpc_security_group_ids = [aws_security_group.backend_sg.id]

  user_data = base64encode(<<-EOF
#!/bin/bash
yum update -y
systemctl start docker
systemctl enable docker
sleep 10

docker network create app-network || true

# Backend Node.js con nueva imagen
docker pull juantulcanaza/mi-backend:latest
docker run -d \
  --name backend \
  --network app-network \
  -p 3000:3000 \
  -e PORT=3000 \
  -e DB_HOST=db \
  -e DB_USER=${var.db_user} \
  -e DB_PASSWORD=${var.db_password} \
  -e DB_NAME=${var.db_name} \
  -e DB_PORT=${var.db_port} \
  juantulcanaza/mi-backend:latest
EOF
  )
}

############################################
# AUTO SCALING GROUP BACKEND
############################################

resource "aws_autoscaling_group" "backend_asg" {
  vpc_zone_identifier = data.aws_subnets.default.ids
  min_size            = 2
  desired_capacity    = 2
  max_size            = 3

  target_group_arns = [aws_lb_target_group.backend_tg.arn]

  launch_template {
    id      = aws_launch_template.backend_lt.id
    version = "$Latest"
  }
}

############################################
# EC2 DB SEPARADA
############################################

resource "aws_instance" "db_instance" {
  ami                    = var.mi_ami_id
  instance_type          = "t2.micro"
  key_name               = var.key_name
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  subnet_id              = data.aws_subnets.default.ids[0]

  user_data = base64encode(<<-EOF
#!/bin/bash
yum update -y
systemctl start docker
systemctl enable docker

docker network create app-network || true

docker run -d \
  --name postgres \
  --network app-network \
  -e POSTGRES_USER=${var.db_user} \
  -e POSTGRES_PASSWORD=${var.db_password} \
  -e POSTGRES_DB=${var.db_name} \
  -p ${var.db_port}:${var.db_port} \
  postgres:16
EOF
  )
}

############################################
# EC2 FRONTEND
############################################

resource "aws_instance" "frontend_instance" {
  ami                    = var.mi_ami_id
  instance_type          = "t2.micro"
  key_name               = var.key_name
  vpc_security_group_ids = [aws_security_group.backend_sg.id]
  subnet_id              = data.aws_subnets.default.ids[0]

  user_data = base64encode(<<-EOF
#!/bin/bash
yum update -y
systemctl start docker
systemctl enable docker

docker run -d \
  --name frontend \
  -p 80:80 \
  juantulcanaza/mi-frontend:latest
EOF
  )
}

############################################
# ROUTE53 (DNS)
############################################

resource "aws_route53_zone" "main" {
  name = var.domain_name
}

resource "aws_route53_record" "alb_record" {
  zone_id = aws_route53_zone.main.zone_id
  name    = var.domain_name
  type    = "A"

  alias {
    name                   = aws_lb.backend_alb.dns_name
    zone_id                = aws_lb.backend_alb.zone_id
    evaluate_target_health = true
  }
}

############################################
# OUTPUTS
############################################

output "alb_dns" {
  value = aws_lb.backend_alb.dns_name
}

output "backend_asg" {
  value = aws_autoscaling_group.backend_asg.name
}

output "db_ip" {
  value = aws_instance.db_instance.public_ip
}

output "frontend_ip" {
  value = aws_instance.frontend_instance.public_ip
}
