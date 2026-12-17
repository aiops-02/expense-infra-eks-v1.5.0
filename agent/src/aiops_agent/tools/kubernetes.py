"""Kubernetes API, GET only, with the ServiceAccount token (RBAC: get/list/watch, spec §5.1).

Plain REST over httpx instead of the kubernetes client: the paths are explicit, so a reviewer
can see that only GETs on the allowlisted kinds below are possible. Secrets are not a kind here,
and RBAC would refuse them anyway."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import httpx

from . import Tool, ToolContext, ToolError, i, nb, ni, ns, s

# kind -> (api prefix, plural, namespaced). Mirrors the ClusterRole in k8s/platform/aiops-agent/rbac.yaml.
KINDS: dict[str, tuple[str, str, bool]] = {
    "pod": ("/api/v1", "pods", True),
    "event": ("/apis/events.k8s.io/v1", "events", True),
    "node": ("/api/v1", "nodes", False),
    "namespace": ("/api/v1", "namespaces", False),
    "service": ("/api/v1", "services", True),
    "endpoints": ("/api/v1", "endpoints", True),
    "persistentvolumeclaim": ("/api/v1", "persistentvolumeclaims", True),
    "persistentvolume": ("/api/v1", "persistentvolumes", False),
    "configmap": ("/api/v1", "configmaps", True),  # RBAC: expense and monitoring only
    "resourcequota": ("/api/v1", "resourcequotas", True),
    "limitrange": ("/api/v1", "limitranges", True),
    "serviceaccount": ("/api/v1", "serviceaccounts", True),
    "deployment": ("/apis/apps/v1", "deployments", True),
    "replicaset": ("/apis/apps/v1", "replicasets", True),
    "statefulset": ("/apis/apps/v1", "statefulsets", True),
    "daemonset": ("/apis/apps/v1", "daemonsets", True),
    "controllerrevision": ("/apis/apps/v1", "controllerrevisions", True),
    "job": ("/apis/batch/v1", "jobs", True),
    "cronjob": ("/apis/batch/v1", "cronjobs", True),
    "horizontalpodautoscaler": ("/apis/autoscaling/v2", "horizontalpodautoscalers", True),
    "poddisruptionbudget": ("/apis/policy/v1", "poddisruptionbudgets", True),
    "endpointslice": ("/apis/discovery.k8s.io/v1", "endpointslices", True),
    "networkpolicy": ("/apis/networking.k8s.io/v1", "networkpolicies", True),
    "ingress": ("/apis/networking.k8s.io/v1", "ingresses", True),
    "storageclass": ("/apis/storage.k8s.io/v1", "storageclasses", False),
    "volumeattachment": ("/apis/storage.k8s.io/v1", "volumeattachments", False),
    "podmetrics": ("/apis/metrics.k8s.io/v1beta1", "pods", True),
    "nodemetrics": ("/apis/metrics.k8s.io/v1beta1", "nodes", False),
    "prometheusrule": ("/apis/monitoring.coreos.com/v1", "prometheusrules", True),
    "servicemonitor": ("/apis/monitoring.coreos.com/v1", "servicemonitors", True),
    "podmonitor": ("/apis/monitoring.coreos.com/v1", "podmonitors", True),
    "probe": ("/apis/monitoring.coreos.com/v1", "probes", True),
    "scrapeconfig": ("/apis/monitoring.coreos.com/v1alpha1", "scrapeconfigs", True),
    "alertmanagerconfig": ("/apis/monitoring.coreos.com/v1alpha1", "alertmanagerconfigs", True),
    "prometheus": ("/apis/monitoring.coreos.com/v1", "prometheuses", True),
    "alertmanager": ("/apis/monitoring.coreos.com/v1", "alertmanagers", True),
    "targetgroupbinding": ("/apis/elbv2.k8s.aws/v1beta1", "targetgroupbindings", True),
    "lease": ("/apis/coordination.k8s.io/v1", "leases", True),
}

_client: httpx.AsyncClient | None = None


def _kube(ctx: ToolContext) -> httpx.AsyncClient:
    global _client
    if _client is None:
        ca = ctx.settings.kube_ca_file
        _client = httpx.AsyncClient(base_url=ctx.settings.kube_api_url,
                                    verify=ca if Path(ca).exists() else True, timeout=30.0)
    return _client


async def _get(ctx: ToolContext, path: str, params: dict[str, Any] | None = None, *, text: bool = False) -> Any:
    token = Path(ctx.settings.kube_token_file).read_text().strip()  # projected token rotates: re-read
    try:
        r = await _kube(ctx).get(path, params={k: v for k, v in (params or {}).items() if v is not None},
                                 headers={"Authorization": f"Bearer {token}"})
    except httpx.HTTPError as e:
        raise ToolError(f"{type(e).__name__} calling the Kubernetes API") from e
    if r.status_code >= 400:
        raise ToolError(f"HTTP {r.status_code} from Kubernetes {path}: {r.text[:300]}")
    return r.text if text else r.json()


def _path(kind: str, namespace: str | None, name: str | None = None) -> str:
    k = kind.lower()
    if k not in KINDS:  # accept the plural too (pods, ingresses)
        k = next((name for name, (_, plural, _) in KINDS.items() if plural == k and name != "podmetrics"
                  and name != "nodemetrics"), k)
    if k not in KINDS:
        raise ToolError(f"kind {kind!r} not allowed; allowed: {', '.join(sorted(KINDS))}")
    prefix, plural, namespaced = KINDS[k]
    p = prefix
    if namespaced and namespace:
        p += f"/namespaces/{namespace}"
    p += f"/{plural}"
    if name:
        if namespaced and not namespace:
            raise ToolError("namespace is required to get a namespaced object")
        p += f"/{name}"
    return p


def trim(obj: dict[str, Any]) -> dict[str, Any]:
    md = obj.get("metadata", {})
    out: dict[str, Any] = {"kind": obj.get("kind"), "metadata": {
        k: md.get(k) for k in ("name", "namespace", "labels", "creationTimestamp", "ownerReferences",
                               "generation", "deletionTimestamp") if md.get(k) is not None}}
    ann = {k: v for k, v in (md.get("annotations") or {}).items()
           if "last-applied" not in k and len(str(v)) < 500}
    if ann:
        out["metadata"]["annotations"] = ann
    for key in ("spec", "status", "data", "involvedObject", "regarding", "reason", "note", "message", "type",
                "eventTime", "lastTimestamp", "count", "usage", "containers", "timestamp", "window"):
        if key in obj:
            out[key] = obj[key]
    if out.get("kind") == "ConfigMap" and isinstance(out.get("data"), dict):
        out["data"] = {k: (v if len(v) < 4000 else v[:4000] + "…[truncated]") for k, v in out["data"].items()}
    spec = out.get("spec")
    if isinstance(spec, dict) and "template" in spec:  # keep pod templates readable
        tpl = spec["template"].get("spec", {})
        spec["template"] = {"metadata": {"labels": spec["template"].get("metadata", {}).get("labels"),
                                         "annotations": spec["template"].get("metadata", {}).get("annotations")},
                            "spec": {k: tpl.get(k) for k in ("containers", "initContainers", "volumes",
                                                             "nodeSelector", "tolerations", "affinity",
                                                             "serviceAccountName") if tpl.get(k)}}
    return out


async def k8s_list(ctx: ToolContext, kind: str, namespace: str | None, label_selector: str | None,
                   field_selector: str | None) -> object:
    data = await _get(ctx, _path(kind, namespace),
                      {"labelSelector": label_selector, "fieldSelector": field_selector, "limit": 200})
    items = data.get("items", [])
    return {"count": len(items), "items": [trim(x) for x in items]}


async def k8s_get(ctx: ToolContext, kind: str, namespace: str | None, name: str) -> object:
    return trim(await _get(ctx, _path(kind, namespace, name)))


async def k8s_events(ctx: ToolContext, namespace: str | None, involved_object: str | None,
                     since_minutes: int | None) -> object:
    from datetime import timedelta

    from . import parse_time

    data = await _get(ctx, _path("event", namespace), {"limit": 500})
    cutoff = ctx.now() - timedelta(minutes=since_minutes or 60)
    out = []
    for e in data.get("items", []):
        ts = e.get("eventTime") or (e.get("deprecatedLastTimestamp") or e.get("metadata", {}).get("creationTimestamp"))
        try:
            if ts and parse_time(ts, ctx.now()) < cutoff:
                continue
        except ToolError:
            pass
        reg = e.get("regarding", {})
        if involved_object and involved_object not in (reg.get("name") or ""):
            continue
        out.append({"time": ts, "type": e.get("type"), "reason": e.get("reason"),
                    "object": f"{reg.get('kind')}/{reg.get('namespace')}/{reg.get('name')}",
                    "note": e.get("note"), "count": (e.get("series") or {}).get("count") or e.get("deprecatedCount")})
    out.sort(key=lambda x: x["time"] or "")
    return out[-300:]


async def k8s_pod_logs(ctx: ToolContext, namespace: str, pod: str, container: str | None, previous: bool | None,
                       tail_lines: int, since_seconds: int | None) -> object:
    tail = max(1, min(tail_lines, 500))
    return await _get(ctx, f"/api/v1/namespaces/{namespace}/pods/{pod}/log",
                      {"container": container, "previous": "true" if previous else None, "tailLines": tail,
                       "sinceSeconds": since_seconds, "timestamps": "true"}, text=True)


async def k8s_rollout_history(ctx: ToolContext, namespace: str, kind: str, name: str) -> object:
    kind = kind.lower()
    if kind == "deployment":
        dep = await _get(ctx, _path("deployment", namespace, name))
        sel = ",".join(f"{k}={v}" for k, v in dep["spec"]["selector"].get("matchLabels", {}).items())
        rs = await _get(ctx, _path("replicaset", namespace), {"labelSelector": sel})
        revs = []
        for r in rs.get("items", []):
            ann = r["metadata"].get("annotations", {})
            revs.append({"revision": int(ann.get("deployment.kubernetes.io/revision", 0)),
                         "replicaset": r["metadata"]["name"], "created": r["metadata"].get("creationTimestamp"),
                         "images": [c.get("image") for c in r["spec"]["template"]["spec"].get("containers", [])],
                         "change_cause": ann.get("kubernetes.io/change-cause"),
                         "replicas": r.get("status", {}).get("replicas")})
        return sorted(revs, key=lambda x: x["revision"])
    if kind == "statefulset":
        sts = await _get(ctx, _path("statefulset", namespace, name))
        sel = ",".join(f"{k}={v}" for k, v in sts["spec"]["selector"].get("matchLabels", {}).items())
        crs = await _get(ctx, _path("controllerrevision", namespace), {"labelSelector": sel})
        revs = []
        for c in crs.get("items", []):
            tpl = (c.get("data") or {}).get("spec", {}).get("template", {}).get("spec", {})
            revs.append({"revision": c.get("revision"), "name": c["metadata"]["name"],
                         "created": c["metadata"].get("creationTimestamp"),
                         "images": [x.get("image") for x in tpl.get("containers", [])]})
        return {"current": sts.get("status", {}).get("currentRevision"),
                "update": sts.get("status", {}).get("updateRevision"),
                "revisions": sorted(revs, key=lambda x: x["revision"] or 0)}
    raise ToolError("kind must be deployment or statefulset")


TOOLS = [
    Tool("k8s_list",
         "List Kubernetes objects of an allowlisted kind (pod, deployment, statefulset, node, service, "
         "endpointslice, pvc, hpa, configmap (expense/monitoring only), podmetrics, prometheusrule, ...). "
         "Secrets are never readable. managedFields and last-applied annotations are removed.",
         {"kind": s("Kind, singular, e.g. pod, deployment, podmetrics"),
          "namespace": ns("Namespace; null = all namespaces (or cluster-scoped kinds)"),
          "label_selector": ns("e.g. app=backend"), "field_selector": ns("e.g. status.phase!=Running")},
         k8s_list),
    Tool("k8s_get", "Get one Kubernetes object (spec essentials, status, conditions).",
         {"kind": s("Kind, singular"), "namespace": ns("Namespace; null for cluster-scoped kinds"),
          "name": s("Object name")},
         k8s_get),
    Tool("k8s_events", "Kubernetes events (events.k8s.io), oldest first, filtered by time and object name.",
         {"namespace": ns("Namespace; null = all"), "involved_object": ns("Substring of the object name"),
          "since_minutes": ni("Look back this many minutes; null = 60")},
         k8s_events),
    Tool("k8s_pod_logs",
         "A pod's container logs (tail, at most 500 lines). previous=true reads the crashed container's last run.",
         {"namespace": s("Namespace"), "pod": s("Pod name"), "container": ns("Container; null = the only one"),
          "previous": nb("Logs of the previous (crashed) container"), "tail_lines": i("Lines from the end, <= 500"),
          "since_seconds": ni("Only lines newer than this; null = no limit")},
         k8s_pod_logs),
    Tool("k8s_rollout_history",
         "Revisions of a deployment (ReplicaSets) or statefulset (ControllerRevisions): images, change-cause, time.",
         {"namespace": s("Namespace"), "kind": s("deployment or statefulset"), "name": s("Name")},
         k8s_rollout_history),
]
