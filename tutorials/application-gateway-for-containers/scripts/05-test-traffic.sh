#!/bin/bash

# Step 5: send requests to the echo server through the Gateway's frontend, by its FQDN, and check what
# Application Gateway for Containers and its web application firewall answer:
# 1. HTTP and HTTPS requests reach the echo server (200); HTTPS terminates at the frontend with the
#    self-signed certificate of step 3, so curl skips its verification (--insecure).
# 2. A path traversal attempt is blocked by the Default Rule Set (403 "Access Forbidden").
# 3. A request with the custom rule's header is blocked too (403).
#
# On Azure the frontend's FQDN resolves in public DNS. On the emulator it resolves through
# LocalStack's DNS server; when your machine does not use it, the script reads the address the
# emulated ALB Controller recorded. The emulator's frontend address is a loopback address of the
# host, which answers on Linux; on macOS it does not, as for Application Gateway.

# Where curl discards a response body. Git Bash and MSYS2 shells hand a Windows curl /dev/null
# unchanged when MSYS_NO_PATHCONV=1 is set, as the README asks, and it cannot open that path, so it
# gets the NUL device instead; MSYS2's own curl, under /usr/bin, opens /dev/null as on Linux and macOS.
null_device() {
  if command -v cygpath >/dev/null 2>&1 && [[ "$(command -v curl)" != /usr/bin/* ]]; then
    echo NUL
  else
    echo /dev/null
  fi
}

# The IPv4 address the frontend's FQDN resolves to, through the machine's resolver: getent on Linux,
# nslookup elsewhere. Prints nothing when it does not resolve.
resolve_ipv4() {
  local fqdn=$1 address=""
  if command -v getent >/dev/null 2>&1; then
    address=$(getent ahostsv4 "$fqdn" 2>/dev/null | awk 'NR == 1 {print $1}')
  fi
  if [[ -z $address ]] && command -v nslookup >/dev/null 2>&1; then
    # nslookup prints the DNS server's own address first, then the answer after the "Name:" line
    address=$(nslookup "$fqdn" 2>/dev/null |
      awk '/^Name:/ {found = 1} found && match($0, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/) {print substr($0, RSTART, RLENGTH); exit}')
  fi
  echo "$address"
}

# On the emulator, the frontend's FQDN resolves only through LocalStack's DNS server, which your
# machine may not use. The emulated ALB Controller also records the frontend's address on its copy of
# the Gateway, in the localstack-agc namespace, so the script reads it from there in that case.
emulated_frontend_address() {
  kubectl get gateways.gateway.networking.k8s.io --namespace localstack-agc \
    -o jsonpath="{.items[?(@.metadata.annotations.localstack\.cloud/agc-source==\"Gateway/$NAMESPACE/$GATEWAY_NAME\")].metadata.annotations.localstack\.cloud/agc-frontend-address}" 2>/dev/null
}

# Sends a request until it answers the expected status or the timeout passes, and prints the last
# status. curl arguments follow the expected status.
wait_for_status() {
  local expected=$1 status="" elapsed=0
  shift
  while true; do
    status=$(curl --silent --insecure --max-time 10 --output "$(null_device)" --write-out '%{http_code}' "$@" 2>/dev/null)
    if [[ "$status" == "$expected" || $elapsed -ge $TRAFFIC_TIMEOUT_SECONDS ]]; then
      break
    fi
    sleep $SLEEP
    elapsed=$((elapsed + SLEEP))
  done
  echo "$status"
}

# Variables
source ./00-variables.sh

# The frontend's FQDN, from the Gateway's status (step 3)
GATEWAY_FQDN=$(kubectl get gateway $GATEWAY_NAME -n $NAMESPACE -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)

if [[ -z $GATEWAY_FQDN ]]; then
  echo "The [$GATEWAY_NAME] gateway in the [$NAMESPACE] namespace has no address"
  echo "Run ./03-deploy-echoserver.sh first"
  exit 1
fi

echo -n "Resolving the [$GATEWAY_FQDN] frontend..."
FRONTEND_ADDRESS=""
ELAPSED=0
while [[ -z $FRONTEND_ADDRESS ]]; do
  FRONTEND_ADDRESS=$(resolve_ipv4 "$GATEWAY_FQDN")
  if [[ -z $FRONTEND_ADDRESS ]] && is_emulator; then
    FRONTEND_ADDRESS=$(emulated_frontend_address)
  fi
  if [[ -n $FRONTEND_ADDRESS ]]; then
    break
  fi
  if [[ $ELAPSED -ge $TRAFFIC_TIMEOUT_SECONDS ]]; then
    echo
    echo "The [$GATEWAY_FQDN] frontend did not resolve within $TRAFFIC_TIMEOUT_SECONDS seconds"
    exit 1
  fi
  echo -n "."
  sleep $SLEEP
  ELAPSED=$((ELAPSED + SLEEP))
done
echo
echo "The [$GATEWAY_FQDN] frontend resolves to [$FRONTEND_ADDRESS]"

# curl connects to the resolved address while sending the FQDN as host name and TLS server name
HTTP_RESOLVE=(--resolve "$GATEWAY_FQDN:80:$FRONTEND_ADDRESS")
HTTPS_RESOLVE=(--resolve "$GATEWAY_FQDN:443:$FRONTEND_ADDRESS")
FAILED=0

# 1. HTTP and HTTPS reach the echo server
for url in "http://$GATEWAY_FQDN/" "https://$GATEWAY_FQDN/"; do
  echo "Sending a request to [$url]..."
  STATUS=$(wait_for_status 200 "${HTTP_RESOLVE[@]}" "${HTTPS_RESOLVE[@]}" "$url")
  if [[ "$STATUS" == "200" ]]; then
    echo "PASS: [$url] returned HTTP 200 from the echo server"
  else
    echo "FAIL: [$url] returned HTTP [$STATUS]"
    FAILED=1
  fi
done

# 2. The Default Rule Set blocks a path traversal attempt
url="https://$GATEWAY_FQDN/?file=../../etc/passwd"
echo "Sending a path traversal attempt to [$url]..."
STATUS=$(wait_for_status 403 "${HTTPS_RESOLVE[@]}" "$url")
BODY=$(curl --silent --insecure --max-time 10 "${HTTPS_RESOLVE[@]}" "$url" 2>/dev/null)
if [[ "$STATUS" == "403" && "$BODY" == "Access Forbidden" ]]; then
  echo "PASS: the web application firewall blocked the path traversal attempt with HTTP 403 [$BODY]"
else
  echo "FAIL: the path traversal attempt returned HTTP [$STATUS] [$BODY]"
  FAILED=1
fi

# 3. The custom rule blocks the requests with its header
url="https://$GATEWAY_FQDN/"
echo "Sending a request with the [$WAF_CUSTOM_RULE_HEADER: $WAF_CUSTOM_RULE_VALUE] header to [$url]..."
STATUS=$(wait_for_status 403 "${HTTPS_RESOLVE[@]}" --header "$WAF_CUSTOM_RULE_HEADER: $WAF_CUSTOM_RULE_VALUE" "$url")
if [[ "$STATUS" == "403" ]]; then
  echo "PASS: the [$WAF_CUSTOM_RULE_NAME] custom rule blocked the request with HTTP 403"
else
  echo "FAIL: the request with the [$WAF_CUSTOM_RULE_HEADER] header returned HTTP [$STATUS]"
  FAILED=1
fi

# Show a full answer of the echo server, with the headers Application Gateway for Containers added
echo "The echo server's answer through the frontend:"
curl --silent --insecure --max-time 10 --include "${HTTPS_RESOLVE[@]}" "https://$GATEWAY_FQDN/"
echo

if [[ $FAILED == 0 ]]; then
  echo "All traffic checks passed"
else
  echo "Some traffic checks failed"
  exit 1
fi
