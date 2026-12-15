#!/bin/bash

# Step 1: enable the ALB Controller add-on of Application Gateway for Containers on the existing AKS
# cluster (az aks update --enable-application-load-balancer) and wait until the add-on has installed
# its custom resource definitions and the azure-alb-external GatewayClass. Idempotent: a cluster that
# already has the add-on is left as is.
# https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-deploy-application-gateway-for-containers-alb-controller-addon

# Variables
source ./00-variables.sh

# The add-on is in preview: its flag comes with the aks-preview extension
echo "Adding or upgrading the [aks-preview] extension..."
az extension add --upgrade --name aks-preview --only-show-errors 1>/dev/null

if [[ $? == 0 ]]; then
  echo "[aks-preview] extension successfully installed or upgraded"
else
  echo "Failed to install or upgrade the [aks-preview] extension"
  exit 1
fi

# On real Azure the add-on needs two preview features of the Microsoft.ContainerService resource
# provider, and Application Gateway for Containers needs the resource providers in RESOURCE_PROVIDERS.
# The emulator has no feature registration and serves the preview API versions directly, so both
# steps are skipped there.
if is_emulator; then
  echo "Skipping the preview feature and resource provider registration: the Azure CLI targets the LocalStack emulator"
else
  for aks_feature in "${AKS_FEATURES[@]}"; do
    registration_state=$(az feature show \
      --name "$aks_feature" \
      --namespace Microsoft.ContainerService \
      --query properties.state \
      --output tsv \
      --only-show-errors 2>/dev/null)
    if [[ "$registration_state" == "Registered" ]]; then
      echo "The [$aks_feature] feature is already registered"
      continue
    fi
    echo "Registering the [$aks_feature] feature..."
    az feature register \
      --name "$aks_feature" \
      --namespace Microsoft.ContainerService \
      --only-show-errors 1>/dev/null

    if [[ $? != 0 ]]; then
      echo "Failed to register the [$aks_feature] feature"
      exit 1
    fi

    echo -n "Waiting for the [$aks_feature] feature registration..."
    elapsed=0
    while [[ "$registration_state" != "Registered" ]]; do
      if [[ $elapsed -ge $TIMEOUT_SECONDS ]]; then
        echo
        echo "The [$aks_feature] feature was not registered within $TIMEOUT_SECONDS seconds (state: [$registration_state])"
        exit 1
      fi
      echo -n "."
      sleep $SLEEP
      elapsed=$((elapsed + SLEEP))
      registration_state=$(az feature show \
        --name "$aks_feature" \
        --namespace Microsoft.ContainerService \
        --query properties.state \
        --output tsv \
        --only-show-errors 2>/dev/null)
    done
    echo
    echo "Refreshing the registration of the [Microsoft.ContainerService] resource provider..."
    az provider register --namespace Microsoft.ContainerService --only-show-errors 1>/dev/null

    if [[ $? != 0 ]]; then
      echo "Failed to refresh the registration of the [Microsoft.ContainerService] resource provider"
      exit 1
    fi
  done

  # Application Gateway for Containers needs these resource providers on the subscription
  for resource_provider in "${RESOURCE_PROVIDERS[@]}"; do
    registration_state=$(az provider show \
      --namespace "$resource_provider" \
      --query registrationState \
      --output tsv \
      --only-show-errors 2>/dev/null)
    if [[ "$registration_state" == "Registered" ]]; then
      echo "The [$resource_provider] resource provider is already registered"
      continue
    fi
    echo "Registering the [$resource_provider] resource provider..."
    az provider register \
      --namespace "$resource_provider" \
      --only-show-errors 1>/dev/null

    if [[ $? != 0 ]]; then
      echo "Failed to register the [$resource_provider] resource provider"
      exit 1
    fi

    echo -n "Waiting for the [$resource_provider] resource provider registration..."
    elapsed=0
    while [[ "$registration_state" != "Registered" ]]; do
      if [[ $elapsed -ge $TIMEOUT_SECONDS ]]; then
        echo
        echo "The [$resource_provider] resource provider was not registered within $TIMEOUT_SECONDS seconds (state: [$registration_state])"
        exit 1
      fi
      echo -n "."
      sleep $SLEEP
      elapsed=$((elapsed + SLEEP))
      registration_state=$(az provider show \
        --namespace "$resource_provider" \
        --query registrationState \
        --output tsv \
        --only-show-errors 2>/dev/null)
    done
    echo
    echo "The [$resource_provider] resource provider was successfully registered"
  done
fi

# Make sure the AKS cluster exists (it is created by 01-user-assigned-managed-identity.sh)
NODE_RESOURCE_GROUP=$(az aks show \
  --name $AKS_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query nodeResourceGroup \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -z $NODE_RESOURCE_GROUP ]]; then
  echo "Could not find the [$AKS_NAME] AKS cluster in the [$AKS_RESOURCE_GROUP_NAME] resource group"
  echo "Create the cluster first with scripts/01-user-assigned-managed-identity.sh"
  exit 1
fi

# Enable the add-on only when it is not already enabled
ADD_ON_ENABLED=$(az aks show \
  --name $AKS_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query 'ingressProfile.applicationLoadBalancer.enabled' \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ "$ADD_ON_ENABLED" == "true" ]]; then
  echo "The ALB Controller add-on is already enabled on the [$AKS_NAME] AKS cluster"
else
  echo "Enabling the ALB Controller add-on on the [$AKS_NAME] AKS cluster..."
  az aks update \
    --name $AKS_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --enable-application-load-balancer \
    --only-show-errors 1>/dev/null

  if [[ $? == 0 ]]; then
    echo "The ALB Controller add-on was successfully enabled on the [$AKS_NAME] AKS cluster"
  else
    echo "Failed to enable the ALB Controller add-on on the [$AKS_NAME] AKS cluster"
    exit 1
  fi
fi

# The identity the add-on created for the ALB Controller, in the node resource group
ALB_IDENTITY_CLIENT_ID=$(az identity show \
  --name $ALB_IDENTITY_NAME \
  --resource-group $NODE_RESOURCE_GROUP \
  --query clientId \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $ALB_IDENTITY_CLIENT_ID ]]; then
  echo "The add-on created the [$ALB_IDENTITY_NAME] managed identity in the [$NODE_RESOURCE_GROUP] resource group"
else
  echo "Could not find the [$ALB_IDENTITY_NAME] managed identity in the [$NODE_RESOURCE_GROUP] resource group"
  exit 1
fi

# Merge the cluster credentials into kubeconfig and set it as the current context
echo "Merging the credentials of the [$AKS_NAME] AKS cluster into kubeconfig..."
az aks get-credentials \
  --name $AKS_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --overwrite-existing \
  --only-show-errors

if [[ $? == 0 ]]; then
  echo "The credentials of the [$AKS_NAME] AKS cluster were successfully merged into kubeconfig"
else
  echo "Failed to merge the credentials of the [$AKS_NAME] AKS cluster into kubeconfig"
  exit 1
fi

# The ALB Controller installs its custom resource definitions and the GatewayClass once it is
# running, a few minutes after the update
echo -n "Waiting for the [$GATEWAY_CLASS_NAME] GatewayClass to be accepted..."
ELAPSED=0
while true; do
  ACCEPTED=$(kubectl get gatewayclass $GATEWAY_CLASS_NAME \
    -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
  if [[ "$ACCEPTED" == "True" ]]; then
    echo
    break
  fi
  if [[ $ELAPSED -ge $TIMEOUT_SECONDS ]]; then
    echo
    echo "The [$GATEWAY_CLASS_NAME] GatewayClass was not accepted within $TIMEOUT_SECONDS seconds"
    exit 1
  fi
  echo -n "."
  sleep $SLEEP
  ELAPSED=$((ELAPSED + SLEEP))
done

echo "The [$GATEWAY_CLASS_NAME] GatewayClass is accepted:"
kubectl get gatewayclass $GATEWAY_CLASS_NAME
echo "The ALB Controller installed these custom resource definitions:"
kubectl get crds -o name | grep 'alb.networking.azure.io$'
