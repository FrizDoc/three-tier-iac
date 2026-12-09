# ---------- Step 7: Edge (CloudFront + WAF) ----------
# Viewer --HTTPS--> CloudFront (+ WAF) --HTTP, inside the VPC--> internal ALB --> app
#
# No custom domain: CloudFront's free *.cloudfront.net certificate provides HTTPS.
# A VPC origin lets CloudFront reach the ALB privately, so the ALB has no public
# address at all and the whole app tier is unreachable except through CloudFront.

# --- VPC origin: CloudFront's private path to the internal ALB ---
# Creating or updating one takes up to 15 minutes.
resource "aws_cloudfront_vpc_origin" "alb" {
  vpc_origin_endpoint_config {
    name                   = "${local.name}-alb"
    arn                    = aws_lb.app.arn
    http_port              = 80
    https_port             = 443
    origin_protocol_policy = "http-only" # traffic stays inside AWS; the ALB has no certificate

    origin_ssl_protocols {
      items    = ["TLSv1.2"]
      quantity = 1
    }
  }
}

# --- AWS managed policies (looked up by name rather than hard-coded IDs) ---

# The API returns per-instance, per-request data: nothing may be cached
data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

# Pass the viewer's headers (User-Agent, Content-Type...), cookies and query strings
# to the ALB, but not Host: the ALB expects its own host name
data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

# Adds HSTS, X-Content-Type-Options, X-Frame-Options, Referrer-Policy, X-XSS-Protection
data "aws_cloudfront_response_headers_policy" "security_headers" {
  name = "Managed-SecurityHeadersPolicy"
}

# --- Distribution ---

resource "aws_cloudfront_distribution" "app" {
  enabled         = true
  comment         = "${local.name} reporter API"
  is_ipv6_enabled = true
  http_version    = "http2and3"
  # PriceClass_200 includes edge locations in India; PriceClass_100 (US/EU only)
  # would serve Indian users from Europe
  price_class = "PriceClass_200"
  web_acl_id  = aws_wafv2_web_acl.edge.arn

  origin {
    origin_id   = "alb"
    domain_name = aws_lb.app.dns_name

    vpc_origin_config {
      vpc_origin_id = aws_cloudfront_vpc_origin.alb.id
    }
  }

  default_cache_behavior {
    target_origin_id           = "alb"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id   = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security_headers.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  # Free *.cloudfront.net certificate. AWS fixes its minimum TLS version; raising it
  # (e.g. TLSv1.2_2021) needs a custom domain with an ACM certificate.
  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

# --- WAF: filters requests at the edge, before they reach the ALB ---
# Web ACLs for CloudFront must be created in us-east-1.

resource "aws_wafv2_web_acl" "edge" {
  provider    = aws.us_east_1
  name        = "${local.name}-edge"
  description = "AWS managed rules + per-IP rate limit for ${local.name}"
  scope       = "CLOUDFRONT"

  default_action {
    allow {}
  }

  # Block any single IP sending more than var.waf_rate_limit requests in 5 minutes
  rule {
    name     = "rate-limit-per-ip"
    priority = 0

    action {
      block {}
    }

    statement {
      rate_based_statement {
        limit                 = var.waf_rate_limit
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "rate-limit-per-ip"
      sampled_requests_enabled   = true
    }
  }

  # Known malicious IPs (botnets, scanners) from Amazon threat intelligence
  rule {
    name     = "aws-ip-reputation"
    priority = 1

    override_action {
      none {} # use the rule group's own actions (block)
    }

    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesAmazonIpReputationList"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-ip-reputation"
      sampled_requests_enabled   = true
    }
  }

  # OWASP-style core rules: XSS, path traversal, oversized bodies, bad bots...
  rule {
    name     = "aws-common"
    priority = 2

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesCommonRuleSet"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-common"
      sampled_requests_enabled   = true
    }
  }

  # Request patterns tied to known exploits (e.g. Log4Shell, Java deserialization)
  rule {
    name     = "aws-known-bad-inputs"
    priority = 3

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-known-bad-inputs"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${local.name}-edge"
    sampled_requests_enabled   = true
  }
}
