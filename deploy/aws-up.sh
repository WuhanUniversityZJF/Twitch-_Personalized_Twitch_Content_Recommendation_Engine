#!/bin/bash
# Create the Twitch+ EC2 origin, Elastic IP, and CloudFront distribution in us-east-2.
# Requires TWITCH_CLIENT_ID and TWITCH_CLIENT_SECRET in the environment.
set -euo pipefail
echo "SCRIPT_REVISION=free-tier-3"

REGION=us-east-2
NAME=twitch-plus
REPO=https://github.com/WuhanUniversityZJF/Twitch-_Personalized_Twitch_Content_Recommendation_Engine.git

if [ -z "${TWITCH_CLIENT_ID:-}" ] || [ -z "${TWITCH_CLIENT_SECRET:-}" ]; then
  echo "Set TWITCH_CLIENT_ID and TWITCH_CLIENT_SECRET before running." >&2
  exit 1
fi

export AWS_DEFAULT_REGION="$REGION"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
echo "Account $ACCOUNT in $REGION"

PREFIX_LIST=$(aws ec2 describe-managed-prefix-lists \
  --filters Name=prefix-list-name,Values=com.amazonaws.global.cloudfront.origin-facing \
  --query 'PrefixLists[0].PrefixListId' --output text)
echo "CloudFront prefix list $PREFIX_LIST"

SG=$(aws ec2 describe-security-groups \
  --filters Name=group-name,Values=${NAME}-web \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [ -z "$SG" ] || [ "$SG" = "None" ]; then
  SG=$(aws ec2 create-security-group \
    --group-name ${NAME}-web \
    --description "Twitch+ port 8080 from CloudFront only" \
    --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --group-id "$SG" --ip-permissions \
    "IpProtocol=tcp,FromPort=8080,ToPort=8080,PrefixListIds=[{PrefixListId=${PREFIX_LIST},Description=cloudfront}]"
  echo "Created security group $SG"
else
  echo "Reusing security group $SG"
fi

ROLE_NAME=${NAME}-ec2
if ! aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
  aws iam attach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
  aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name ${NAME}-read-env \
    --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"ssm:GetParameter\"],\"Resource\":\"arn:aws:ssm:${REGION}:${ACCOUNT}:parameter/${NAME}/env\"},{\"Effect\":\"Allow\",\"Action\":[\"kms:Decrypt\"],\"Resource\":\"*\",\"Condition\":{\"StringEquals\":{\"kms:ViaService\":\"ssm.${REGION}.amazonaws.com\"}}}]}"
  echo "Created role $ROLE_NAME"
fi
if ! aws iam get-instance-profile --instance-profile-name "$ROLE_NAME" >/dev/null 2>&1; then
  aws iam create-instance-profile --instance-profile-name "$ROLE_NAME"
  aws iam add-role-to-instance-profile --instance-profile-name "$ROLE_NAME" --role-name "$ROLE_NAME"
  echo "Created instance profile. Waiting for it to propagate."
  sleep 15
fi

DB_PASSWORD=$(openssl rand -hex 24)
umask 077
ENV_FILE=$(mktemp)
cat > "$ENV_FILE" <<EOF
TWITCH_CLIENT_ID=${TWITCH_CLIENT_ID}
TWITCH_CLIENT_SECRET=${TWITCH_CLIENT_SECRET}
DATABASE_PASSWORD=${DB_PASSWORD}
EOF
aws ssm put-parameter --name "/${NAME}/env" --type SecureString --overwrite \
  --value "file://${ENV_FILE}" >/dev/null
rm -f "$ENV_FILE"
echo "Stored runtime environment in SSM /${NAME}/env"

AMI=$(aws ssm get-parameter \
  --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --query Parameter.Value --output text)
echo "AMI $AMI"

mapfile -t FREE_TYPES < <(aws ec2 describe-instance-types \
  --filters Name=free-tier-eligible,Values=true Name=processor-info.supported-architecture,Values=x86_64 \
  --query 'sort_by(InstanceTypes,&MemoryInfo.SizeInMiB)[].InstanceType' --output text | tr '\t' '\n')
ORDER=()
for prefer in t3.micro t2.micro; do
  for candidate in "${FREE_TYPES[@]}"; do
    if [ "$candidate" = "$prefer" ]; then
      ORDER+=("$candidate")
    fi
  done
done
for candidate in "${FREE_TYPES[@]}"; do
  case " ${ORDER[*]-} " in
    *" $candidate "*) ;;
    *) ORDER+=("$candidate") ;;
  esac
done
if [ "${#ORDER[@]}" -eq 0 ]; then
  echo "No free-tier x86_64 instance type is available in $REGION." >&2
  exit 1
fi
echo "Free tier types: ${ORDER[*]}"

USER_DATA=$(mktemp)
cat > "$USER_DATA" <<'EOF'
#!/bin/bash
set -euxo pipefail
exec > /var/log/twitch-boot.log 2>&1
export AWS_DEFAULT_REGION=us-east-2
dnf install -y docker git
systemctl enable --now docker
mkdir -p /usr/libexec/docker/cli-plugins
curl -fsSL -o /usr/libexec/docker/cli-plugins/docker-compose \
  https://github.com/docker/compose/releases/download/v2.32.4/docker-compose-linux-x86_64
chmod +x /usr/libexec/docker/cli-plugins/docker-compose
if ! swapon --show | grep -q /swapfile; then
  dd if=/dev/zero of=/swapfile bs=1M count=4096
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q /swapfile /etc/fstab || echo '/swapfile swap swap defaults 0 0' >> /etc/fstab
fi
if [ ! -d /opt/twitch/.git ]; then
  git clone https://github.com/WuhanUniversityZJF/Twitch-_Personalized_Twitch_Content_Recommendation_Engine.git /opt/twitch
fi
cd /opt/twitch
git fetch origin master
git checkout master
git pull --ff-only origin master
for i in $(seq 1 30); do
  if aws ssm get-parameter --region us-east-2 --name /twitch-plus/env --with-decryption \
      --query Parameter.Value --output text > /opt/twitch/.env; then
    break
  fi
  sleep 10
done
chmod 600 /opt/twitch/.env
test -s /opt/twitch/.env
docker compose up -d --build
for i in $(seq 1 100); do
  code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ || true)
  echo "local http $code"
  if [ "$code" = "200" ]; then
    touch /var/log/twitch-boot.done
    exit 0
  fi
  sleep 15
done
exit 1
EOF

IID=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=$NAME Name=instance-state-name,Values=pending,running \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ -z "$IID" ] || [ "$IID" = "None" ]; then
  IID=""
  LAUNCH_ERR=$(mktemp)
  for INSTANCE_TYPE in "${ORDER[@]}"; do
    echo "Trying instance type $INSTANCE_TYPE"
    if IID=$(aws ec2 run-instances \
      --image-id "$AMI" \
      --instance-type "$INSTANCE_TYPE" \
      --security-group-ids "$SG" \
      --iam-instance-profile "Name=${ROLE_NAME}" \
      --block-device-mappings '[{"DeviceName":"/dev/xvda","Ebs":{"VolumeSize":30,"VolumeType":"gp3","DeleteOnTermination":true}}]' \
      --metadata-options HttpTokens=required,HttpEndpoint=enabled \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${NAME}}]" \
      --user-data "file://${USER_DATA}" \
      --query 'Instances[0].InstanceId' --output text 2>"$LAUNCH_ERR"); then
      echo "Launched $IID on $INSTANCE_TYPE"
      break
    fi
    echo "Rejected $INSTANCE_TYPE"
    cat "$LAUNCH_ERR"
    IID=""
  done
  rm -f "$LAUNCH_ERR"
  if [ -z "$IID" ] || [ "$IID" = "None" ]; then
    echo "No free-tier instance type could be launched." >&2
    exit 1
  fi
else
  echo "Reusing instance $IID"
fi
rm -f "$USER_DATA"

ALLOC=$(aws ec2 describe-addresses \
  --filters Name=tag:Name,Values=$NAME \
  --query 'Addresses[0].AllocationId' --output text 2>/dev/null || true)
if [ -z "$ALLOC" ] || [ "$ALLOC" = "None" ]; then
  ALLOC=$(aws ec2 allocate-address --domain vpc \
    --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=${NAME}}]" \
    --query AllocationId --output text)
  echo "Allocated $ALLOC"
fi
ASSOC=$(aws ec2 describe-addresses --allocation-ids "$ALLOC" --query 'Addresses[0].AssociationId' --output text)
if [ -z "$ASSOC" ] || [ "$ASSOC" = "None" ]; then
  aws ec2 associate-address --allocation-id "$ALLOC" --instance-id "$IID" >/dev/null
fi
PUBLIC_IP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC" --query 'Addresses[0].PublicIp' --output text)
ORIGIN_DNS="ec2-$(echo "$PUBLIC_IP" | tr . -).${REGION}.compute.amazonaws.com"
echo "Origin $ORIGIN_DNS ($PUBLIC_IP)"

CACHE_POLICY=$(aws cloudfront list-cache-policies --type managed \
  --query "CachePolicyList.Items[?CachePolicy.CachePolicyConfig.Name=='CachingDisabled'].CachePolicy.Id | [0]" \
  --output text)
ORIGIN_POLICY=$(aws cloudfront list-origin-request-policies --type managed \
  --query "OriginRequestPolicyList.Items[?OriginRequestPolicy.OriginRequestPolicyConfig.Name=='AllViewer'].OriginRequestPolicy.Id | [0]" \
  --output text)

EXISTING=$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Comment=='Twitch+'].{Id:Id,Domain:DomainName} | [0]" \
  --output text 2>/dev/null || true)
if [ -n "$EXISTING" ] && [ "$EXISTING" != "None" ]; then
  CF_DOMAIN=$(echo "$EXISTING" | awk '{print $2}')
  echo "Reusing CloudFront $CF_DOMAIN"
else
  DIST_FILE=$(mktemp)
  cat > "$DIST_FILE" <<EOF
{
  "CallerReference": "${NAME}-$(date +%s)",
  "Comment": "Twitch+",
  "Enabled": true,
  "PriceClass": "PriceClass_100",
  "HttpVersion": "http2",
  "IsIPV6Enabled": true,
  "Origins": {
    "Quantity": 1,
    "Items": [{
      "Id": "twitch-plus-origin",
      "DomainName": "${ORIGIN_DNS}",
      "CustomOriginConfig": {
        "HTTPPort": 8080,
        "HTTPSPort": 443,
        "OriginProtocolPolicy": "http-only",
        "OriginSslProtocols": {"Quantity": 1, "Items": ["TLSv1.2"]},
        "OriginReadTimeout": 60,
        "OriginKeepaliveTimeout": 5
      }
    }]
  },
  "DefaultCacheBehavior": {
    "TargetOriginId": "twitch-plus-origin",
    "ViewerProtocolPolicy": "redirect-to-https",
    "AllowedMethods": {
      "Quantity": 7,
      "Items": ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"],
      "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}
    },
    "Compress": true,
    "CachePolicyId": "${CACHE_POLICY}",
    "OriginRequestPolicyId": "${ORIGIN_POLICY}"
  },
  "Restrictions": {"GeoRestriction": {"RestrictionType": "none", "Quantity": 0}},
  "ViewerCertificate": {"CloudFrontDefaultCertificate": true}
}
EOF
  CF_DOMAIN=$(aws cloudfront create-distribution \
    --distribution-config "file://${DIST_FILE}" \
    --query 'Distribution.DomainName' --output text)
  rm -f "$DIST_FILE"
  echo "Created CloudFront $CF_DOMAIN"
fi

echo "Waiting for the instance to register with Systems Manager."
for i in $(seq 1 40); do
  PING=$(aws ssm describe-instance-information \
    --filters Key=InstanceIds,Values="$IID" \
    --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
  echo "ssm $i $PING"
  if [ "$PING" = "Online" ]; then
    break
  fi
  sleep 15
done

echo "Waiting for the app to answer on the instance."
READY=0
for i in $(seq 1 80); do
  PARAMS=$(mktemp)
  cat > "$PARAMS" <<'JSON'
{"commands":["tail -n 30 /var/log/twitch-boot.log 2>/dev/null || true","code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/ || true); echo HEALTH=$code"]}
JSON
  CMD_ID=$(aws ssm send-command --instance-ids "$IID" \
    --document-name AWS-RunShellScript \
    --parameters "file://${PARAMS}" \
    --query Command.CommandId --output text)
  rm -f "$PARAMS"
  sleep 8
  STATUS=$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$IID" \
    --query Status --output text 2>/dev/null || echo Pending)
  echo "check $i $STATUS"
  if [ "$STATUS" = "Success" ]; then
    OUT=$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$IID" \
      --query StandardOutputContent --output text)
    echo "$OUT"
    if echo "$OUT" | grep -q 'HEALTH=200'; then
      READY=1
      break
    fi
  fi
  sleep 20
done

if [ "$READY" != "1" ]; then
  echo "The app did not return HTTP 200 in time. Instance $IID is still running." >&2
  echo "LIVE_URL=https://${CF_DOMAIN}"
  exit 1
fi

echo "LIVE_URL=https://${CF_DOMAIN}"
echo "INSTANCE_ID=${IID}"
echo "ORIGIN=${ORIGIN_DNS}"
