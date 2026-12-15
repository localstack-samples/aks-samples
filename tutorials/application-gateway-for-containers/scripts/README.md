## Application Gateway for Containers on AKS, with TLS and a web application firewall

[Application Gateway for Containers](https://learn.microsoft.com/azure/application-gateway/for-containers/overview) is Azure's application load balancer for workloads in AKS. You configure it from Kubernetes with Gateway API or Ingress resources, and the ALB Controller, which runs in the cluster, turns them into Azure resources: the Application Gateway for Containers itself, its frontends, its association with a subnet, and the security policies that attach a WAF policy.

This tutorial enables the [ALB Controller add-on](https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-deploy-application-gateway-for-containers-alb-controller-addon) on an AKS cluster (or the [LocalStack for Azure](https://docs.localstack.cloud/azure/) emulator), lets the controller create an Application Gateway for Containers, and exposes an echo server through a `Gateway` with an HTTP and an HTTPS listener. It then attaches a [WAF policy](https://learn.microsoft.com/azure/application-gateway/for-containers/how-to-waf-gateway-api) to the route and sends requests to the frontend's FQDN: normal requests reach the echo server, and attacks get `403 Access Forbidden`.

> **Running on LocalStack?** Install the [lstk CLI](https://docs.localstack.cloud/aws/developer-tools/running-localstack/lstk/) and run `lstk az start-interception` to route Azure CLI calls to the emulator. See [Run against LocalStack](../../../README.md#run-against-localstack) for the full setup. On the emulator, the ALB Controller is emulated and the frontend's traffic goes through [Envoy Gateway](https://gateway.envoyproxy.io/) in the cluster; the frontend's address answers on Linux hosts, not on macOS.

## Prerequisites

- An AKS cluster reachable through `kubectl`, created with [scripts/01-user-assigned-managed-identity.sh](../../../scripts/01-user-assigned-managed-identity.sh). The values in [00-variables.sh](00-variables.sh) (cluster `local-aks-test`, resource group `local-rg`, virtual network `local-vnet-test`, location `westeurope`) must match the cluster the script creates; edit them if you changed the script's `prefix`, `suffix`, or `location`. That cluster already meets the add-on's requirements: Azure CNI Overlay, the OIDC issuer, workload identity, and the Managed Gateway API.
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) (`az`). `01-enable-alb-add-on.sh` installs or upgrades the `aks-preview` extension, which carries the `--enable-application-load-balancer` flag.
- On real Azure, permission to register the `ManagedGatewayAPIPreview` and `ApplicationLoadBalancerPreview` preview features of `Microsoft.ContainerService` on the subscription. `01-enable-alb-add-on.sh` registers them when they are not registered yet, together with the `Microsoft.Network`, `Microsoft.NetworkFunction` and `Microsoft.ServiceNetworking` resource providers.
- [kubectl](https://kubernetes.io/docs/tasks/tools/) configured for the cluster.
- `openssl` for the self-signed certificate of the HTTPS listener, and `curl` for the traffic checks.

## Architecture

The add-on runs the ALB Controller in `kube-system`. The controller reads the `ApplicationLoadBalancer`, the `Gateway` and the `WebApplicationFirewallPolicy`, and creates the Azure resources behind them:

```mermaid
%%{init: {'themeVariables': {'clusterBkg': 'transparent', 'clusterBorder': '#8c8c8c'}}}%%
flowchart LR
    client(["curl to the frontend FQDN"])

    subgraph azure["Azure"]
        subgraph mcrg["node resource group"]
            agc["Application Gateway for Containers<br/>frontend, association, security policy"]
            identity["managed identity<br/>applicationloadbalancer-local-aks-test"]
        end
        subgraph rg["resource group local-rg"]
            subnet["subnet AppGwForContainersSubnet<br/>delegated to trafficControllers"]
            waf["WAF policy<br/>Default Rule Set 2.1 + custom rule"]
        end
    end

    subgraph aks["AKS cluster"]
        controller["ALB Controller<br/>kube-system"]
        subgraph ns["namespace agc-tutorial"]
            alb["ApplicationLoadBalancer"]
            gw["Gateway<br/>HTTP and HTTPS listeners"]
            route["HTTPRoute"]
            wafpolicy["WebApplicationFirewallPolicy"]
            svc["echoserver<br/>Service and Deployment"]
        end
    end

    controller -.->|"uses"| identity
    alb -.->|"read by"| controller
    controller -.->|"creates"| agc
    agc -.->|"associated with"| subnet
    agc -.->|"enforces"| waf
    wafpolicy -.->|"attaches to"| route
    route -.->|"attached to"| gw
    client -->|"HTTP / HTTPS"| agc
    agc -->|"routes per HTTPRoute"| svc
```

## How it works

Run the numbered scripts in order. Each one sources [00-variables.sh](00-variables.sh) and is idempotent, so it can be re-run safely.

| Script | What it does | Expected result |
| --- | --- | --- |
| `00-variables.sh` | Shared variables: the cluster, its virtual network and the new subnet, the add-on's identity and preview features, the echo server, the Gateway and the WAF policy. Sourced by every script, never run directly. | Variables defined. |
| `01-enable-alb-add-on.sh` | Registers the preview features and resource providers on real Azure, enables the add-on (`az aks update --enable-application-load-balancer`), merges the cluster credentials into `kubeconfig`, and waits for the `azure-alb-external` `GatewayClass`. | The `GatewayClass` is `Accepted`, and the controller's `alb.networking.azure.io` CRDs are listed. |
| `02-create-alb-subnet.sh` | Creates the `AppGwForContainersSubnet` subnet in the cluster's virtual network, delegated to `Microsoft.ServiceNetworking/trafficControllers`, and grants the add-on's identity Network Contributor on it. | The delegated subnet is printed. |
| `03-deploy-echoserver.sh` | Creates a self-signed certificate and its TLS secret, then deploys the echo server, an `ApplicationLoadBalancer` on the subnet, a `Gateway` with HTTP and HTTPS listeners, and an `HTTPRoute`. | The controller deploys the Application Gateway for Containers, the `Gateway` is `Programmed`, and its frontend FQDN is printed. |
| `04-attach-waf-policy.sh` | Creates a WAF policy in Prevention mode with the Default Rule Set 2.1 and a custom rule that blocks the `x-block: yes` header, grants the add-on's identity Network Contributor on it, and attaches it to the `HTTPRoute` with a `WebApplicationFirewallPolicy`. | The `WebApplicationFirewallPolicy` is `Programmed`, and the security policy the controller created is printed. |
| `05-test-traffic.sh` | Resolves the frontend's FQDN and sends requests to it with `curl`. | HTTP and HTTPS return `200`; a path traversal attempt and a request with the `x-block` header return `403`. |
| `06-cleanup.sh` | Deletes the tutorial's namespace, waits for the controller to delete the Application Gateway for Containers, then deletes the WAF policy, the subnet and the role assignments. Pass `--disable-alb-add-on` to also turn off the add-on. | The tutorial's resources are gone. |

```bash
cd tutorials/application-gateway-for-containers/scripts
./01-enable-alb-add-on.sh
./02-create-alb-subnet.sh
./03-deploy-echoserver.sh
./04-attach-waf-policy.sh
./05-test-traffic.sh
# ./06-cleanup.sh                      # when finished
# ./06-cleanup.sh --disable-alb-add-on # also turn off the add-on
```

## Scripts

- `00-variables.sh`: Defines the variables every other script sources: the target cluster (`local-aks-test`), resource group (`local-rg`) and virtual network (`local-vnet-test`), the `AppGwForContainersSubnet` subnet (`10.242.3.0/24`, a `/24` because Application Gateway for Containers needs at least 250 free addresses), the add-on's identity `applicationloadbalancer-local-aks-test`, the two preview features, the `azure-alb-external` `GatewayClass`, the echo server, the `ApplicationLoadBalancer`, the `Gateway` and its TLS secret, and the WAF policy and its custom rule. It also defines `is_emulator`, which tells the emulator from real Azure by the Resource Manager endpoint of the active cloud.
- `01-enable-alb-add-on.sh`: Installs or upgrades the `aks-preview` extension. On real Azure it registers `ManagedGatewayAPIPreview` and `ApplicationLoadBalancerPreview` when they are not registered yet, and waits for them, then registers the `Microsoft.Network`, `Microsoft.NetworkFunction` and `Microsoft.ServiceNetworking` resource providers that the [add-on quickstart](https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-deploy-application-gateway-for-containers-alb-controller-addon) lists. The emulator has no feature registration, so the step is skipped there. It enables the add-on unless `ingressProfile.applicationLoadBalancer.enabled` is already `true`, checks that the add-on created its identity in the node resource group, merges the cluster credentials into `kubeconfig`, and waits until the controller has installed its CRDs and the `azure-alb-external` `GatewayClass` is `Accepted`.
- `02-create-alb-subnet.sh`: The add-on creates a delegated `aks-appgateway` subnet by itself only in an AKS-managed virtual network. The tutorial's cluster runs on its own virtual network, so this script creates `AppGwForContainersSubnet` there, delegated to `Microsoft.ServiceNetworking/trafficControllers`, and assigns the Network Contributor role on it to the add-on's identity, which gives the controller the `Microsoft.Network/virtualNetworks/subnets/join/action` permission it needs to associate the Application Gateway for Containers with the subnet.
- `03-deploy-echoserver.sh`: Creates the `agc-tutorial` namespace and a self-signed certificate for `agc-tutorial.example`, stored in the `listener-tls` TLS secret. It applies the echo server's `Deployment` and `ClusterIP` `Service`, an `ApplicationLoadBalancer` that names the subnet, which makes the controller create an Application Gateway for Containers (the ALB managed deployment strategy), a `Gateway` on the `azure-alb-external` class whose annotations name the `ApplicationLoadBalancer`, with an HTTP listener on port 80 and an HTTPS listener on port 443 that terminates TLS with the secret, and an `HTTPRoute` that sends every path to the echo server. It waits for the `ApplicationLoadBalancer`'s `Deployment` condition to reach the `Ready` reason (while Azure deploys, the condition is already `True` with the `InProgress` reason, and a new Application Gateway for Containers takes 7 to 30 minutes), then for the `Gateway`'s `Programmed` condition and the echo server, then prints the Application Gateway for Containers' resource ID and the frontend's FQDN.
- `04-attach-waf-policy.sh`: Creates the WAF policy with `az network application-gateway waf-policy create` and the Default Rule Set 2.1, the rule set Application Gateway for Containers runs, switches it from Detection to Prevention mode, and adds the `blockheader` custom rule with its match condition in the same call, since Azure refuses a custom rule without one. It assigns the Network Contributor role on the WAF policy to the add-on's identity: the controller needs `Microsoft.Network/applicationGatewayWebApplicationFirewallPolicies/join/action` on it, and without it the security policy fails with `LinkedAuthorizationFailed` and nothing is enforced. Then it applies a `WebApplicationFirewallPolicy` that targets the `HTTPRoute` and waits until it is `Programmed`.
- `05-test-traffic.sh`: Reads the frontend's FQDN from the `Gateway`'s status and resolves it. On Azure it resolves in public DNS. On the emulator it resolves through LocalStack's DNS server; when the machine does not use that server, the script reads the address that the emulated ALB Controller records on its copy of the `Gateway`, in the `localstack-agc` namespace. That address is a loopback address of the host, from the emulator's public IP range, so on macOS, which configures only `127.0.0.1`, the frontend does not answer. It sends the requests with `curl --resolve`, so the FQDN is still the host name and the TLS server name, and `--insecure`, because the certificate is self-signed. It checks that HTTP and HTTPS return `200`, that a path traversal attempt returns `403` with the body `Access Forbidden`, and that a request with the `x-block: yes` header returns `403`, then prints a full answer of the echo server.
- `06-cleanup.sh`: Deletes the `agc-tutorial` namespace and waits until the controller has deleted the Application Gateway for Containers it created, which releases the subnet. It then deletes the WAF policy, the subnet and the identity's role assignments on them. With `--disable-alb-add-on`, it also runs `az aks update --disable-application-load-balancer`, which removes the controller and its identity and keeps its CRDs and `GatewayClass`. On an Azure CNI Overlay cluster, such as the one `scripts/01-user-assigned-managed-identity.sh` creates, the controller leaves an `OverlayExtensionConfig` named `alb-overlay-extension-config-<hash>` in `kube-system`, and AKS refuses to disable the add-on while it exists, so the script deletes it first.

The Kubernetes manifests are defined inline in the scripts and filled in from the variables in `00-variables.sh`, so there are no separate YAML files.

## Resources

- [What is Application Gateway for Containers?](https://learn.microsoft.com/azure/application-gateway/for-containers/overview)
- [Quickstart: Deploy Application Gateway for Containers ALB Controller using the AKS add-on](https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-deploy-application-gateway-for-containers-alb-controller-addon)
- [Quickstart: Create Application Gateway for Containers managed by ALB Controller](https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-create-application-gateway-for-containers-managed-by-alb-controller)
- [SSL offloading with Application Gateway for Containers (Gateway API)](https://learn.microsoft.com/azure/application-gateway/for-containers/how-to-ssl-offloading-gateway-api)
- [Web Application Firewall on Application Gateway for Containers (Gateway API)](https://learn.microsoft.com/azure/application-gateway/for-containers/how-to-waf-gateway-api)
- [Application Gateway for Containers API specification for Kubernetes](https://learn.microsoft.com/azure/application-gateway/for-containers/api-specification-kubernetes)
