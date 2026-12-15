#!/bin/bash

# Step 2: create the subnet for Application Gateway for Containers in the cluster's virtual network,
# delegated to Microsoft.ServiceNetworking/trafficControllers, and let the add-on's identity join it.
# The add-on creates a delegated aks-appgateway subnet by itself only in an AKS-managed virtual
# network; the tutorial's cluster runs on its own virtual network, so this step does it instead.
# Idempotent: an existing subnet and an existing role assignment are left as they are.
# https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-create-application-gateway-for-containers-managed-by-alb-controller

# Variables
source ./00-variables.sh

# Make sure the add-on is enabled (step 1)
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

if [[ -z $ALB_IDENTITY_PRINCIPAL_ID ]]; then
  echo "Could not find the [$ALB_IDENTITY_NAME] managed identity of the ALB Controller add-on"
  echo "Run ./01-enable-alb-add-on.sh first"
  exit 1
fi

# Create the delegated subnet if it does not already exist
echo "Checking if the [$ALB_SUBNET_NAME] subnet exists in the [$VIRTUAL_NETWORK_NAME] virtual network..."
ALB_SUBNET_ID=$(az network vnet subnet show \
  --name $ALB_SUBNET_NAME \
  --vnet-name $VIRTUAL_NETWORK_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query id \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $ALB_SUBNET_ID ]]; then
  echo "The [$ALB_SUBNET_NAME] subnet already exists in the [$VIRTUAL_NETWORK_NAME] virtual network"
else
  echo "Creating the [$ALB_SUBNET_NAME] subnet in the [$VIRTUAL_NETWORK_NAME] virtual network..."
  ALB_SUBNET_ID=$(az network vnet subnet create \
    --name $ALB_SUBNET_NAME \
    --vnet-name $VIRTUAL_NETWORK_NAME \
    --resource-group $AKS_RESOURCE_GROUP_NAME \
    --address-prefixes $ALB_SUBNET_PREFIX \
    --delegations $ALB_SUBNET_DELEGATION \
    --query id \
    --output tsv \
    --only-show-errors)

  if [[ $? == 0 && -n $ALB_SUBNET_ID ]]; then
    echo "The [$ALB_SUBNET_NAME] subnet was successfully created in the [$VIRTUAL_NETWORK_NAME] virtual network"
  else
    echo "Failed to create the [$ALB_SUBNET_NAME] subnet in the [$VIRTUAL_NETWORK_NAME] virtual network"
    exit 1
  fi
fi

# The ALB Controller associates the Application Gateway for Containers it creates with this subnet,
# which takes Microsoft.Network/virtualNetworks/subnets/join/action: Network Contributor on the
# subnet grants it. The add-on already grants AppGw for Containers Configuration Manager on the node
# resource group, where the controller creates the resource.
echo "Checking if the [$ALB_IDENTITY_NAME] managed identity has the Network Contributor role on the [$ALB_SUBNET_NAME] subnet..."
ROLE_ASSIGNMENT_ID=$(az role assignment list \
  --assignee $ALB_IDENTITY_PRINCIPAL_ID \
  --role "Network Contributor" \
  --scope $ALB_SUBNET_ID \
  --query '[0].id' \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -n $ROLE_ASSIGNMENT_ID ]]; then
  echo "The [$ALB_IDENTITY_NAME] managed identity already has the Network Contributor role on the [$ALB_SUBNET_NAME] subnet"
else
  echo "Assigning the Network Contributor role on the [$ALB_SUBNET_NAME] subnet to the [$ALB_IDENTITY_NAME] managed identity..."
  az role assignment create \
    --assignee-object-id $ALB_IDENTITY_PRINCIPAL_ID \
    --assignee-principal-type ServicePrincipal \
    --role "Network Contributor" \
    --scope $ALB_SUBNET_ID \
    --only-show-errors 1>/dev/null

  if [[ $? == 0 ]]; then
    echo "The Network Contributor role was successfully assigned to the [$ALB_IDENTITY_NAME] managed identity"
  else
    echo "Failed to assign the Network Contributor role to the [$ALB_IDENTITY_NAME] managed identity"
    exit 1
  fi
fi

echo "The [$ALB_SUBNET_NAME] subnet is ready for Application Gateway for Containers:"
az network vnet subnet show \
  --name $ALB_SUBNET_NAME \
  --vnet-name $VIRTUAL_NETWORK_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query '{name: name, addressPrefix: addressPrefix, delegation: delegations[0].serviceName}' \
  --output table \
  --only-show-errors
