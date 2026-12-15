#!/bin/bash

# Step 3: deploy an echo server behind Application Gateway for Containers, with the ALB managed
# deployment strategy: an ApplicationLoadBalancer resource asks the ALB Controller to create the
# Application Gateway for Containers in the subnet of step 2. A Gateway of the azure-alb-external
# class gives it a frontend with an HTTP listener and an HTTPS listener, which terminates TLS with a
# self-signed certificate, and an HTTPRoute sends both to the echo server. Every apply is idempotent.
# https://learn.microsoft.com/azure/application-gateway/for-containers/quickstart-create-application-gateway-for-containers-managed-by-alb-controller
# https://learn.microsoft.com/azure/application-gateway/for-containers/how-to-ssl-offloading-gateway-api

# On Windows, Git Bash and MSYS2 shells pass a path such as /tmp/... unconverted to Windows programs
# (az, kubectl, openssl) when MSYS_NO_PATHCONV=1 is set, as the README asks. cygpath, which those
# shells provide, returns the C:/... form those programs can open; elsewhere the path is unchanged.
native_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$1"
  else
    echo "$1"
  fi
}

# Variables
source ./00-variables.sh

# Make sure the GatewayClass exists (step 1) and read the subnet (step 2)
if ! kubectl get gatewayclass $GATEWAY_CLASS_NAME &>/dev/null; then
  echo "The [$GATEWAY_CLASS_NAME] GatewayClass does not exist"
  echo "Run ./01-enable-alb-add-on.sh first"
  exit 1
fi

ALB_SUBNET_ID=$(az network vnet subnet show \
  --name $ALB_SUBNET_NAME \
  --vnet-name $VIRTUAL_NETWORK_NAME \
  --resource-group $AKS_RESOURCE_GROUP_NAME \
  --query id \
  --output tsv \
  --only-show-errors 2>/dev/null)

if [[ -z $ALB_SUBNET_ID ]]; then
  echo "Could not find the [$ALB_SUBNET_NAME] subnet in the [$VIRTUAL_NETWORK_NAME] virtual network"
  echo "Run ./02-create-alb-subnet.sh first"
  exit 1
fi

# Create the namespace if it does not already exist
RESULT=$(kubectl get namespace $NAMESPACE -o jsonpath='{.metadata.name}' 2>/dev/null)

if [[ -n $RESULT ]]; then
  echo "The [$NAMESPACE] namespace already exists"
else
  echo "Creating the [$NAMESPACE] namespace..."
  kubectl create namespace $NAMESPACE

  if [[ $? != 0 ]]; then
    echo "Failed to create the [$NAMESPACE] namespace"
    exit 1
  fi
fi

# Create the TLS secret of the HTTPS listener from a self-signed certificate, if it does not exist
RESULT=$(kubectl get secret $TLS_SECRET_NAME -n $NAMESPACE -o jsonpath='{.metadata.name}' 2>/dev/null)

if [[ -n $RESULT ]]; then
  echo "The [$TLS_SECRET_NAME] secret already exists in the [$NAMESPACE] namespace"
else
  echo "Creating a self-signed certificate for [$TLS_COMMON_NAME] and the [$TLS_SECRET_NAME] secret..."
  CERTIFICATE_DIR=$(mktemp -d)
  trap 'rm -rf "$CERTIFICATE_DIR"' EXIT
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
    -keyout "$(native_path "$CERTIFICATE_DIR/tls.key")" \
    -out "$(native_path "$CERTIFICATE_DIR/tls.crt")" \
    -subj "/CN=$TLS_COMMON_NAME" 2>/dev/null

  if [[ $? != 0 ]]; then
    echo "Failed to create the self-signed certificate"
    exit 1
  fi

  kubectl create secret tls $TLS_SECRET_NAME \
    --namespace $NAMESPACE \
    --cert="$(native_path "$CERTIFICATE_DIR/tls.crt")" \
    --key="$(native_path "$CERTIFICATE_DIR/tls.key")"

  if [[ $? != 0 ]]; then
    echo "Failed to create the [$TLS_SECRET_NAME] secret"
    exit 1
  fi
fi

# Deploy the echo server and its ClusterIP Service
echo "Deploying the [$DEPLOYMENT_NAME] deployment and the [$SERVICE_NAME] service to the [$NAMESPACE] namespace..."
cat <<EOF | kubectl apply -n $NAMESPACE -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $DEPLOYMENT_NAME
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $DEPLOYMENT_NAME
  template:
    metadata:
      labels:
        app: $DEPLOYMENT_NAME
    spec:
      nodeSelector:
        "kubernetes.io/os": linux
      containers:
        - name: $DEPLOYMENT_NAME
          image: $CONTAINER_IMAGE
          imagePullPolicy: IfNotPresent
          resources:
            requests:
              memory: "64Mi"
              cpu: "125m"
            limits:
              memory: "128Mi"
              cpu: "250m"
          ports:
            - containerPort: $CONTAINER_PORT
          env:
            - name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
            - name: NAMESPACE
              valueFrom:
                fieldRef:
                  fieldPath: metadata.namespace
---
apiVersion: v1
kind: Service
metadata:
  name: $SERVICE_NAME
spec:
  type: ClusterIP
  selector:
    app: $DEPLOYMENT_NAME
  ports:
    - name: http
      port: $SERVICE_PORT
      targetPort: $CONTAINER_PORT
      protocol: TCP
EOF

if [[ $? != 0 ]]; then
  echo "Failed to deploy the [$DEPLOYMENT_NAME] deployment and the [$SERVICE_NAME] service"
  exit 1
fi

# Ask the ALB Controller for an Application Gateway for Containers in the delegated subnet, and give
# it a frontend through a Gateway that names it, with an HTTP and an HTTPS listener
echo "Deploying the [$APPLICATION_LOAD_BALANCER_NAME] application load balancer, the [$GATEWAY_NAME] gateway and the [$HTTP_ROUTE_NAME] HTTP route..."
cat <<EOF | kubectl apply -n $NAMESPACE -f -
apiVersion: alb.networking.azure.io/v1
kind: ApplicationLoadBalancer
metadata:
  name: $APPLICATION_LOAD_BALANCER_NAME
spec:
  associations:
    - $ALB_SUBNET_ID
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: $GATEWAY_NAME
  annotations:
    alb.networking.azure.io/alb-namespace: $NAMESPACE
    alb.networking.azure.io/alb-name: $APPLICATION_LOAD_BALANCER_NAME
spec:
  gatewayClassName: $GATEWAY_CLASS_NAME
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces:
          from: Same
    - name: https
      port: 443
      protocol: HTTPS
      allowedRoutes:
        namespaces:
          from: Same
      tls:
        mode: Terminate
        certificateRefs:
          - kind: Secret
            group: ""
            name: $TLS_SECRET_NAME
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: $HTTP_ROUTE_NAME
spec:
  parentRefs:
    - name: $GATEWAY_NAME
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      backendRefs:
        - name: $SERVICE_NAME
          port: $SERVICE_PORT
EOF

if [[ $? != 0 ]]; then
  echo "Failed to deploy the [$APPLICATION_LOAD_BALANCER_NAME] application load balancer, the [$GATEWAY_NAME] gateway or the [$HTTP_ROUTE_NAME] HTTP route"
  exit 1
fi

# Wait for the Application Gateway for Containers to be deployed, then for the Gateway to be
# programmed on its frontend. While the deployment runs, the Deployment condition is already
# True with the InProgress reason; it is done when the reason turns to Ready.
echo -n "Waiting for the ALB Controller to deploy the [$APPLICATION_LOAD_BALANCER_NAME] Application Gateway for Containers..."
ELAPSED=0
while true; do
  DEPLOYED=$(kubectl get applicationloadbalancer $APPLICATION_LOAD_BALANCER_NAME -n $NAMESPACE \
    -o jsonpath='{.status.conditions[?(@.type=="Deployment")].reason}' 2>/dev/null)
  if [[ "$DEPLOYED" == "Ready" ]]; then
    echo
    break
  fi
  if [[ $ELAPSED -ge $TIMEOUT_SECONDS ]]; then
    echo
    echo "The [$APPLICATION_LOAD_BALANCER_NAME] Application Gateway for Containers was not deployed within $TIMEOUT_SECONDS seconds:"
    kubectl get applicationloadbalancer $APPLICATION_LOAD_BALANCER_NAME -n $NAMESPACE -o jsonpath='{.status.conditions}'
    echo
    exit 1
  fi
  echo -n "."
  sleep $SLEEP
  ELAPSED=$((ELAPSED + SLEEP))
done

echo "Waiting for the [$GATEWAY_NAME] gateway to be programmed..."
kubectl wait -n $NAMESPACE --for=condition=Programmed gateway/$GATEWAY_NAME --timeout=${TIMEOUT_SECONDS}s

if [[ $? != 0 ]]; then
  echo "The [$GATEWAY_NAME] gateway was not programmed within $TIMEOUT_SECONDS seconds"
  exit 1
fi

echo "Waiting for the [$DEPLOYMENT_NAME] deployment to be available..."
kubectl wait -n $NAMESPACE --for=condition=Available deployment/$DEPLOYMENT_NAME --timeout=${TIMEOUT_SECONDS}s

if [[ $? != 0 ]]; then
  echo "The [$DEPLOYMENT_NAME] deployment did not become available within $TIMEOUT_SECONDS seconds"
  exit 1
fi

# The Application Gateway for Containers the controller created, as its status names it
ALB_ID=$(kubectl get applicationloadbalancer $APPLICATION_LOAD_BALANCER_NAME -n $NAMESPACE \
  -o jsonpath='{.status.conditions[?(@.type=="Deployment")].message}')
ALB_ID=${ALB_ID#alb-id=}
GATEWAY_FQDN=$(kubectl get gateway $GATEWAY_NAME -n $NAMESPACE -o jsonpath='{.status.addresses[0].value}')

echo "The ALB Controller created the Application Gateway for Containers [$ALB_ID]"
echo "The [$GATEWAY_NAME] gateway answers on the [$GATEWAY_FQDN] frontend"
echo "Here are the resources deployed in the [$NAMESPACE] namespace:"
kubectl get applicationloadbalancer,gateway,httproute,deployment,service -n $NAMESPACE
