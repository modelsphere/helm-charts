import base64
import json
import shutil
import subprocess
from pathlib import Path

import pytest

WORKFLOWS = frozenset(("ti2vid_two_stages", "msr_two_stages", "dfr_high_quality", "dfr_msr"))

yaml = pytest.importorskip("yaml")
pytestmark = pytest.mark.skipif(not shutil.which("helm"), reason="requires Helm")
CHART = Path(__file__).resolve().parents[1]


def template(values):
    return subprocess.run(
        ["helm", "template", "movie", str(CHART), "-n", "video", "-f", "-"],
        input=json.dumps(values),
        text=True,
        capture_output=True,
        check=False,
    )


def resources(values):
    result = template(values)
    assert result.returncode == 0, result.stderr
    return {
        (doc["kind"], doc["metadata"]["name"]): doc
        for doc in yaml.safe_load_all(result.stdout)
    }


def route_map(docs):
    router = docs["Deployment", "movie-router"]["spec"]["template"]["spec"][
        "containers"
    ][0]
    mapping = next(
        e["value"] for e in router["env"] if e["name"] == "PHANMOVIE_ROUTER_POOLS"
    )
    return json.loads(mapping)


def test_each_workflow_routes_to_a_ready_deployment_and_pairs_by_pod_ip():
    docs = resources({})
    router_pod = docs["Deployment", "movie-router"]["spec"]["template"]["spec"]
    version = yaml.safe_load((CHART / "Chart.yaml").read_text())["appVersion"]
    assert router_pod["containers"][0]["image"] == f"4pdosc/phanmovie-router:{version}"
    assert router_pod["containers"][0]["resources"]["limits"]["memory"] == "1Gi"
    assert "priorityClassName" not in router_pod
    routes = route_map(docs)
    assert routes.keys() == WORKFLOWS
    assert docs["PersistentVolumeClaim", "movie-output"]["spec"]["accessModes"] == [
        "ReadWriteMany"
    ]
    assert not any(kind == "StatefulSet" for kind, name in docs)
    for pool, urls in routes.items():
        name = "movie-" + pool.replace("_", "-")
        workload = docs["Deployment", name]["spec"]
        assert ("Service", name + "-pods") not in docs
        api = docs["Service", name]["spec"]
        assert urls == [f"http://{name}:8000"]
        assert api["ports"] == [{"name": "http", "port": 8000, "targetPort": "http"}]
        assert api["selector"] == workload["selector"]["matchLabels"] == {
            "app.kubernetes.io/name": "phanmovie",
            "app.kubernetes.io/instance": "movie",
            "app.kubernetes.io/component": "pool",
            "phanmovie.io/pool": pool,
        }
        labels = workload["template"]["metadata"]["labels"]
        assert api["selector"].items() <= labels.items()
        assert labels["app"] == "movie-phanmovie"
        assert labels["app.kubernetes.io/version"] == version
        assert labels["app.kubernetes.io/managed-by"] == "Helm"
        assert workload["strategy"] == {
            "type": "RollingUpdate", "rollingUpdate": {"maxSurge": 0, "maxUnavailable": 1}
        }
        assert workload["progressDeadlineSeconds"] == 7200
        assert workload["replicas"] == 1

        pod = workload["template"]["spec"]
        assert "schedulerName" not in pod and "priorityClassName" not in pod
        server, executor = pod["containers"]
        assert server["image"] == f"4pdosc/phanmovie-server:{version}"
        assert executor["image"] == f"4pdosc/phanmovie-executor:{version}"
        assert server["args"] == ["service"] and executor["args"] == ["executor"]
        assert all("lifecycle" not in container for container in pod["containers"])
        assert pod["terminationGracePeriodSeconds"] == 60
        assert server["readinessProbe"]["httpGet"]["path"] == "/readyz"
        assert executor["startupProbe"]["exec"] == executor["readinessProbe"]["exec"]
        assert executor["resources"]["limits"]["nvidia.com/gpu"] == 2
        server_env = {e["name"]: e for e in server["env"]}
        executor_env = {e["name"]: e for e in executor["env"]}
        assert "PHANMOVIE_EXECUTOR_URL" not in server_env
        assert server_env.pop("POD_IP")["valueFrom"]["fieldRef"]["fieldPath"] == "status.podIP"
        assert executor_env["PHANMOVIE_GPU_IDS"]["value"] == "0,1"
        assert executor_env["PHANMOVIE_RETENTION_HOURS"]["value"] == "24"
        assert executor_env["PHANMOVIE_EXECUTION_MODE"]["value"] == "dual_gpu_shared_dev"
        assert server_env == executor_env
        assert server_env["PHANMOVIE_POOL"]["value"] == pool
        for key in ("PHANMOVIE_DATABASE_URL", "PHANMOVIE_INTERNAL_TOKEN"):
            assert server_env[key]["valueFrom"]["secretKeyRef"] == {
                "name": "movie-db",
                "key": "url" if key == "PHANMOVIE_DATABASE_URL" else key,
            }
        volumes = {v["name"]: v for v in pod["volumes"]}
        assert volumes["output"]["persistentVolumeClaim"]["claimName"] == "movie-output"
        assert volumes["models"]["hostPath"] == {
            "path": "/data/models",
            "type": "Directory",
        }
        for mount in server["volumeMounts"]:
            assert mount in executor["volumeMounts"]


@pytest.mark.parametrize("extra_env", [
    [],
    [{"name": "PHANMOVIE_RETENTION_HOURS", "value": "72"}],
    [{"name": "PHANMOVIE_RETENTION_HOURS", "valueFrom": {
        "configMapKeyRef": {"name": "retention", "key": "hours"}
    }}],
])
def test_retention_can_be_overridden_without_duplicate_env_entries(extra_env):
    docs = resources({"runtime": {"retentionHours": 48, "extraEnv": extra_env}})
    pod = docs["Deployment", "movie-msr-two-stages"]["spec"]["template"]["spec"]
    expected = extra_env or [{"name": "PHANMOVIE_RETENTION_HOURS", "value": "48"}]
    for container in pod["containers"]:
        assert [e for e in container["env"] if e["name"] == "PHANMOVIE_RETENTION_HOURS"] == expected


def test_custom_download_origin_on_every_server():
    expected = "https://video.example.org/media"
    docs = resources({"server": {"config": {"publicBaseUrl": expected}}})
    for pool in route_map(docs):
        name = "movie-" + pool.replace("_", "-")
        pod = docs["Deployment", name]["spec"]["template"]["spec"]
        server, executor = pod["containers"]
        key = "PHANMOVIE_PUBLIC_BASE_URL"
        assert [e["value"] for e in server["env"] if e["name"] == key] == [expected]
        assert all(e["name"] != key for e in executor["env"])


def test_pre_stop_budget_can_be_overridden_or_disabled_per_pool():
    docs = resources({"pools": {
        "ti2vid_two_stages": {"preStopDrainSeconds": 15},
        "msr_two_stages": {"preStopDrainSeconds": 0},
    }})
    for name, seconds, enabled in [("ti2vid-two-stages", 15, True), ("msr-two-stages", 30, False)]:
        pod = docs["Deployment", "movie-" + name]["spec"]["template"]["spec"]
        assert pod["terminationGracePeriodSeconds"] == seconds + 30
        server, executor = pod["containers"]
        assert "lifecycle" not in server
        assert ("lifecycle" in executor) == enabled
        for container in pod["containers"]:
            assert next(e["value"] for e in container["env"] if e["name"] == "PHANMOVIE_DRAIN_SECONDS") == str(seconds)


def test_dedicated_text_gpu_is_rejected():
    result = template({"pools": {"ti2vid_two_stages": {"dedicatedTextGpu": True}}})
    assert result.returncode != 0
    assert "dedicatedTextGpu" in result.stderr


def test_single_pool_with_existing_storage_and_monitoring():
    pool = "msr_two_stages"
    docs = resources(
        {
            "pools": {k: 2 if k == pool else 0 for k in WORKFLOWS},
            "runtime": {"existingSecret": "credentials", "referenceWorkflow": pool},
            "sharedStorage": {"existingClaim": "results"},
            "models": {"existingClaim": "weights"},
            "serviceMonitor": {"enabled": True},
            "router": {
                "service": {"type": "NodePort", "port": 9090, "nodePort": 30880}
            },
        }
    )
    name = "movie-msr-two-stages"
    assert route_map(docs) == {pool: [f"http://{name}:8000"]}
    assert {n for kind, n in docs if kind == "Deployment"} == {name, "movie-router"}
    assert not any(kind == "PersistentVolumeClaim" for kind, _ in docs)
    workload = docs["Deployment", name]["spec"]
    assert workload["replicas"] == 2
    pod = workload["template"]["spec"]
    claims = {
        v["name"]: v["persistentVolumeClaim"]
        for v in pod["volumes"]
        if "persistentVolumeClaim" in v
    }
    assert claims == {
        "models": {"claimName": "weights", "readOnly": True},
        "output": {"claimName": "results"},
    }
    env = {e["name"]: e for e in pod["containers"][0]["env"]}
    assert (
        env["PHANMOVIE_INTERNAL_TOKEN"]["valueFrom"]["secretKeyRef"]["name"]
        == "credentials"
    )
    assert env["POD_IP"]["valueFrom"]["fieldRef"]["fieldPath"] == "status.podIP"
    assert docs["Service", "movie-router"]["spec"]["ports"][0]["nodePort"] == 30880
    labels = docs["ServiceMonitor", "movie"]["spec"]["selector"]["matchLabels"]
    monitored = [
        n
        for (k, n), d in docs.items()
        if k == "Service" and labels.items() <= d["metadata"]["labels"].items()
    ]
    assert monitored == [name]
    assert "scrapeTimeout" not in docs["ServiceMonitor", "movie"]["spec"]["endpoints"][0]


def test_custom_scheduling_and_monitoring():
    docs = resources({
        "router": {"priorityClassName": "frontend"},
        "executor": {"schedulerName": "gpu-scheduler", "priorityClassName": "batch",
                     "nodeSelector": {"accelerator": "gpu"}},
        "serviceMonitor": {"enabled": True, "scrapeTimeout": "10s"},
    })
    pod = docs["Deployment", "movie-msr-two-stages"]["spec"]["template"]["spec"]
    assert pod["schedulerName"] == "gpu-scheduler"
    assert pod["priorityClassName"] == "batch"
    assert pod["nodeSelector"] == {"accelerator": "gpu"}
    assert docs["Deployment", "movie-router"]["spec"]["template"]["spec"]["priorityClassName"] == "frontend"
    assert docs["ServiceMonitor", "movie"]["spec"]["endpoints"][0]["scrapeTimeout"] == "10s"


def test_enhancer_credentials_are_scoped_to_the_server():
    old_env = [
        {"name": "PHANMOVIE_PREPARE_WORKERS", "value": "3"},
        {"name": "PHANMOVIE_ENHANCER_MODEL", "value": "old-model"},
        {"name": "PHANMOVIE_ENHANCER_TIMEOUT_S", "value": "180"},
        {"name": "PHANMOVIE_ENHANCER_API_KEY", "valueFrom": {"secretKeyRef": {"name": "old", "key": "key"}}},
    ]
    config = {
        "PHANMOVIE_ENHANCER_MODEL": {"value": "example-model"},
        "PHANMOVIE_ENHANCER_TIMEOUT_S": {"value": "60"},
        "PHANMOVIE_ENHANCER_BASE_URL": {"value": "https://enhancer.example.org/v1"},
        "PHANMOVIE_ENHANCER_API_KEY": {"valueFrom": {"secretKeyRef": {
            "name": "enhancer", "key": "key"}}},
    }
    docs = resources({"runtime": {"extraEnv": old_env}, "server": {"enhancerEnv": config}})
    for workflow in WORKFLOWS:
        pool = workflow.replace("_", "-")
        server, executor = docs["Deployment", "movie-" + pool]["spec"]["template"]["spec"]["containers"]
        env = {e["name"]: e for e in server["env"]}
        assert len(env) == len(server["env"])
        for key, spec in config.items():
            assert env[key] == {"name": key, **spec}
        assert "PHANMOVIE_ENHANCER_EXTERNAL_FIRST" not in env
        assert old_env[0] in server["env"] and old_env[0] in executor["env"]
        assert not any(e["name"].startswith("PHANMOVIE_ENHANCER_") for e in executor["env"])


def test_pool_switch_and_replica_count_control_different_resources():
    pool = "ti2vid_two_stages"
    name = "movie-ti2vid-two-stages"
    pools = {k: {"enabled": False} for k in WORKFLOWS}
    pools[pool] = {"enabled": True, "replicaCount": 0}
    stopped = resources({"pools": pools})
    assert route_map(stopped) == {pool: [f"http://{name}:8000"]}
    assert ("Service", name) in stopped and ("Service", name + "-pods") not in stopped
    assert stopped["Deployment", name]["spec"]["replicas"] == 0
    assert not any("dfr-msr" in resource_name for _, resource_name in stopped)

    pools[pool]["replicaCount"] = 2
    running = resources({"pools": pools})
    legacy = resources({"pools": {k: 2 if k == pool else 0 for k in WORKFLOWS}})
    assert running == legacy
    assert running["Deployment", "movie-router"] == stopped["Deployment", "movie-router"]


def test_per_pool_weights_are_applied_to_both_containers_and_other_pools_inherit():
    docs = resources({
        "models": {"existingClaim": "shared-weights", "root": "global-model"},
        "pools": {
            "dfr_msr": {"models": {
                "existingClaim": "", "hostPath": "/cache/ref", "mountPath": "/weights",
                "root": "ref-model", "msrLora": "ref/lora.safetensors",
            }},
        },
    })
    for pool in WORKFLOWS:
        pod = docs["Deployment", "movie-" + pool.replace("_", "-")]["spec"]["template"]["spec"]
        volume = next(v for v in pod["volumes"] if v["name"] == "models")
        if pool == "dfr_msr":
            assert volume["hostPath"] == {"path": "/cache/ref", "type": "Directory"}
            mount, root, lora = "/weights", "ref-model", "ref/lora.safetensors"
        else:
            assert volume["persistentVolumeClaim"] == {"claimName": "shared-weights", "readOnly": True}
            mount, root = "/mnt/models", "global-model"
            lora = "LTX-2.5-Multiple-Subject-Reference/LTX-2.5-Licon-MSR-V2.safetensors"
        for container in pod["containers"]:
            assert {"name": "models", "mountPath": mount, "readOnly": True} in container["volumeMounts"]
            env = {e["name"]: e.get("value") for e in container["env"]}
            assert env["PHANMOVIE_MODEL_ROOT"] == f"{mount}/{root}"
            assert env["PHANMOVIE_MSR_LORA"] == f"{mount}/{lora}"


def assert_rejected(values, expected):
    result = template(values)
    assert result.returncode != 0, values
    # Helm reports schema locations as dotted paths or JSON pointers.
    error = result.stderr
    assert "not valid against metaschema" not in error, error
    assert expected in error or expected in error.replace("/", ".").replace("~1", "/"), error


@pytest.mark.parametrize(("values", "expected"), [
    ({"pools": dict.fromkeys(WORKFLOWS, 0)}, "at least one workflow in pools must be enabled"),
    ({"pools": {k: {"enabled": False} for k in WORKFLOWS}}, "at least one workflow in pools must be enabled"),
    ({"pools": {"dfr_msr": {"enabled": "false"}}}, "pools.dfr_msr.enabled"),
    ({"pools": {"dfr_msr": {"replicaCount": -1}}}, "pools.dfr_msr.replicaCount"),
    ({"pools": {"dfr_msr": {"replicas": 2}}}, "replicas"),
    ({"pools": {"other": 1}}, "other"),
    ({"executor": {"resources": {"limits": {"nvidia.com/gpu": 1}}}}, "executor.resources.limits.nvidia.com/gpu"),
    ({"router": {"image": {"repository": ""}}}, "router.image.repository"),
    ({"server": {"image": {"repository": "example.org/api:old"}}}, "server.image.repository"),
    ({"executor": {"image": {"tag": "bad/tag"}}}, "executor.image.tag"),
    ({"executor": {"image": {"pullPolicy": "Sometimes"}}}, "executor.image.pullPolicy"),
])
def test_invalid_deployment_is_rejected(values, expected):
    assert_rejected(values, expected)


@pytest.mark.parametrize("gpus", ["", "2", 2])
def test_paired_gpu_count_accepts_string_and_integer(gpus):
    docs = resources({"model": {"gpus": gpus}})
    pod = docs["Deployment", "movie-dfr-msr"]["spec"]["template"]["spec"]
    assert pod["containers"][1]["resources"]["limits"]["nvidia.com/gpu"] == 2


@pytest.mark.parametrize("role", ["server", "executor"])
def test_retention_override_is_shared_only(role):
    extra = [{"name": "PHANMOVIE_RETENTION_HOURS", "value": "48"}]
    assert_rejected({role: {"extraEnv": extra}}, f"duplicate {role}.extraEnv entry PHANMOVIE_RETENTION_HOURS")


def test_enhancer_names_are_checked_on_the_server_only():
    key = "PHANMOVIE_ENHANCER_MODEL"
    extra = [{"name": key, "value": "other"}]
    server = {"enhancerEnv": {key: {"value": "server-model"}}}
    docs = resources({"server": server, "router": {"extraEnv": extra}})
    pod = docs["Deployment", "movie-router"]["spec"]["template"]["spec"]
    assert extra[0] in pod["containers"][0]["env"]
    assert_rejected({"server": {**server, "extraEnv": extra}}, f"duplicate server.extraEnv entry {key}")


def test_collector_inherits_global_scheduling_without_pool_overrides():
    common = {"nodeSelector": {"zone": "east"}, "schedulerName": "batch", "runtimeClassName": "shared",
              "tolerations": [{"key": "dedicated", "operator": "Exists"}], "priorityClassName": "normal"}
    docs = resources({**common, "imagePullSecrets": [{"name": "pull"}],
                      "accessLog": {"mode": "collect", "nodeSelector": {"role": "logs"}},
                      "router": {"runtimeClassName": "proxy"},
                      "executor": {"nodeSelector": {"role": "gpu"}, "runtimeClassName": "gpu"}})
    for name, overrides in [("router", {"runtimeClassName": "proxy"}),
                            ("access-collector", {"nodeSelector": {"role": "logs"}}),
                            ("dfr-msr", {"nodeSelector": {"role": "gpu"}, "runtimeClassName": "gpu"})]:
        pod = docs["Deployment", "movie-" + name]["spec"]["template"]["spec"]
        assert {k: pod[k] for k in common} == {**common, **overrides}
        assert pod["imagePullSecrets"] == [{"name": "pull"}]


def test_legacy_offline_image_overrides_apply_to_every_deployment():
    images = {role: f"registry.example.org:5000/video/{role}:local"
              for role in ("router", "server", "executor")}
    docs = resources({"images": images, "imagePullPolicy": "Never",
                      "accessLog": {"mode": "collect"}})
    for (kind, _), doc in docs.items():
        if kind != "Deployment":
            continue
        for container in doc["spec"]["template"]["spec"]["containers"]:
            role = "server" if container["name"] == "collector" else container["name"]
            assert container["image"] == images[role]
            assert container["imagePullPolicy"] == "Never"


def test_access_log_migration_and_collector_ownership():
    modes = {mode: resources({"accessLog": {"mode": mode}})
             for mode in ("legacy", "shard", "collect")}
    collector_key = "Deployment", "movie-access-collector"
    assert collector_key not in modes["legacy"] and collector_key not in modes["shard"]
    collector = modes["collect"][collector_key]["spec"]
    assert collector["replicas"] == 1 and collector["strategy"]["type"] == "Recreate"
    pod = collector["template"]["spec"]
    assert pod["volumes"] == [{"name": "output", "persistentVolumeClaim": {"claimName": "movie-output"}}]
    assert pod["containers"][0]["args"] == ["collect-access-log"]
    pool = "Deployment", "movie-msr-two-stages"
    assert modes["shard"][pool] == modes["collect"][pool]
    for mode, docs in modes.items():
        for container in docs[pool]["spec"]["template"]["spec"]["containers"]:
            fields = {e["name"]: e["valueFrom"]["fieldRef"]["fieldPath"] for e in container["env"]
                      if e["name"].startswith("PHANMOVIE_ACCESS_LOG_POD_")}
            assert fields == ({} if mode == "legacy" else {
                "PHANMOVIE_ACCESS_LOG_POD_UID": "metadata.uid",
                "PHANMOVIE_ACCESS_LOG_POD_NAME": "metadata.name",
            })


@pytest.mark.parametrize("bounds", [
    {"minReplicas": 3},
    {"jobSLO": {"minReplicas": 2, "maxReplicas": 1}},
    {"minReplicas": 2, "jobSLO": {"minReplicas": 1}},
    {"jobSLO": {"maxReplicas": 3}},
])
def test_invalid_autoscaling_bounds_are_rejected(bounds):
    result = template({
        "serviceMonitor": {"enabled": True},
        "autoscaling": {"provider": "JobSLO", "decisionURL": "http://decision:80"},
        "pools": {"msr_two_stages": {"autoscaling": {"enabled": True, **bounds}}},
    })
    assert result.returncode != 0
    assert "msr_two_stages:" in result.stderr


def test_autoscaling_targets_only_the_enabled_pool_and_leaves_replicas_to_scaler():
    pool = "msr_two_stages"
    name = "movie-msr-two-stages"
    docs = resources({
        "serviceMonitor": {"enabled": True},
        "autoscaling": {"prometheusURL": "http://prometheus:9090"},
        "pools": {pool: {"autoscaling": {"enabled": True, "readyJobsPerReplica": 3}}},
    })
    assert [n for kind, n in docs if kind == "LLMScaler"] == [name]
    assert not any(kind == "JobSLORequirement" for kind, _ in docs)
    assert "replicas" not in docs["Deployment", name]["spec"]
    assert docs["Deployment", "movie-ti2vid-two-stages"]["spec"]["replicas"] == 1
    spec = docs["LLMScaler", name]["spec"]
    assert spec["targetRef"] == {"apiVersion": "apps/v1", "kind": "Deployment", "name": name}
    assert spec["metricProvider"] == "Prometheus"
    assert (spec["minReplicas"], spec["maxReplicas"]) == (1, 2)
    assert spec["scaleDown"] == {"behavior": "None", "stabilizationWindowSeconds": 300}
    queue, hold = spec["metrics"]
    selector = f'namespace="video",service="{name}",pool="{pool}"'
    assert f"max(phanmovie_pool_ready_jobs{{{selector}}})" in queue["query"]
    assert f'kube_deployment_status_replicas_ready{{namespace="video",deployment="{name}"}}' in queue["query"]
    assert queue["target"] == "3"
    assert hold["query"] == f"max(phanmovie_pool_executing_jobs{{{selector}}}) > bool 0"
    assert hold["target"] == "1"


def test_autoscaling_disabled_by_default_and_rejects_missing_monitor():
    assert not any(kind == "LLMScaler" for kind, _ in resources({}))
    values = {"pools": {"msr_two_stages": {"autoscaling": {"enabled": True}}}}
    result = template(values)
    assert result.returncode != 0
    assert "autoscaling requires serviceMonitor.enabled" in result.stderr


@pytest.mark.skipif(not shutil.which("promtool"), reason="requires Prometheus promtool")
def test_jobslo_queue_query(tmp_path):
    pool = "msr_two_stages"
    name = "movie-msr-two-stages"
    settings = {"enabled": True, "maxDepth": 1, "maxReplicas": 200, "jobSLO": {"maxReplicas": 5}}
    values = {
        "serviceMonitor": {"enabled": True},
        "autoscaling": {"provider": "JobSLO", "decisionURL": "http://decision:80"},
        "pools": {pool: {"autoscaling": settings}},
    }
    query = resources(values)["JobSLORequirement", name]["spec"]["queue"]["promql"]
    settings["maxDepth"] = 3
    deeper = resources(values)["JobSLORequirement", name]["spec"]["queue"]["promql"]
    settings["jobSLO"]["holdWhileExecuting"] = False
    direct = resources(values)["JobSLORequirement", name]["spec"]["queue"]["promql"]
    labels = f'namespace="video",service="{name}",pool="{pool}"'
    other_pool = 'namespace="video",service="movie-ti2vid-two-stages",pool="ti2vid_two_stages"'

    def series(metric, labels, value):
        return {"series": f"{metric}{{{labels}}}", "values": str(value)}

    tests = []
    # A missing series is omitted entirely. Expected values are queue depths sent to decision-gen.
    cases = [
        # ready jobs, executing jobs, desired pods, ready pods, depths at targets 1 and 3
        (1, 1, 1, None, 2, 3),      # expand when one more job arrives during execution
        (0, 1, 2, None, 2, 6),      # protect a long-running job
        (0, 0, 2, None, 0, 0),      # empty, eligible for scale-down after stabilization
        (3, 0, 1, None, 3, 3),      # backlog without running jobs
        (None, 0, 2, None, 2, 6),   # partial or complete loss of job metrics
        (0, None, 1, None, 1, 3),
        (5, None, 2, None, 5, 6),   # a visible backlog can still trigger scale-up
        (None, 3, 1, None, 3, 3),
        (None, None, 2, None, 2, 6),
        (0, 1, 3, 2, 3, 9),         # prefer desired capacity during a rollout
        (0, 1, None, 2, 2, 6),      # retain available capacity
        (None, None, None, 2, 2, 6),
        (0, 1, None, 0, 1, 1),      # no ready Pods, but a job is still running
        (0, 1, None, None, 1, 1),   # one running job must not request the maximum
        (0, 0, None, None, 0, 0),   # both job gauges confirm idle
        (4, None, None, None, 4, 4),
        (None, 0, None, None, None, None),  # missing data cannot establish idle
        (None, None, None, None, None, None),
        (None, None, None, 0, None, None),
    ]
    for ready, executing, replicas, ready_replicas, depth, deeper_depth in cases:
        inputs = [
            series("phanmovie_pool_ready_jobs", other_pool, 99),
            series("kube_deployment_status_replicas_ready", 'namespace="other",deployment="movie-msr-two-stages"', 99),
        ]
        for metric, value in (("ready", ready), ("executing", executing)):
            if value is not None:
                for pod in ("a", "b"):
                    inputs.append(series(f"phanmovie_pool_{metric}_jobs", f'{labels},pod="{pod}"', value))
        deployment = f'namespace="video",deployment="{name}"'
        if replicas is not None:
            inputs.append(series("kube_deployment_spec_replicas", deployment, replicas))
        if ready_replicas is not None:
            inputs.append(series("kube_deployment_status_replicas_ready", deployment, ready_replicas))
        observed = [v for v in (ready, executing) if v is not None]
        tests.append({
            "name": f"ready={ready}, executing={executing}, desired={replicas}, ready replicas={ready_replicas}",
            "input_series": inputs,
            "promql_expr_test": [
                {"expr": direct, "eval_time": "0m",
                 "exp_samples": [{"labels": "{}", "value": sum(observed)}] if observed else []},
            ] + [
                {"expr": expr, "eval_time": "0m",
                 "exp_samples": [{"labels": "{}", "value": expected}] if expected is not None else []}
                for expr, expected in ((query, depth), (deeper, deeper_depth))
            ],
        })
    suite = tmp_path / "queue.yml"
    suite.write_text(yaml.safe_dump({"tests": tests}))
    subprocess.run(["promtool", "test", "rules", str(suite)], check=True)


EXAMPLES = CHART / "examples"


def test_jobslo_can_use_capacity_guard_or_direct_queue():
    values = yaml.safe_load((EXAMPLES / "autoscaling.yaml").read_text())
    name = "movie-ti2vid-two-stages"
    docs = resources(values)
    assert [n for kind, n in docs if kind == "LLMScaler"] == [name]
    assert [n for kind, n in docs if kind == "JobSLORequirement"] == [name]
    scaler = docs["LLMScaler", name]["spec"]
    slo = docs["JobSLORequirement", name]["spec"]
    assert scaler["targetRef"]["name"] == slo["serviceId"] == name
    assert scaler["serverAddress"] == values["scaler"]["serverAddress"]
    assert scaler["customProvider"] == {"namespace": "video", "serviceId": name, "path": "/decisions"}
    assert scaler["metricProvider"] == "Custom"
    assert slo["maximumDeployment"]["value"] == scaler["maxReplicas"] == 3
    query = slo["queue"]["promql"]
    assert "kube_deployment_spec_replicas" in query
    assert "kube_deployment_status_replicas_ready" in query and "or vector(3)" not in query
    values["pools"]["ti2vid_two_stages"]["sloRequirement"]["queue"]["holdWhileExecuting"] = False
    query = resources(values)["JobSLORequirement", name]["spec"]["queue"]["promql"]
    assert "kube_deployment_spec_replicas" not in query
    assert "phanmovie_pool_ready_jobs" in query and "phanmovie_pool_executing_jobs" in query


@pytest.mark.parametrize("provider", ["JobSLO", "Prometheus"])
def test_scaling_requires_configured_endpoint_and_positive_minimum(provider):
    values = {"serviceMonitor": {"enabled": True}, "autoscaling": {"provider": provider},
              "pools": {"dfr_msr": {"autoscaling": {"enabled": True}}}}
    key = "decisionURL" if provider == "JobSLO" else "prometheusURL"
    result = template(values)
    assert result.returncode and key in result.stderr
    values["autoscaling"][key] = "http://metrics:9090"
    values["pools"]["dfr_msr"]["autoscaling"]["minReplicas"] = 0
    assert_rejected(values, "minReplicas")


def test_model_route_matches_router_and_download_url():
    assert not any(k in {"ModelRoute", "JobSLORequirement", "ServiceMonitor"} for k, _ in resources({}))
    values = yaml.safe_load((EXAMPLES / "modelroute.yaml").read_text())
    values["router"] = {"service": {"port": 8181}}
    docs = resources(values)
    route = docs["ModelRoute", "phanmovie"]
    assert route["apiVersion"] == "routing.modelsphere.dev/v1alpha1"
    assert route["spec"]["discovery"] == {"service": "video/movie-router", "port": 8181}
    nginx = route["spec"]["nginx"]
    assert nginx["service"] == values["modelRoute"]["nginx"]["service"]
    assert nginx["outputConfigMap"] == values["modelRoute"]["nginx"]["outputConfigMap"]
    env = docs["Deployment", "movie-dfr-msr"]["spec"]["template"]["spec"]["containers"][0]["env"]
    url = next(v["value"] for v in env if v["name"] == "PHANMOVIE_PUBLIC_BASE_URL")
    assert url == "https://video.example.org/" + nginx["route"]
    for key in ("service", "outputConfigMap"):
        for invalid in ("", "missing-namespace"):
            values["modelRoute"]["nginx"][key] = invalid
            assert_rejected(values, key)
        values["modelRoute"]["nginx"][key] = nginx[key]


def test_release_lint_override_keeps_default_resources():
    override = "modelRoute.nginx.outputConfigMap=lint/openresty-conf"
    subprocess.run(["helm", "lint", str(CHART), "--set", override], check=True)
    assert resources({"modelRoute": {"nginx": {"outputConfigMap": "lint/openresty-conf"}}}) == resources({})


@pytest.mark.parametrize("key", ["service", "outputConfigMap", "typo"])
def test_nested_gateway_rejects_invalid_values(key):
    result = template({"modelRoute": {"nginx": {key: "missing-namespace"}}})
    assert result.returncode != 0 and key in result.stderr


@pytest.mark.parametrize(("values", "expected"), [
    ({"database": {"url": "http://localhost/old"}}, "database.url"),
    ({"database": {"existingSecret": "other-db", "existingSecretKey": ""}}, "database.existingSecretKey"),
    ({"database": {"existingSecret": "movie-token"}}, "database.existingSecret conflicts"),
    ({"database": {"create": False}}, "database.create=false requires database.existingSecret"),
    ({"database": {"fromSecret": {"host": "other/path"}}}, "database.fromSecret.host"),
    ({"database": {"fromSecret": {"name": ""}}}, "password Secret name and namespace"),
    ({"runtime": {"existingSecret": "movie-db"}}, "runtime.existingSecret must not reference"),
    ({"runtime": {"databaseUrl": "postgresql://localhost/old"}}, "databaseUrl"),
    *[({role: {"extraEnv": [{"name": "PHANMOVIE_DATABASE_URL", "value": "old"}]}}, f"{role}.extraEnv.0.name")
      for role in ("runtime", "server", "executor", "router")],
    ({"sharedStorage": {"create": False}}, "sharedStorage.create=false requires sharedStorage.existingClaim"),
    ({"model": {"gpus": 4}}, "model.gpus"),
    ({"router": {"replicacount": 2}}, "replicacount"),
    ({"router": {"enabled": False}}, "router.enabled=false requires one enabled pool"),
    ({"server": {"enabled": False}}, "server.enabled=false requires router.poolUrls"),
    ({"sloRequirement": {"enabled": True}}, "autoscaling requires serviceMonitor.enabled"),
    ({"scaler": {"enabled": True, "maxReplicas": 2, "minReplicas": 3}}, "minReplicas must not exceed maxReplicas"),
    ({"serviceMonitor": {"enabled": True}, "scaler": {"enabled": True, "maxReplicas": 2},
      "sloRequirement": {"enabled": True, "maxReplicas": 3}}, "SLO bounds must fit the scaler bounds"),
    ({"serviceMonitor": {"enabled": True}, "scaler": {"enabled": True},
      "pools": {"dfr_msr": {"autoscaling": {"enabled": True}}}}, "do not mix autoscaling with scaler"),
    ({"modelRoute": {"enabled": True, "url": "https://video.example.org/other",
                     "nginx": {"service": "gateway/entry", "outputConfigMap": "gateway/routes"}}},
     "modelRoute.url must end in /movie"),
])
def test_invalid_configuration_fails_before_install(values, expected):
    assert_rejected(values, expected)


def test_cnpg_offline_render_never_supplies_placeholder_credentials():
    docs = resources({})
    assert not any(kind == "Secret" for kind, _ in docs)
    database, = [obj for (kind, _), obj in docs.items() if kind == "Database"]
    assert database["apiVersion"] == "postgresql.cnpg.io/v1"
    assert database["metadata"]["namespace"] == "middleware"
    assert database["spec"]["databaseReclaimPolicy"] == "retain"
    other_ns = subprocess.check_output(
        ["helm", "template", "movie", str(CHART), "-n", "other",
         "--show-only", "templates/database.yaml"], text=True
    )
    assert yaml.safe_load(other_ns)["spec"]["name"] != database["spec"]["name"]
    assert resources({})["Database", database["metadata"]["name"]] == database


def test_existing_cnpg_database_and_separate_token():
    docs = resources({
        "database": {"fromSecret": {"database": "video", "cluster": "movies"}},
        "runtime": {"existingSecret": "credentials"},
    })
    assert not any(kind == "Database" for kind, _ in docs)
    for key, doc in docs.items():
        if key[0] != "Deployment" or key[1] == "movie-router":
            continue
        for container in doc["spec"]["template"]["spec"]["containers"]:
            env = {e["name"]: e.get("valueFrom", {}).get("secretKeyRef") for e in container["env"]}
            assert env["PHANMOVIE_DATABASE_URL"] == {"name": "movie-db", "key": "url"}
            assert env["PHANMOVIE_INTERNAL_TOKEN"] == {
                "name": "credentials", "key": "PHANMOVIE_INTERNAL_TOKEN"
            }


def test_standalone_router_has_no_cluster_or_storage_dependency():
    urls = {"ti2vid_two_stages": ["http://remote:8000"]}
    docs = resources({
        "server": {"enabled": False},
        "router": {"poolUrls": urls, "replicas": 2},
        "accessLog": {"mode": "collect"},
    })
    assert set(docs) == {("Deployment", "movie-router"), ("Service", "movie-router")}
    assert docs["Deployment", "movie-router"]["spec"]["replicas"] == 2
    assert route_map(docs) == urls


def test_monitor_and_custom_scaler_per_pool():
    docs = resources({
        "serviceMonitor": {"enabled": True, "path": "/custom", "namespace": "monitoring",
                           "metricRelabelings": [{"action": "drop", "regex": "tmp.*"}]},
        "scaler": {"enabled": True, "retryPeriodSeconds": 13},
        "sloRequirement": {"enabled": True, "queue": {"promql": "sum(waiting{__SCOPE__})"}},
        "pools": {"dfr_msr": {"sloRequirement": {"maxReplicas": 2}}},
    })
    monitor = docs["ServiceMonitor", "movie"]
    assert monitor["metadata"]["namespace"] == "monitoring"
    assert monitor["spec"]["namespaceSelector"]["matchNames"] == ["video"]
    endpoint, = monitor["spec"]["endpoints"]
    assert endpoint["path"] == "/custom" and endpoint["metricRelabelings"][0]["action"] == "drop"
    for pool in WORKFLOWS:
        name = "movie-" + pool.replace("_", "-")
        scaler = docs["LLMScaler", name]["spec"]
        assert scaler["metricProvider"] == "Custom"
        assert scaler["customProvider"] == {"namespace": "video", "serviceId": name, "path": "/decisions"}
        assert scaler["retryPeriodSeconds"] == 13 and scaler["targetRef"]["name"] == name
        slo = docs["JobSLORequirement", name]["spec"]
        assert slo["queue"]["promql"] == f'sum(waiting{{namespace="video",service="{name}",pool="{pool}"}})'
        if pool == "dfr_msr":
            assert slo["maximumDeployment"]["value"] == 2
        else:
            assert "maximumDeployment" not in slo


def test_model_storage_precedence_and_names():
    docs = resources({
        "fullnameOverride": "film",
        "model": {"localPath": "/data/shared"},
        "pools": {"dfr_msr": {"models": {"hostPath": "/data/specific"}},
                  "msr_two_stages": {"models": {"existingClaim": "models"}}},
    })
    for pool, path in (("dfr-msr", "/data/specific"), ("dfr-high-quality", "/data/shared"),
                       ("msr-two-stages", None)):
        pod = docs["Deployment", "film-" + pool]["spec"]["template"]["spec"]
        volume = next(v for v in pod["volumes"] if v["name"] == "models")
        if path:
            assert volume["hostPath"]["path"] == path
        else:
            assert volume["persistentVolumeClaim"]["claimName"] == "models"
            assert "hostPath" not in volume


@pytest.mark.parametrize("extra", [[], ["--api-versions", "postgresql.cnpg.io/v1/Database"]])
def test_offline_discovery_cannot_supply_cnpg_credentials(extra):
    result = subprocess.run(
        ["helm", "template", "movie", str(CHART), "--api-versions", "v1/Secret", *extra],
        text=True, capture_output=True, check=True,
    )
    docs = list(yaml.safe_load_all(result.stdout))
    assert any(d["kind"] == "Database" for d in docs)
    assert not any(d["kind"] == "Secret" for d in docs)


def test_gitops_can_use_preprovisioned_secrets_with_partial_api_discovery():
    values = {
        "database": {"existingSecret": "my-db"},
        "runtime": {"existingSecret": "my-token"},
        "modelRoute": {"enabled": True, "nginx": {"service": "gateway/video", "outputConfigMap": "gateway/routes"}},
    }
    args = ["helm", "template", "movie", str(CHART), "--api-versions", "v1/Secret", "-f", "-"]
    result = subprocess.run(args, input=json.dumps(values), capture_output=True, text=True, check=True)
    docs = list(yaml.safe_load_all(result.stdout))
    assert any(d["kind"] == "ModelRoute" for d in docs)
    assert not any(d["kind"] in ("Database", "Secret") for d in docs)
    pools = [d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] != "movie-router"]
    assert len(pools) == len(WORKFLOWS)
    for pool in pools:
        for container in pool["spec"]["template"]["spec"]["containers"]:
            env = {e["name"]: e for e in container["env"]}
            assert env["PHANMOVIE_DATABASE_URL"]["valueFrom"]["secretKeyRef"]["name"] == "my-db"
            assert env["PHANMOVIE_INTERNAL_TOKEN"]["valueFrom"]["secretKeyRef"]["name"] == "my-token"

    values["strictClusterChecks"] = True
    result = subprocess.run(args, input=json.dumps(values), capture_output=True, text=True)
    assert result.returncode and "does not serve the selected ModelRoute API group" in result.stderr


@pytest.mark.parametrize(("database", "message"), [
    ("", "CloudNativePG Database CRD"),
    ("existing", "requires a CloudNativePG cluster"),
])
def test_strict_cluster_checks_require_cnpg(database, message):
    result = subprocess.run(
        ["helm", "template", "movie", str(CHART), "--set", "strictClusterChecks=true",
         "--set-string", f"database.fromSecret.database={database}"],
        text=True, capture_output=True, check=False,
    )
    assert result.returncode and message in result.stderr


@pytest.mark.parametrize(("database", "db_name", "key", "token_name"), [
    ({"url": "postgresql://db/video", "existingSecret": "ignored"}, "movie-db", "url", "movie-db"),
    ({"existingSecret": "pg"}, "pg", "url", "movie-token"),
    ({"existingSecret": "pg", "existingSecretKey": "dsn", "create": False}, "pg", "dsn", "movie-token"),
])
def test_external_postgres_skips_cnpg_and_keeps_a_shared_token(database, db_name, key, token_name):
    result = subprocess.run(
        ["helm", "template", "movie", str(CHART), "-n", "video", "--api-versions", "v1/Secret", "-f", "-"],
        input=json.dumps({"database": database}), capture_output=True, text=True, check=True,
    )
    docs = list(yaml.safe_load_all(result.stdout))
    assert not any(d["kind"] == "Database" for d in docs)
    secret, = [d for d in docs if d["kind"] == "Secret"]
    assert secret["metadata"]["name"] == token_name
    data = secret["data"]
    assert len(base64.b64decode(data["PHANMOVIE_INTERNAL_TOKEN"])) == 64
    if "url" in database:
        assert base64.b64decode(data["url"]).decode() == database["url"]
        assert database["url"] not in result.stdout
    else:
        assert "url" not in data
    checked = 0
    for d in docs:
        if d["kind"] != "Deployment" or d["metadata"]["name"] == "movie-router":
            continue
        for container in d["spec"]["template"]["spec"]["containers"]:
            env = {e["name"]: e.get("valueFrom", {}).get("secretKeyRef") for e in container["env"]}
            assert env["PHANMOVIE_DATABASE_URL"] == {"name": db_name, "key": key}
            assert env["PHANMOVIE_INTERNAL_TOKEN"] == {"name": token_name, "key": "PHANMOVIE_INTERNAL_TOKEN"}
            checked += 1
    assert checked == 8


def test_existing_runtime_secret_can_supply_both_keys_when_explicitly_selected():
    docs = resources({
        "runtime": {"existingSecret": "legacy"},
        "database": {"existingSecret": "legacy", "existingSecretKey": "PHANMOVIE_DATABASE_URL"},
    })
    assert not any(kind in ("Secret", "Database") for kind, _ in docs)
    for c in docs["Deployment", "movie-dfr-msr"]["spec"]["template"]["spec"]["containers"]:
        refs = {e["name"]: e.get("valueFrom", {}).get("secretKeyRef") for e in c["env"]}
        for key in ("PHANMOVIE_DATABASE_URL", "PHANMOVIE_INTERNAL_TOKEN"):
            assert refs[key] == {"name": "legacy", "key": key}


def test_url_change_triggers_a_rollout_without_exposing_the_dsn():
    def revision(url):
        docs = resources({"database": {"url": url}, "runtime": {"existingSecret": "token"}})
        assert set(docs["Secret", "movie-db"]["data"]) == {"url"}
        metadata = docs["Deployment", "movie-dfr-msr"]["spec"]["template"]["metadata"]
        return metadata["annotations"]["phanmovie.io/database"]

    assert revision("postgresql://db/one") != revision("postgresql://db/two")


def test_single_pool_with_standalone_postgres():
    overrides = {
        "models": {"hostPath": "/custom/models"},
        "executor": {"nodeSelector": {"example.org/gpu": "yes"}},
        "imagePullSecrets": [{"name": "pull-images"}],
        "database": {"standalone": {
            "storageClass": "block", "size": "16Gi",
            "nodeSelector": {"example.org/database": "yes"},
            "image": {"repository": "registry.example.org/postgres"},
        }},
    }
    result = subprocess.run(
        ["helm", "template", "movie", str(CHART), "-n", "video", "--api-versions", "v1/Secret",
         "-f", str(CHART / "examples/single-pool.yaml"),
         "-f", str(CHART / "examples/standalone.yaml"), "-f", "-"],
        input=json.dumps(overrides), capture_output=True, text=True, check=True,
    )
    docs = {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(result.stdout)}
    assert not any(kind == "Database" for kind, _ in docs)
    assert set(route_map(docs)) == {"ti2vid_two_stages"}
    output = docs["PersistentVolumeClaim", "movie-output"]["spec"]
    assert output["resources"]["requests"]["storage"] == "50Gi"
    pg = docs["StatefulSet", "movie-postgres"]["spec"]
    service = docs["Service", pg["serviceName"]]["spec"]
    assert service["selector"] == pg["selector"]["matchLabels"]
    assert service["clusterIP"] == "None" and pg["replicas"] == 1
    claim = pg["volumeClaimTemplates"][0]["spec"]
    assert claim["accessModes"] == ["ReadWriteOnce"] and claim["storageClassName"] == "block"
    assert claim["resources"]["requests"]["storage"] == "16Gi"
    spec = pg["template"]["spec"]
    assert spec["nodeSelector"] == {"example.org/database": "yes"}
    assert spec["imagePullSecrets"] == overrides["imagePullSecrets"]
    assert spec["containers"][0]["image"] == "registry.example.org/postgres:16-bookworm"
    auth = docs["Secret", "movie-postgres-auth"]
    assert auth["metadata"]["annotations"]["helm.sh/resource-policy"] == "keep"
    assert all(v["secret"]["secretName"] == "movie-postgres-auth" for v in spec["volumes"])
    password = base64.b64decode(auth["data"]["app-password"]).decode()
    assert len(password) == 48 and auth["data"]["app-password"] != auth["data"]["admin-password"]
    db = docs["Secret", "movie-db"]["data"]
    assert set(db) == {"url", "PHANMOVIE_INTERNAL_TOKEN"}
    assert base64.b64decode(db["url"]).decode() == f"postgresql://phanmovie:{password}@movie-postgres:5432/phanmovie"
    pool = docs["Deployment", "movie-ti2vid-two-stages"]["spec"]["template"]["spec"]
    models = next(v for v in pool["volumes"] if v["name"] == "models")
    assert models["hostPath"]["path"] == "/custom/models"
    for container in pool["containers"]:
        settings = {e["name"]: e.get("value") for e in container["env"]}
        assert settings["PHANMOVIE_MODEL_ROOT"] == "/mnt/models"
        assert settings["PHANMOVIE_TRANSFORMER"] == "diffusion_models/Phai-M1-22b-dev-transformer-bf16.safetensors"
    assert pool["nodeSelector"] == overrides["executor"]["nodeSelector"]
    assert pool["containers"][1]["resources"]["limits"]["nvidia.com/gpu"] == 2
    for container in pool["containers"] + pool["initContainers"]:
        env = {v["name"]: v for v in container["env"]}
        assert env["PHANMOVIE_DATABASE_URL"]["valueFrom"]["secretKeyRef"] == {"name": "movie-db", "key": "url"}
    assert "movie-postgres-auth" not in json.dumps(pool)
    assert password not in result.stdout


@pytest.mark.parametrize("conflict", [
    {"url": "postgresql://db/existing"},
    {"existingSecret": "external-db"},
    {"create": False},
])
def test_standalone_rejects_conflicting_database_sources(conflict):
    result = template({"database": {"standalone": {"enabled": True}, **conflict}})
    assert result.returncode != 0 and "database.standalone.enabled requires" in result.stderr


def test_router_only_rejects_standalone_database():
    result = template({
        "database": {"standalone": {"enabled": True}},
        "server": {"enabled": False},
        "router": {"poolUrls": {"ti2vid_two_stages": ["http://video:8000"]}},
    })
    assert result.returncode != 0 and "database.standalone.enabled requires server.enabled=true" in result.stderr
