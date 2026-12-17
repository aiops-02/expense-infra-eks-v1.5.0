# <hostname>.<domain> -> ALB, one alias record per route (var.hostnames).
# No allow_overwrite: if a name already exists in the zone, the create fails
# and the old record must be deleted by hand first.
resource "aws_route53_record" "route" {
  for_each = local.routes

  zone_id = data.aws_route53_zone.main.zone_id
  name    = local.fqdns[each.key]
  type    = "A"

  alias {
    name                   = aws_lb.main.dns_name
    zone_id                = aws_lb.main.zone_id
    evaluate_target_health = true
  }
}
