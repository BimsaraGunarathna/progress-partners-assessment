# Runbook: PodsNotReady

**Severity:** ticket — deliberately not a page

## Why this does not wake anyone

The Deployment runs 3 replicas behind a PodDisruptionBudget of `minAvailable: 2`. One pod
not-ready means reduced headroom, not an outage — the Service has already removed it and
traffic is being served by the others. If the loss of capacity were actually hurting
users, `ErrorBudgetBurnFast` or `LatencyObjectiveBreached` would fire, and those page.

Paging on this instead would mean waking someone for a condition the system is already
handling. That is how a team learns to ignore pages.

**Escalate to a page yourself** if: two or more pods are affected (the PDB is now at its
floor), or the count is climbing.

## Diagnose

```
kubectl -n checkout get pods -o wide
kubectl -n checkout describe pod <pod>          # Events at the bottom first
kubectl -n checkout logs <pod> --previous       # --previous is the one that crashed
```

| Symptom in `describe` | Cause | Fix |
|---|---|---|
| `Readiness probe failed: 503` | App reports itself not ready | Check `/readyz` and its dependencies |
| `CrashLoopBackOff` | Exiting on start | `logs --previous`; usually config or a missing secret |
| `OOMKilled` | Over the 128Mi limit | Raise the limit, or find the leak. Check whether it correlates with a deploy |
| `Pending`, `Insufficient cpu` | No node has room | Cluster autoscaler; check node group `max_size` |
| `ImagePullBackOff` | Registry or digest problem | Check ECR permissions and that the digest exists |
| `Failed to create pod sandbox` | Node-level problem | Cordon and drain the node |

## A note on the probes

If the pod is failing **liveness** rather than readiness, the kubelet is restarting it in
a loop. Liveness is defined here to depend on nothing but the process itself
([why](../adr/0006-observability-at-scale.md)), so a liveness failure means the process is
genuinely wedged — a deadlock or an exhausted goroutine pool. Take a goroutine dump before
you delete the pod, or the evidence dies with it.
