"""CloudWatch ALB metrics and ELB target health (boto3, Pod Identity credentials, read-only IAM)."""

from __future__ import annotations

import asyncio
from functools import lru_cache
from typing import Any

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

from . import Tool, ToolContext, ToolError, ns, s, window

ALB_METRICS = {"RequestCount", "TargetResponseTime", "HTTPCode_Target_5XX_Count", "HTTPCode_Target_4XX_Count",
               "HTTPCode_ELB_5XX_Count", "HTTPCode_ELB_4XX_Count", "HTTPCode_ELB_502_Count",
               "HTTPCode_ELB_503_Count", "HTTPCode_ELB_504_Count", "HealthyHostCount", "UnHealthyHostCount",
               "TargetConnectionErrorCount", "ActiveConnectionCount", "NewConnectionCount", "RejectedConnectionCount"}
STATS = {"Sum", "Average", "Maximum", "Minimum", "SampleCount", "p50", "p90", "p95", "p99"}


@lru_cache
def _client(service: str, region: str) -> Any:
    return boto3.client(service, region_name=region, config=Config(retries={"max_attempts": 3}))


async def _call(service: str, region: str, op: str, **kw: Any) -> Any:
    try:
        return await asyncio.to_thread(getattr(_client(service, region), op), **kw)
    except (BotoCoreError, ClientError) as e:
        raise ToolError(f"AWS {service}.{op}: {e}") from e


async def _tg_by_name(region: str, name: str) -> dict[str, Any]:
    if not name.startswith("expense-"):
        raise ToolError("only target groups named expense-* are allowed")
    res = await _call("elbv2", region, "describe_target_groups", Names=[name])
    return res["TargetGroups"][0]


async def cloudwatch_alb_metrics(ctx: ToolContext, metric: str, stat: str, start: str | None, end: str | None,
                                 target_group: str | None) -> object:
    if metric not in ALB_METRICS:
        raise ToolError(f"metric must be one of {sorted(ALB_METRICS)}")
    if stat not in STATS:
        raise ToolError(f"stat must be one of {sorted(STATS)}")
    st, e = window(start, end, ctx.now())
    region = ctx.settings.aws_region
    lbs = await _call("elbv2", region, "describe_load_balancers", Names=["expense-eks-alb"])
    lb_arn = lbs["LoadBalancers"][0]["LoadBalancerArn"]
    dims = [{"Name": "LoadBalancer", "Value": lb_arn.split(":loadbalancer/")[1]}]
    if target_group:
        tg = await _tg_by_name(region, target_group)
        dims.append({"Name": "TargetGroup", "Value": tg["TargetGroupArn"].split(":")[-1]})
    period = 60 if (e - st).total_seconds() <= 3 * 3600 else 300
    res = await _call("cloudwatch", region, "get_metric_data", StartTime=st, EndTime=e, MetricDataQueries=[{
        "Id": "m", "MetricStat": {"Metric": {"Namespace": "AWS/ApplicationELB", "MetricName": metric,
                                             "Dimensions": dims}, "Period": period, "Stat": stat}}])
    r = res["MetricDataResults"][0]
    pts = sorted(zip(r.get("Timestamps", []), r.get("Values", [])))
    return {"metric": metric, "stat": stat, "period_s": period, "dimensions": dims,
            "points": [[t.isoformat(), round(v, 4)] for t, v in pts]}


async def elb_target_health(ctx: ToolContext, target_group: str) -> object:
    tg = await _tg_by_name(ctx.settings.aws_region, target_group)
    res = await _call("elbv2", ctx.settings.aws_region, "describe_target_health", TargetGroupArn=tg["TargetGroupArn"])
    return [{"target": f"{d['Target']['Id']}:{d['Target'].get('Port')}", "state": d["TargetHealth"]["State"],
             "reason": d["TargetHealth"].get("Reason"), "description": d["TargetHealth"].get("Description")}
            for d in res.get("TargetHealthDescriptions", [])]


TOOLS = [
    Tool("cloudwatch_alb_metrics",
         "The ALB's own CloudWatch metrics (namespace AWS/ApplicationELB, load balancer expense-eks-alb), window <= 6 h. "
         "Target groups: expense-frontend, expense-frontend-api, expense-grafana, expense-prometheus, "
         "expense-alertmanager.",
         {"metric": s("e.g. HTTPCode_ELB_5XX_Count, TargetResponseTime, UnHealthyHostCount"),
          "stat": s("Sum, Average, Maximum, p95, p99 ..."), "start": ns("Start; null = end - 1h"),
          "end": ns("End; null = now"), "target_group": ns("Target group name (expense-*); null = whole ALB")},
         cloudwatch_alb_metrics),
    Tool("elb_target_health", "Health of each target (pod IP:port) in an ALB target group (expense-* only).",
         {"target_group": s("Target group name, e.g. expense-frontend")}, elb_target_health),
]
