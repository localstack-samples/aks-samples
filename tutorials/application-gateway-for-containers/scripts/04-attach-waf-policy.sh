#!/bin/bash

# Step 4: protect the echo server's route with a web application firewall. The script creates a WAF
# policy in Prevention mode with the Default Rule Set 2.1, which Application Gateway for Containers
# runs, and a custom rule that blocks requests carrying a header. Then a WebApplicationFirewallPolicy
# attaches it to the HTTPRoute, and the ALB Controller creates the security policy that links the
# Application Gateway for Containers to the WAF policy. Idempotent: what already exists is reused.
# https://learn.microsoft.com/azure/application-gateway/for-containers/how-to-waf-gateway-api

# Variables
source ./00-variables.sh

# Make sure the route exists (step 3)
if ! kubectl get httproute $HTTP_ROUTE_NAME -n $NAMESPACE &>/dev/null; then
  echo "The [$HTTP_ROUTE_NAME] HTTP route does not exist in the [$NAMESPACE] namespace"
  echo "Run ./03-deploy-echoserver.sh first"
  exit 1
fi

# Create the WAF policy if it does not already exist
echo "Checking if the [$WAF_POLICY_NAME] WAF policy exists in the [$AKS_RESOURCE_GROUP_NAME] resource group..."
WAF_POLICY_ID=$(az network application-gateway waf-policy show \
  --name $WAF_POLICY_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query id \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $WAF_POLICY_ID ]]; then
  echo "The [$WAF_POLICY_NAME] WAF policy already exists in the [$AKS_RESOURCE_GROUP_NAME] resource group"
else
  echo "Creating the [$WAF_POLICY_NAME] WAF policy with the [$WAF_RULE_SET_TYPE $WAF_RULE_SET_VERSION] managed rule set..."
  WAF_POLICY_ID=$(az network application-gateway waf-policy create \
    --name $WAF_POLICY_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --location $LOCATION \
    --type $WAF_RULE_SET_TYPE \
    --version $WAF_RULE_SET_VERSION \
    --query id \
    --output tsv \
    --only-show-errors)

  if [[ $? == 0 && -n $WAF_POLICY_ID ]]; then
    echo "The [$WAF_POLICY_NAME] WAF policy was successfully created"
  else
    echo "Failed to create the [$WAF_POLICY_NAME] WAF policy"
    exit 1
  fi
fi

# A new WAF policy runs in Detection mode, which only logs what it would block: switch it to Prevention
echo "Enabling the [$WAF_POLICY_NAME] WAF policy in Prevention mode..."
az network application-gateway waf-policy policy-setting update \
  --policy-name $WAF_POLICY_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --state Enabled \
  --mode Prevention \
  --request-body-check true \
  --only-show-errors 1>/dev/null

if [[ $? == 0 ]]; then
  echo "The [$WAF_POLICY_NAME] WAF policy is enabled in Prevention mode"
else
  echo "Failed to enable the [$WAF_POLICY_NAME] WAF policy in Prevention mode"
  exit 1
fi

# Add a custom rule that blocks the requests carrying the header, if it does not already exist
CUSTOM_RULE=$(az network application-gateway waf-policy custom-rule show \
  --policy-name $WAF_POLICY_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --name $WAF_CUSTOM_RULE_NAME \
  --query name \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $CUSTOM_RULE ]]; then
  echo "The [$WAF_CUSTOM_RULE_NAME] custom rule already exists in the [$WAF_POLICY_NAME] WAF policy"
else
  echo "Adding the [$WAF_CUSTOM_RULE_NAME] custom rule, which blocks requests with the [$WAF_CUSTOM_RULE_HEADER: $WAF_CUSTOM_RULE_VALUE] header..."
  az network application-gateway waf-policy custom-rule create \
    --policy-name $WAF_POLICY_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --name $WAF_CUSTOM_RULE_NAME \
    --priority 10 \
    --rule-type MatchRule \
    --action Block \
    --only-show-errors 1>/dev/null

  if [[ $? != 0 ]]; then
    echo "Failed to create the [$WAF_CUSTOM_RULE_NAME] custom rule"
    exit 1
  fi

  az network application-gateway waf-policy custom-rule match-condition add \
    --policy-name $WAF_POLICY_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --name $WAF_CUSTOM_RULE_NAME \
    --match-variables "RequestHeaders.$WAF_CUSTOM_RULE_HEADER" \
    --operator Equal \
    --values $WAF_CUSTOM_RULE_VALUE \
    --only-show-errors 1>/dev/null

  if [[ $? == 0 ]]; then
    echo "The [$WAF_CUSTOM_RULE_NAME] custom rule was successfully added"
  else
    echo "Failed to add the match condition of the [$WAF_CUSTOM_RULE_NAME] custom rule"
    exit 1
  fi
fi

# The ALB Controller links the WAF policy to the Application Gateway for Containers, which takes
# Microsoft.Network/applicationGatewayWebApplicationFirewallPolicies/join/action on the policy.
# Without it the security policy fails with LinkedAuthorizationFailed and nothing is enforced:
# Network Contributor on the WAF policy grants it.
NODE_RESOURCE_GROUP=$(az aks show \
  --name $AKS_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query nodeResourceGroup \
  --output tsv \
  --only-show-errors)

ALB_IDENTITY_PRINCIPAL_ID=$(az identity show \
  --name $ALB_IDENTITY_NAME \
  --resource-group "$NODE_RESOURCE_GROUP" \
  --query principalId \
  --output tsv \
  --only-show-errors)

ROLE_ASSIGNMENT_ID=$(az role assignment list \
  --assignee $ALB_IDENTITY_PRINCIPAL_ID \
  --role "Network Contributor" \
  --scope $WAF_POLICY_ID \
  --query '[0].id' \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $ROLE_ASSIGNMENT_ID ]]; then
  echo "The [$ALB_IDENTITY_NAME] managed identity already has the Network Contributor role on the [$WAF_POLICY_NAME] WAF policy"
else
  echo "Assigning the Network Contributor role on the [$WAF_POLICY_NAME] WAF policy to the [$ALB_IDENTITY_NAME] managed identity..."
  az role assignment create \
    --assignee-object-id $ALB_IDENTITY_PRINCIPAL_ID \
    --assignee-principal-type ServicePrincipal \
    --role "Network Contributor" \
    --scope $WAF_POLICY_ID \
    --only-show-errors 1>/dev/null

  if [[ $? == 0 ]]; then
    echo "The Network Contributor role was successfully assigned to the [$ALB_IDENTITY_NAME] managed identity"
  else
    echo "Failed to assign the Network Contributor role to the [$ALB_IDENTITY_NAME] managed identity"
    exit 1
  fi
fi

# Attach the WAF policy to the route
echo "Attaching the [$WAF_POLICY_NAME] WAF policy to the [$HTTP_ROUTE_NAME] HTTP route..."
cat <<EOF | kubectl apply -n $NAMESPACE -f -
apiVersion: alb.networking.azure.io/v1
kind: WebApplicationFirewallPolicy
metadata:
  name: $WEB_APPLICATION_FIREWALL_POLICY_NAME
spec:
  targetRef:
    group: gateway.networking.k8s.io
    kind: HTTPRoute
    name: $HTTP_ROUTE_NAME
    namespace: $NAMESPACE
  webApplicationFirewall:
    id: $WAF_POLICY_ID
EOF

if [[ $? != 0 ]]; then
  echo "Failed to apply the [$WEB_APPLICATION_FIREWALL_POLICY_NAME] WebApplicationFirewallPolicy"
  exit 1
fi

# On Azure the role assignment can take a minute or two to apply, and the controller retries the
# security policy until it does
echo "Waiting for the [$WEB_APPLICATION_FIREWALL_POLICY_NAME] WebApplicationFirewallPolicy to be programmed..."
kubectl wait -n $NAMESPACE --for=condition=Programmed \
  webapplicationfirewallpolicy/$WEB_APPLICATION_FIREWALL_POLICY_NAME --timeout=${TIMEOUT_SECONDS}s

if [[ $? != 0 ]]; then
  echo "The [$WEB_APPLICATION_FIREWALL_POLICY_NAME] WebApplicationFirewallPolicy was not programmed within $TIMEOUT_SECONDS seconds:"
  kubectl get webapplicationfirewallpolicy $WEB_APPLICATION_FIREWALL_POLICY_NAME -n $NAMESPACE -o jsonpath='{.status.conditions}'
  echo
  exit 1
fi

SECURITY_POLICY_ID=$(kubectl get webapplicationfirewallpolicy $WEB_APPLICATION_FIREWALL_POLICY_NAME -n $NAMESPACE \
  -o jsonpath='{.status.conditions[?(@.type=="Deployment")].message}')
echo "The ALB Controller created the security policy: ${SECURITY_POLICY_ID#securitypolicy-id=}"
echo "The [$WAF_POLICY_NAME] WAF policy now protects the [$HTTP_ROUTE_NAME] HTTP route"
