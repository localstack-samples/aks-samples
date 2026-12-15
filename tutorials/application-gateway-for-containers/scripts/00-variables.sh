# Shared variables for the Application Gateway for Containers tutorial.
#
# Source this file from every script with: source ./00-variables.sh
#
# The AKS cluster is created by scripts/01-user-assigned-managed-identity.sh;
# these values MUST match that script (prefix "local", suffix "test", location "westeurope") so the
# tutorial targets the cluster it creates instead of standing up its own. That cluster already meets
# the add-on's requirements: Azure CNI Overlay, the OIDC issuer, workload identity and the Managed
# Gateway API.
# https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-deploy-application-gateway-for-containers-alb-controller-addon

# Azure Kubernetes Service (AKS)
PREFIX="local"
SUFFIX="test"
AKS_NAME="${PREFIX}-aks-${SUFFIX}"
AKS_RESOURCE_GROUP_NAME="${PREFIX}-rg"
LOCATION="westeurope"

# The cluster's own virtual network. The add-on creates the aks-appgateway subnet only in an
# AKS-managed virtual network, so on this one the tutorial creates and delegates the subnet itself.
# Application Gateway for Containers needs at least 250 free addresses in it, hence a /24.
VIRTUAL_NETWORK_NAME="${PREFIX}-vnet-${SUFFIX}"
ALB_SUBNET_NAME="AppGwForContainersSubnet"
ALB_SUBNET_PREFIX="10.242.3.0/24"
ALB_SUBNET_DELEGATION="Microsoft.ServiceNetworking/trafficControllers"

# The identity the add-on creates in the node resource group for the ALB Controller
ALB_IDENTITY_NAME="applicationloadbalancer-${AKS_NAME}"

# The preview features the add-on needs on real Azure (the emulator has no feature registration)
AKS_FEATURES=("ManagedGatewayAPIPreview" "ApplicationLoadBalancerPreview")

# The resource providers Application Gateway for Containers needs on real Azure, besides
# Microsoft.ContainerService, which the preview feature registration refreshes
RESOURCE_PROVIDERS=("Microsoft.Network" "Microsoft.NetworkFunction" "Microsoft.ServiceNetworking")

# The GatewayClass the add-on installs
GATEWAY_CLASS_NAME="azure-alb-external"

# The echo server, its Application Gateway for Containers, its Gateway and its route
NAMESPACE="agc-tutorial"
DEPLOYMENT_NAME="echoserver"
SERVICE_NAME="echoserver"
SERVICE_PORT=80
CONTAINER_PORT=3000
CONTAINER_IMAGE="gcr.io/k8s-staging-ingressconformance/echoserver:v20221109-7ee2f3e"
APPLICATION_LOAD_BALANCER_NAME="alb-tutorial"
GATEWAY_NAME="gateway-tutorial"
HTTP_ROUTE_NAME="echoserver"
TLS_SECRET_NAME="listener-tls"
TLS_COMMON_NAME="agc-tutorial.example"

# The WAF policy and the WebApplicationFirewallPolicy that attaches it to the route
WAF_POLICY_NAME="${PREFIX}wafpolicy${SUFFIX}"
WAF_RULE_SET_TYPE="Microsoft_DefaultRuleSet"
WAF_RULE_SET_VERSION="2.1"
WAF_CUSTOM_RULE_NAME="blockheader"
WAF_CUSTOM_RULE_HEADER="x-block"
WAF_CUSTOM_RULE_VALUE="yes"
WEB_APPLICATION_FIREWALL_POLICY_NAME="waf-echoserver"

# Readiness polling. On Azure the ALB Controller takes about four minutes to be ready, and a new
# Application Gateway for Containers between 7 and 30 minutes.
TIMEOUT_SECONDS=2400
SLEEP=10

# How long each traffic check retries: on Azure the frontend's DNS name and the WAF policy take
# effect within a minute of being programmed, and a frontend that never answers fails sooner
TRAFFIC_TIMEOUT_SECONDS=600

# Whether the Azure CLI targets the LocalStack emulator rather than real Azure: the emulator answers
# the Resource Manager endpoint on localhost.
is_emulator() {
  local resource_manager_endpoint
  resource_manager_endpoint=$(az cloud show --query endpoints.resourceManager --output tsv --only-show-errors 2>/dev/null)
  [[ "$resource_manager_endpoint" == *localhost* || "$resource_manager_endpoint" == *localstack* ]]
}
