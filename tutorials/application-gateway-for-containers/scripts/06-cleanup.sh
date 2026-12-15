#!/bin/bash

# Step 6: remove everything the tutorial created: the tutorial's namespace (the echo server, the
# ApplicationLoadBalancer, the Gateway, the route and the WebApplicationFirewallPolicy), after which
# the ALB Controller deletes the Application Gateway for Containers it created; then the WAF policy,
# the subnet and the role assignments on them. Pass --disable-alb-add-on to also turn off the add-on
# on the cluster. Every step tolerates resources that are already gone.

# Variables
source ./00-variables.sh

NODE_RESOURCE_GROUP=$(az aks show \
  --name $AKS_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query nodeResourceGroup \
  --output tsv \
  --only-show-errors 2>/dev/null)

ALB_IDENTITY_PRINCIPAL_ID=$(az identity show \
  --name $ALB_IDENTITY_NAME \
  --resource-group "$NODE_RESOURCE_GROUP" \
  --query principalId \
  --output tsv \
  --only-show-errors 2>/dev/null)

# The Application Gateway for Containers the controller created, read before its namespace goes
ALB_ID=$(kubectl get applicationloadbalancer $APPLICATION_LOAD_BALANCER_NAME -n $NAMESPACE \
  -o jsonpath='{.status.conditions[?(@.type=="Deployment")].message}' 2>/dev/null)
ALB_ID=${ALB_ID#alb-id=}

# Delete the tutorial's namespace
if kubectl get namespace $NAMESPACE &>/dev/null; then
  echo "Deleting the [$NAMESPACE] namespace..."
  kubectl delete namespace $NAMESPACE --wait=true
else
  echo "The [$NAMESPACE] namespace does not exist"
fi

# The controller deletes the Application Gateway for Containers, and with it the association that
# holds the subnet, once the ApplicationLoadBalancer is gone
if [[ -n $ALB_ID ]]; then
  echo -n "Waiting for the ALB Controller to delete the [$ALB_ID] Application Gateway for Containers..."
  ELAPSED=0
  while az resource show --ids "$ALB_ID" --only-show-errors &>/dev/null; do
    if [[ $ELAPSED -ge $TIMEOUT_SECONDS ]]; then
      echo
      echo "The [$ALB_ID] Application Gateway for Containers still exists after $TIMEOUT_SECONDS seconds"
      exit 1
    fi
    echo -n "."
    sleep $SLEEP
    ELAPSED=$((ELAPSED + SLEEP))
  done
  echo
  echo "The Application Gateway for Containers was deleted"
fi

# Delete the WAF policy and the role assignment on it
WAF_POLICY_ID=$(az network application-gateway waf-policy show \
  --name $WAF_POLICY_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query id \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $WAF_POLICY_ID ]]; then
  if [[ -n $ALB_IDENTITY_PRINCIPAL_ID ]]; then
    ROLE_ASSIGNMENT_IDS=$(az role assignment list \
      --assignee $ALB_IDENTITY_PRINCIPAL_ID \
      --scope $WAF_POLICY_ID \
      --query '[].id' \
      --output tsv \
      --only-show-errors 2>/dev/null)

    if [[ -n $ROLE_ASSIGNMENT_IDS ]]; then
      echo "Deleting the role assignments of the [$ALB_IDENTITY_NAME] managed identity on the [$WAF_POLICY_NAME] WAF policy..."
      az role assignment delete \
        --ids $ROLE_ASSIGNMENT_IDS \
        --only-show-errors 1>/dev/null

      if [[ $? != 0 ]]; then
        echo "Failed to delete the role assignments of the [$ALB_IDENTITY_NAME] managed identity on the [$WAF_POLICY_NAME] WAF policy"
      fi
    fi
  fi

  echo "Deleting the [$WAF_POLICY_NAME] WAF policy..."
  az network application-gateway waf-policy delete \
    --name $WAF_POLICY_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --only-show-errors

  if [[ $? == 0 ]]; then
    echo "The [$WAF_POLICY_NAME] WAF policy was successfully deleted"
  else
    echo "Failed to delete the [$WAF_POLICY_NAME] WAF policy"
    exit 1
  fi
else
  echo "The [$WAF_POLICY_NAME] WAF policy does not exist"
fi

# Delete the subnet and the role assignment on it
ALB_SUBNET_ID=$(az network vnet subnet show \
  --name $ALB_SUBNET_NAME \
  --vnet-name $VIRTUAL_NETWORK_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query id \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $ALB_SUBNET_ID ]]; then
  if [[ -n $ALB_IDENTITY_PRINCIPAL_ID ]]; then
    ROLE_ASSIGNMENT_IDS=$(az role assignment list \
      --assignee $ALB_IDENTITY_PRINCIPAL_ID \
      --scope $ALB_SUBNET_ID \
      --query '[].id' \
      --output tsv \
      --only-show-errors 2>/dev/null)

    if [[ -n $ROLE_ASSIGNMENT_IDS ]]; then
      echo "Deleting the role assignments of the [$ALB_IDENTITY_NAME] managed identity on the [$ALB_SUBNET_NAME] subnet..."
      az role assignment delete \
        --ids $ROLE_ASSIGNMENT_IDS \
        --only-show-errors 1>/dev/null

      if [[ $? != 0 ]]; then
        echo "Failed to delete the role assignments of the [$ALB_IDENTITY_NAME] managed identity on the [$ALB_SUBNET_NAME] subnet"
      fi
    fi
  fi

  echo "Deleting the [$ALB_SUBNET_NAME] subnet..."
  az network vnet subnet delete \
    --name $ALB_SUBNET_NAME \
    --vnet-name $VIRTUAL_NETWORK_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --only-show-errors

  if [[ $? == 0 ]]; then
    echo "The [$ALB_SUBNET_NAME] subnet was successfully deleted"
  else
    echo "Failed to delete the [$ALB_SUBNET_NAME] subnet"
    exit 1
  fi
else
  echo "The [$ALB_SUBNET_NAME] subnet does not exist"
fi

# Optionally disable the add-on, which deletes the ALB Controller and its identity and keeps its
# custom resource definitions and GatewayClass
if [[ "$1" == "--disable-alb-add-on" ]]; then
  # On an Azure CNI Overlay cluster, the ALB Controller leaves an OverlayExtensionConfig named
  # alb-overlay-extension-config-<hash> in kube-system, and AKS refuses to disable the add-on
  # while it exists
  OVERLAY_RESOURCE=$(kubectl api-resources --output name 2>/dev/null | grep '^overlayextensionconfigs\.')
  if [[ -n $OVERLAY_RESOURCE ]]; then
    for OVERLAY_CONFIG in $(kubectl get $OVERLAY_RESOURCE -n kube-system --output name 2>/dev/null | grep '/alb-overlay-extension-config-'); do
      echo "Deleting the [$OVERLAY_CONFIG] overlay extension configuration of the ALB Controller..."
      kubectl delete $OVERLAY_CONFIG -n kube-system --wait=true 1>/dev/null

      if [[ $? != 0 ]]; then
        echo "Failed to delete the [$OVERLAY_CONFIG] overlay extension configuration"
        exit 1
      fi
    done
  fi

  echo "Disabling the ALB Controller add-on on the [$AKS_NAME] AKS cluster..."
  az aks update \
    --name $AKS_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --disable-application-load-balancer \
    --only-show-errors 1>/dev/null

  if [[ $? == 0 ]]; then
    echo "The ALB Controller add-on was successfully disabled on the [$AKS_NAME] AKS cluster"
  else
    echo "Failed to disable the ALB Controller add-on on the [$AKS_NAME] AKS cluster"
    exit 1
  fi
else
  echo "Leaving the ALB Controller add-on enabled (pass --disable-alb-add-on to turn it off)"
fi

echo "Cleanup complete"
