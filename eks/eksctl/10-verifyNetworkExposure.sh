#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# 10-verifyNetworkExposure.sh — READ-ONLY check that the only inbound paths into
# the environment are Tailscale and GitHub webhooks. Changes nothing.
#
# Uses only: kubectl get, aws eks/ec2/elbv2/elb describe-*, curl api.github.com/meta.
#
#   FAIL  an entry point is open or outside the allowlist     -> exit 1
#   WARN  a documented exception (NAT EIP on the ALB, SSH rule from a non-Tailscale CIDR)
#   OK    check passed
#
# Checks:
#   1. cjoc-alb Ingress carries inbound-cidrs; every CIDR is classified
#      (Tailscale / extra / GitHub hooks / NAT EIP exception / UNKNOWN=FAIL).
#   2. The ALB security group's real rules equal that annotation (nothing extra,
#      no 0.0.0.0/0, no ::/0) and only use the listener ports.
#   3. EKS public endpoint is restricted and within EKS_PUBLIC_ACCESS_CIDRS.
#   4. No security group in the cluster VPC has a 0.0.0.0/0 or ::/0 ingress rule.
#   5. Port-22 rules: Tailscale CIDR = OK, anything else = WARN (documented exception).
#   6. No other internet-facing load balancer (ALBs/NLBs/classic) in the VPC;
#      Services of type LoadBalancer are listed.
#
# Run in this session with:  ! ./10-verifyNetworkExposure.sh
# -----------------------------------------------------------------------------
set -uo pipefail

source ./.env
source ./_net-guard-lib.sh

log()     { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()      { printf '\033[1;32m[OK]\033[0m    %s\n' "$*"; }
warn()    { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; WARNS=$((WARNS + 1)); }
fail()    { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*" >&2; FAILS=$((FAILS + 1)); }
error()   { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 2; }
FAILS=0; WARNS=0; UNRECONCILED=0

for bin in aws kubectl jq curl; do command -v "$bin" >/dev/null || error "required tool '$bin' not found on PATH"; done
REGION="${AWS_DEFAULT_REGION:-us-east-1}"
NS="${ENVOY_GW_NAMESPACE:?ENVOY_GW_NAMESPACE must be set in .env}"
export AWS_PAGER=""

# Normalise a comma/space/quoted list to one CIDR per line.
lines() { printf '%s' "$1" | tr -d "\"' \t" | tr ',' '\n' | sed '/^$/d' | sort -u; }
in_list() { printf '%s\n' "$2" | grep -Fxq -- "$1"; }

TS_CIDRS=$(lines "${ALB_TAILSCALE_CIDRS:-}")
EXTRA_CIDRS=$(lines "${ALB_EXTRA_CIDRS:-}")

# --- Context -----------------------------------------------------------------
VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" \
  --query 'cluster.resourcesVpcConfig.vpcId' --output text) || error "cannot describe cluster ${CLUSTER_NAME}"
log "Cluster ${CLUSTER_NAME} / VPC ${VPC_ID} / region ${REGION}"

# --- 1. Ingress annotation ---------------------------------------------------
ANNOT=$(kubectl get ingress cjoc-alb -n "$NS" \
  -o jsonpath='{.metadata.annotations.alb\.ingress\.kubernetes\.io/inbound-cidrs}' 2>/dev/null || true)
ALB_DNS=$(kubectl get ingress cjoc-alb -n "$NS" \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
ALB_ARN=""
if [[ -z "$ANNOT" ]]; then
  fail "Ingress cjoc-alb has NO inbound-cidrs annotation: the controller creates a 0.0.0.0/0 security group"
else
  ANNOT_LINES=$(lines "$ANNOT")
  GH_HOOKS=""
  if [[ "${ALB_ALLOW_GITHUB_WEBHOOKS:-true}" == "true" ]]; then
    GH_HOOKS=$(curl -fsS -m 15 https://api.github.com/meta 2>/dev/null | jq -r '.hooks[] | select(contains(":") | not)' 2>/dev/null || true)
    [[ -n "$GH_HOOKS" ]] || warn "could not fetch GitHub hooks ranges; GitHub CIDRs on the ALB cannot be classified"
  fi
  NAT_EIPS=$(aws ec2 describe-nat-gateways --region "$REGION" \
    --filter "Name=vpc-id,Values=${VPC_ID}" "Name=state,Values=available" \
    --query 'NatGateways[].NatGatewayAddresses[].PublicIp' --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d; s#$#/32#')

  gh_n=0; ts_n=0
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    if   [[ "$c" == "0.0.0.0/0" ]];            then fail "ALB annotation contains 0.0.0.0/0"
    elif in_list "$c" "$TS_CIDRS";             then ts_n=$((ts_n + 1))
    elif in_list "$c" "$EXTRA_CIDRS";          then warn "ALB allows extra CIDR ${c} (ALB_EXTRA_CIDRS)"
    elif [[ -n "$GH_HOOKS" ]] && in_list "$c" "$GH_HOOKS"; then gh_n=$((gh_n + 1))
    elif in_list "$c" "$NAT_EIPS";             then warn "ALB allows NAT gateway EIP ${c} (documented exception: pods/agents -> public CJOC URL; ALB_ALLOW_NAT_EIP=false to close)"
    else fail "ALB allows UNCLASSIFIED source ${c} (not Tailscale, GitHub hooks, extra or NAT EIP)"
    fi
  done <<< "$ANNOT_LINES"
  [[ $ts_n -gt 0 ]] && ok "ALB annotation: ${ts_n} Tailscale CIDR(s), ${gh_n} GitHub hooks CIDR(s)" || fail "ALB annotation contains no Tailscale CIDR"
fi

# --- 2. ALB security group vs annotation -------------------------------------
if [[ -z "$ALB_DNS" ]]; then
  fail "cjoc-alb has no load balancer address yet; cannot check its security group"
else
  ALB_SG=$(aws elbv2 describe-load-balancers --region "$REGION" \
    --query "LoadBalancers[?DNSName=='${ALB_DNS}'].SecurityGroups[]" --output text 2>/dev/null || true); ALB_SG=$(printf "%s" "$ALB_SG" | tr "\t" " ")
  ALB_ARN=$(aws elbv2 describe-load-balancers --region "$REGION" \
    --query "LoadBalancers[?DNSName=='${ALB_DNS}'].LoadBalancerArn" --output text 2>/dev/null || true)
  if [[ -z "$ALB_SG" || "$ALB_SG" == "None" ]]; then
    fail "cannot resolve the ALB security group for ${ALB_DNS}"
  else
    RULES=$(aws ec2 describe-security-groups --region "$REGION" --group-ids $ALB_SG --output json)
    SG_CIDRS=$(jq -r '.SecurityGroups[].IpPermissions[]?.IpRanges[]?.CidrIp' <<< "$RULES" | sort -u)
    V6=$(jq -r '.SecurityGroups[].IpPermissions[]?.Ipv6Ranges[]?.CidrIpv6' <<< "$RULES" | sort -u)
    SG_SGREFS=$(jq -r '.SecurityGroups[].IpPermissions[]?.UserIdGroupPairs[]?.GroupId' <<< "$RULES" | sort -u)
    [[ -z "$V6" ]] || fail "ALB SG ${ALB_SG} has IPv6 ingress: ${V6//$'\n'/, }"
    [[ -z "${ANNOT:-}" ]] || {
      EXTRA_IN_SG=$(comm -13 <(printf '%s\n' "$ANNOT_LINES") <(printf '%s\n' "$SG_CIDRS") | sed '/^$/d')
      MISSING=$(comm -23 <(printf '%s\n' "$ANNOT_LINES") <(printf '%s\n' "$SG_CIDRS") | sed '/^$/d')
      [[ -z "$EXTRA_IN_SG" ]] || fail "ALB SG ${ALB_SG} allows CIDR(s) NOT in the Ingress annotation: ${EXTRA_IN_SG//$'\n'/, }"
      [[ -z "$MISSING" ]]     || { UNRECONCILED=1; warn "ALB not reconciled, reachability untested: annotation CIDR(s) missing from ALB SG(s) ${ALB_SG}: ${MISSING//$'\n'/, }"; }
    }
    PORTS=$(jq -r '[.SecurityGroups[].IpPermissions[] | select((.IpRanges|length)>0) | .FromPort] | unique | map(tostring) | join(",")' <<< "$RULES")
    ALLOWED_PORTS="443"; [[ "${ALB_LISTEN_HTTP:-false}" == "true" ]] && ALLOWED_PORTS="80,443"
    BAD_PORTS=$(comm -23 <(tr ',' '\n' <<< "$PORTS" | sed '/^$/d' | sort) <(tr ',' '\n' <<< "$ALLOWED_PORTS" | sort))
    [[ -z "$BAD_PORTS" ]] && ok "ALB SG ${ALB_SG}: ports ${PORTS:-none} only (expected ${ALLOWED_PORTS}); no IPv6; no SG-ref sources: ${SG_SGREFS:-none}" \
                          || fail "ALB SG ${ALB_SG} has unexpected port(s): ${BAD_PORTS//$'\n'/, }"
  fi
fi

# --- 3. EKS public endpoint --------------------------------------------------
EP=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" --output json)
PUB=$(jq -r '.cluster.resourcesVpcConfig.endpointPublicAccess' <<< "$EP")
EP_CIDRS=$(jq -r '.cluster.resourcesVpcConfig.publicAccessCidrs[]?' <<< "$EP" | sort -u)
if [[ "$PUB" != "true" ]]; then
  ok "EKS public endpoint disabled"
elif in_list "0.0.0.0/0" "$EP_CIDRS" || [[ -z "$EP_CIDRS" ]]; then
  fail "EKS public endpoint is open (publicAccessCidrs: ${EP_CIDRS:-empty = 0.0.0.0/0})"
else
  EXPECTED=$(lines "${EKS_PUBLIC_ACCESS_CIDRS:-}")
  OUTSIDE=$(comm -23 <(printf '%s\n' "$EP_CIDRS") <(printf '%s\n' "$EXPECTED") | sed '/^$/d')
  [[ -z "$OUTSIDE" ]] && ok "EKS public endpoint restricted to: ${EP_CIDRS//$'\n'/, }" \
                      || fail "EKS publicAccessCidrs outside EKS_PUBLIC_ACCESS_CIDRS: ${OUTSIDE//$'\n'/, }"
fi

# --- 4 + 5. Every SG in the VPC ----------------------------------------------
ALL_SGS=$(aws ec2 describe-security-groups --region "$REGION" --filters "Name=vpc-id,Values=${VPC_ID}" --output json)
OPEN=$(jq -r '.SecurityGroups[] | . as $g | .IpPermissions[]? as $p
  | ( ($p.IpRanges[]? | select(.CidrIp=="0.0.0.0/0") | "0.0.0.0/0"), ($p.Ipv6Ranges[]? | select(.CidrIpv6=="::/0") | "::/0") ) as $src
  | "\($g.GroupId) (\($g.GroupName)) \($src) proto=\($p.IpProtocol) ports=\($p.FromPort // "all")-\($p.ToPort // "all")"' <<< "$ALL_SGS")
if [[ -z "$OPEN" ]]; then ok "No security group in ${VPC_ID} has a 0.0.0.0/0 or ::/0 ingress rule"
else while IFS= read -r l; do fail "open ingress: $l"; done <<< "$OPEN"; fi

SSH=$(jq -r '.SecurityGroups[] | . as $g | .IpPermissions[]? | select(.FromPort==22 and .ToPort==22) | .IpRanges[]?
  | "\($g.GroupId) (\($g.GroupName)) \(.CidrIp)"' <<< "$ALL_SGS")
if [[ -n "$SSH" ]]; then
  while IFS= read -r l; do
    c="${l##* }"
    if in_list "$c" "$TS_CIDRS"; then ok "SSH from Tailscale CIDR: $l"
    elif [[ "$c" == "0.0.0.0/0" ]]; then :   # already reported as FAIL above
    else warn "SSH (22) rule from non-Tailscale CIDR (documented exception; set EC2_CONTROLLER_SSH_CIDR / remove rule to close): $l"; fi
  done <<< "$SSH"
fi

# --- 6. Other internet-facing load balancers ---------------------------------
OTHER_LBS=$(aws elbv2 describe-load-balancers --region "$REGION" --output json \
  | jq -r --arg vpc "$VPC_ID" --arg arn "${ALB_ARN:-}" \
    '.LoadBalancers[] | select(.VpcId==$vpc and .Scheme=="internet-facing" and .LoadBalancerArn!=$arn) | "\(.Type) \(.LoadBalancerName) \(.DNSName)"')
[[ -z "$OTHER_LBS" ]] || while IFS= read -r l; do fail "additional internet-facing load balancer: $l"; done <<< "$OTHER_LBS"
CLASSIC=$(aws elb describe-load-balancers --region "$REGION" --output json 2>/dev/null \
  | jq -r --arg vpc "$VPC_ID" '.LoadBalancerDescriptions[]? | select(.VPCId==$vpc and .Scheme=="internet-facing") | .LoadBalancerName')
[[ -z "$CLASSIC" ]] || while IFS= read -r l; do fail "internet-facing classic ELB: $l"; done <<< "$CLASSIC"
[[ -n "$OTHER_LBS$CLASSIC" ]] || ok "No other internet-facing load balancer in ${VPC_ID}"

SVC_LB=$(kubectl get svc -A -o json 2>/dev/null \
  | jq -r '.items[] | select(.spec.type=="LoadBalancer") | "\(.metadata.namespace)/\(.metadata.name)"')
[[ -z "$SVC_LB" ]] || while IFS= read -r l; do warn "Service type=LoadBalancer (check it is internal/allowlisted): $l"; done <<< "$SVC_LB"

# --- Summary ------------------------------------------------------------------
echo
if (( FAILS > 0 )); then
  printf '\033[1;31mRESULT: %d FAIL, %d WARN\033[0m\n' "$FAILS" "$WARNS" >&2; exit 1
fi
if (( UNRECONCILED > 0 )); then
  printf '\033[1;33mRESULT: 0 FAIL, %d WARN, ALB NOT RECONCILED (allowlist not yet applied; reachability untested)\033[0m\n' "$WARNS"
  # Exit 3 only when the caller asked for it (04-installEnvoy.sh retries on 3).
  [[ "${VERIFY_STRICT_RECONCILE:-false}" == "true" ]] && exit 3
  exit 0
fi
printf '\033[1;32mRESULT: 0 FAIL, %d WARN (WARNs are documented exceptions, see README "Known exceptions")\033[0m\n' "$WARNS"
