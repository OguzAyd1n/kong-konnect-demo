# Kong Konnect + Wallarm on AKS

A demo of a protected API on Azure Kubernetes Service. Terraform creates the cluster, ArgoCD deploys the workloads from this repository, Kong Gateway routes and rate-limits the traffic, and a Wallarm node blocks attacks before they reach Kong.

## Architecture

```mermaid
flowchart LR
    client([Client]) --> wallarm

    subgraph aks [AKS cluster]
        wallarm["Wallarm ingress node<br/>blocks attacks"] --> kong["Kong data plane<br/>routing, rate limit"]
        kong --> app["hello-world app"]
        argocd["ArgoCD"]
    end

    git[("This repository")] -. sync .-> argocd
    konnect["Kong Konnect<br/>control plane"] -. config .-> kong
    cloud["Wallarm Cloud"] -. rules .-> wallarm
```

- **One public entry point.** Only the Wallarm node has a public IP. Kong and the app are `ClusterIP` services, so nobody can go around the security layer.
- **Hybrid Kong.** The control plane runs in Konnect. The data plane runs in the cluster and is managed by Kong Operator.
- **GitOps.** ArgoCD applies `k8s-manifests/` and reverts manual changes in the cluster.

## Repository layout

| Path | Contents |
|---|---|
| `terraform/` | Resource group and a single-node AKS cluster |
| `argocd/application.yaml` | ArgoCD application that watches `k8s-manifests/` |
| `k8s-manifests/deployment.yaml` | hello-world deployment and service |
| `k8s-manifests/gateway-config.yaml` | Kong Gateway, linked to a Konnect control plane |
| `konnect/kong.yaml` | Kong service, `/hello` route and rate limit (decK) |
| `wallarm/values.yaml` | Helm values for the Wallarm ingress controller |
| `wallarm/ingress.yaml` | Ingress that sends traffic from Wallarm to Kong |

## Setup

You need an Azure subscription, a [Kong Konnect](https://konghq.com/products/kong-konnect) account and a [Wallarm](https://www.wallarm.com/) account, plus `az`, `terraform`, `kubectl`, `helm` and `deck`.

ArgoCD reads from GitHub, so fork the repository first. In your fork, change `repoURL` in `argocd/application.yaml`, and set the control plane ID in `k8s-manifests/gateway-config.yaml` to your own Konnect control plane.

**1. Create the cluster**

```bash
terraform -chdir=terraform init
terraform -chdir=terraform apply
az aks get-credentials -g kong-konnect-demo-rg -n kong-konnect-demo-aks
```

**2. Install Kong Operator and connect it to Konnect**

```bash
helm repo add kong https://charts.konghq.com
helm repo update
helm upgrade --install kong-operator kong/kong-operator -n kong-system \
  --create-namespace \
  --set image.tag=2.4 \
  --set env.ENABLE_CONTROLLER_KONNECT=true

kubectl create namespace kong
kubectl apply -f - <<EOF
kind: KonnectAPIAuthConfiguration
apiVersion: konnect.konghq.com/v1alpha1
metadata:
  name: konnect-api-auth
  namespace: kong
spec:
  type: token
  token: "$KONNECT_TOKEN"
  serverURL: $KONNECT_REGION.api.konghq.com
EOF
```

`KONNECT_REGION` is the region of your Konnect organization, for example `eu` or `us`.

**3. Install ArgoCD and deploy the workloads**

```bash
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl apply -f argocd/application.yaml
```

**4. Create the route in Konnect**

```bash
deck gateway apply konnect/kong.yaml \
  --konnect-addr "https://$KONNECT_REGION.api.konghq.com" \
  --konnect-token "$KONNECT_TOKEN" \
  --konnect-control-plane-name "<your control plane>"
```

**5. Install the Wallarm node**

```bash
kubectl create namespace wallarm
kubectl create secret generic wallarm-api-token -n wallarm \
  --from-literal=token="$WALLARM_TOKEN"

helm repo add wallarm https://charts.wallarm.com
helm repo update
helm install wallarm-node wallarm/wallarm-ingress --version 7.1.15 \
  -n wallarm -f wallarm/values.yaml
kubectl apply -f wallarm/ingress.yaml
```

The values file uses the Wallarm EU Cloud. For the US Cloud, change `host` to `us1.api.wallarm.com`.

## Check that it works

Take the external IP from `kubectl get svc -n wallarm`, then:

```bash
IP=<external IP>
HOST="Host: kong-demo.example.com"

# Normal request
curl -i -H "$HOST" "http://$IP/hello"

# SQL injection attempt
curl -i -H "$HOST" "http://$IP/hello?id=1%27%20OR%20%271%27=%271"

# Mode that NGINX really loaded
kubectl exec -n wallarm deploy/wallarm-node-wallarm-ingress-controller \
  -c wallarm-ingress -- grep -rh wallarm_mode /etc/nginx/
```

| Check | Expected result |
|---|---|
| Normal request | `200`, with a `Via: ... kong` header and `X-RateLimit-Limit-Minute: 10` |
| SQL injection attempt | `403` from Wallarm, and an entry under Attacks in the Wallarm Console |
| More than 10 requests in a minute | `429` from Kong |
| Loaded mode | `wallarm_mode block` for the Ingress |
| `kubectl patch svc hello-world -n kong -p '{"spec":{"type":"LoadBalancer"}}'` | ArgoCD sets the service back to `ClusterIP` |

A `403` comes from Wallarm and a `429` comes from Kong. Leave a pause between attack tests, or the rate limit will hide the result.

## Problems found along the way

- **The app was reachable without Kong.** The hello-world service was a `LoadBalancer` with its own public IP, so requests could skip the gateway. It is now a `ClusterIP`, and so is the Kong service.
- **A wrong indent failed silently.** `type: ClusterIP` was nested under `ports`, so it had no effect. ArgoCD can only protect fields that are declared correctly in Git.
- **The WAF was running but switched off.** The Ingress used the annotation prefix of the community NGINX controller. The F5-based Wallarm chart reads `nginx.org/` and ignores the old prefix without an error, so NGINX kept `wallarm_mode off`. Checking the loaded NGINX config showed it.
- **Requests were inspected twice.** Wallarm first ran as a sidecar and then also as an ingress node. The sidecar was removed, which leaves one enforcement point.

## Secrets

No tokens are stored in this repository. The Konnect and Wallarm tokens are created in the cluster by hand, as shown above. To manage them through Git as well, encrypt them first, for example with [Sealed Secrets](https://github.com/bitnami/sealed-secrets).

## Clean up

```bash
terraform -chdir=terraform destroy
```

## Status

The demo ran on AKS in August 2026. With Wallarm as a sidecar, SQL injection, path traversal and XSS requests returned `403` while normal requests returned `200`. The Azure environment has since been removed to avoid cost.

The current manifests pass schema validation, but the corrected Wallarm annotation, the internal Kong service, the ArgoCD application and the decK file have not been run on a new cluster yet.
