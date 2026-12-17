#!/usr/bin/env bash
# Installs what the chart needs, in order, into the current kubectl context. Safe to run again.
#   ./platform/install.sh [context]
set -euo pipefail
cd "$(dirname "$0")"

CTX=${1:-$(kubectl config current-context)}
K=(kubectl --context "$CTX")
H=(helm --kube-context "$CTX")
echo "Installing into context: $CTX"

METRICS_SERVER=v0.9.1
CERT_MANAGER=v1.21.3
ENVOY_GATEWAY=v1.10.1
CNPG=1.31.0
BARMAN_PLUGIN=v0.16.0

echo "== metrics-server $METRICS_SERVER (CPU figures for the autoscaler)"
"${K[@]}" apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/$METRICS_SERVER/components.yaml"
# kind's kubelets use self-signed certificates. Leave this out on a real cluster.
if ! "${K[@]}" get deploy metrics-server -n kube-system -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls; then
  "${K[@]}" patch deploy metrics-server -n kube-system --type=json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
fi

echo "== Envoy Gateway $ENVOY_GATEWAY (also installs the Gateway API CRDs)"
"${H[@]}" upgrade --install eg oci://docker.io/envoyproxy/gateway-helm --version "$ENVOY_GATEWAY" \
  -n envoy-gateway-system --create-namespace --wait --timeout 5m
"${K[@]}" apply -f gateway-class.yaml

echo "== cert-manager $CERT_MANAGER (after the Gateway API CRDs, which it looks for at start-up)"
"${H[@]}" upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version "$CERT_MANAGER" \
  -n cert-manager --create-namespace --set crds.enabled=true --set 'extraArgs={--enable-gateway-api}' --wait --timeout 5m
"${K[@]}" apply -f cluster-issuer.yaml

echo "== CloudNativePG $CNPG"
"${K[@]}" apply --server-side -f "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$CNPG/cnpg-$CNPG.yaml"
"${K[@]}" rollout status -n cnpg-system deploy/cnpg-controller-manager --timeout=5m

echo "== Barman Cloud plugin $BARMAN_PLUGIN (backups; needs cert-manager)"
"${K[@]}" apply --server-side -f "https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/$BARMAN_PLUGIN/manifest.yaml"
"${K[@]}" rollout status -n cnpg-system deploy/barman-cloud --timeout=5m

"${K[@]}" rollout status -n kube-system deploy/metrics-server --timeout=5m
echo "Platform ready."
