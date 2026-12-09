# ALB -> listener -> host rule -> target group -> pod IPs.
# Terraform owns the whole ALB. Part 2's TargetGroupBindings only tell the Load
# Balancer Controller which Service's pods belong in which target group.

# ---- Security groups ---------------------------------------------------------

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb-sg"
  description = "Internet-facing ALB of the EKS stack"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${local.name}-alb-sg", Tier = "edge" }
}

resource "aws_vpc_security_group_ingress_rule" "alb" {
  for_each = toset(["80", "443"])

  security_group_id = aws_security_group.alb.id
  description       = "HTTP/HTTPS from anywhere"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
}

resource "aws_vpc_security_group_egress_rule" "alb_to_vpc" {
  security_group_id = aws_security_group.alb.id
  description       = "To pod IPs in the VPC"
  cidr_ipv4         = var.vpc_cidr
  ip_protocol       = "-1"
}

# With the VPC CNI a pod uses the security groups of the node ENI it sits on.
# Depending on module settings that is the node SG or the cluster primary SG,
# so allow each container port from the ALB on BOTH. Without these rules the
# targets stay unhealthy with "Request timed out" (class drill 10).
resource "aws_vpc_security_group_ingress_rule" "nodes_from_alb" {
  for_each = local.node_sg_rules

  security_group_id            = local.node_sgs[each.value.sg]
  description                  = "ALB to ${each.value.route} pods"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

# ---- Load balancer -----------------------------------------------------------

resource "aws_lb" "main" {
  name                       = "${local.name}-alb"
  internal                   = false
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = module.vpc.public_subnets
  idle_timeout               = 60
  drop_invalid_header_fields = true

  tags = { Name = "${local.name}-alb", Tier = "edge" }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      protocol    = "HTTPS"
      port        = "443"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.wildcard.certificate_arn

  # Unknown hosts, and restricted hosts from a non-admin IP, end here.
  default_action {
    type = "fixed-response"

    fixed_response {
      content_type = "text/plain"
      message_body = "unknown host"
      status_code  = "404"
    }
  }
}

# ---- Target groups: one per route, targets are pod IPs -----------------------

resource "aws_lb_target_group" "route" {
  for_each = local.routes

  name                 = "${var.project}-${each.key}" # <= 32 chars
  target_type          = "ip"
  protocol             = "HTTP"
  port                 = each.value.port
  vpc_id               = module.vpc.vpc_id
  deregistration_delay = 30 # faster demos than the 300 s default

  # Prometheus answers 302 on "/", so its check must be /-/healthy or the
  # target stays unhealthy and the ALB returns 502.
  health_check {
    path                = each.value.health
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = { Name = "${var.project}-${each.key}", Tier = each.key == "frontend" ? "frontend" : "monitoring" }
}

resource "aws_lb_listener_rule" "route" {
  for_each = local.routes

  listener_arn = aws_lb_listener.https.arn
  priority     = each.value.priority

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.route[each.key].arn
  }

  condition {
    host_header {
      values = [local.fqdns[each.key]]
    }
  }

  # Monitoring UIs: admin IPs only. Everyone else falls through to the 404.
  dynamic "condition" {
    for_each = each.value.restricted ? [1] : []

    content {
      source_ip {
        values = local.admin_cidrs
      }
    }
  }
}
