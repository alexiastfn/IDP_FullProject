#!/bin/bash

set -e

# ========== CONFIG ==========
NETWORK_NAME="dind-net"
STACK_FILE="swarm_docker-compose.yml"
STACK_NAME="idp_stack"
MANAGER_NAME="swarm-manager"
WORKER1_NAME="swarm-worker1"
WORKER2_NAME="swarm-worker2"
DOCKER_CONFIG_FILE="./config.json"

# ========== CLEANUP ==========
echo "[*] Removing existing containers (if any)..."
for c in $MANAGER_NAME $WORKER1_NAME $WORKER2_NAME; do
  if docker ps -a --format '{{.Names}}' | grep -q "^$c$"; then
    echo "  [-] Removing container: $c"
    docker rm -f $c
  fi
done

if docker network inspect $NETWORK_NAME &>/dev/null; then
  echo "[*] Removing existing network $NETWORK_NAME..."
  docker network rm $NETWORK_NAME
fi

# ========== CLEAN DOCKER RESOURCES TO AVOID DISK BLOAT ==========
echo "[*] Pruning unused Docker resources..."
docker system prune -af --volumes

# ========== CREATE NETWORK ==========
echo "[*] Creating Docker bridge network '$NETWORK_NAME'..."
docker network create --driver bridge $NETWORK_NAME

# ========== START CONTAINERS ==========
echo "[*] Starting Docker-in-Docker containers..."
docker run -d --privileged \
  --name $MANAGER_NAME \
  --hostname manager \
  --network $NETWORK_NAME \
  -p 8000:8000 -p 8001:8001 -p 3000:3000 -p 9090:9090 -p 9000:9000 -p 8081:80 \
  docker:dind

docker run -d --privileged \
  --name $WORKER1_NAME \
  --hostname worker1 \
  --network $NETWORK_NAME \
  docker:dind

docker run -d --privileged \
  --name $WORKER2_NAME \
  --hostname worker2 \
  --network $NETWORK_NAME \
  docker:dind

# ========== WAIT FOR DOCKER TO BE READY ==========
echo "[*] Waiting for Docker daemons to be ready..."
sleep 15

# ========== COPY DOCKER CONFIG TO ALL NODES ==========
if [ -f "$DOCKER_CONFIG_FILE" ]; then
  echo "[*] Copying Docker Hub credentials to all nodes..."
  for c in $MANAGER_NAME $WORKER1_NAME $WORKER2_NAME; do
    docker exec -it $c mkdir -p /root/.docker
    docker cp "$DOCKER_CONFIG_FILE" $c:/root/.docker/config.json
  done
else
  echo "[!] ERROR: Docker config '$DOCKER_CONFIG_FILE' not found!"
  echo "    Please login first using 'docker login' and copy ~/.docker/config.json here."
  exit 1
fi

# ========== INIT SWARM ==========
echo "[*] Getting manager IP..."
MANAGER_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $MANAGER_NAME)

echo "[*] Initializing Swarm on manager at IP $MANAGER_IP..."
docker exec -it $MANAGER_NAME docker swarm init --advertise-addr $MANAGER_IP

# ========== GET JOIN TOKEN ==========
JOIN_TOKEN=$(docker exec -it $MANAGER_NAME docker swarm join-token worker -q | tr -d '\r')
JOIN_CMD="docker swarm join --token $JOIN_TOKEN $MANAGER_IP:2377"

# ========== JOIN WORKERS ==========
echo "[*] Joining workers to the swarm..."
docker exec -it $WORKER1_NAME $JOIN_CMD
docker exec -it $WORKER2_NAME $JOIN_CMD

# ========== VERIFY CLUSTER ==========
echo "[*] Cluster nodes:"
docker exec -it $MANAGER_NAME docker node ls

# ========== PULL IMAGES ON ALL NODES ==========
echo "[*] Pulling required images on all swarm nodes..."
ALL_IMAGES=(
  alexiastfn/idp_kong
  alexiastfn/idp_userservicedb
  alexiastfn/idp_userservice
  alexiastfn/idp_presenceservicedb
  alexiastfn/idp_presenceservice
  alexiastfn/idp_channelservicedb
  alexiastfn/idp_channelservice
  alexiastfn/idp_loki
  alexiastfn/idp_promtail
  alexiastfn/idp_prometheus
  grafana/grafana
  portainer/portainer-ce
  dpage/pgadmin4
  gcr.io/cadvisor/cadvisor
)

for node in $MANAGER_NAME $WORKER1_NAME $WORKER2_NAME; do
  for image in "${ALL_IMAGES[@]}"; do
    echo "  - $node pulling $image"
    docker exec -it $node docker pull $image
  done
done

# ========== CLEAN STALE OVERLAY NETWORKS ==========
echo "[*] Removing previous overlay networks (if any)..."
docker exec -it $MANAGER_NAME sh -c \
  "docker network ls --filter name=${STACK_NAME}_ --format '{{.Name}}' | xargs -r docker network rm || true"

# ========== COPY STACK FILE ==========
echo "[*] Copying stack file to manager..."
docker cp $STACK_FILE $MANAGER_NAME:/stack.yml

# ========== DEPLOY STACK ==========
echo "[*] Deploying stack '$STACK_NAME'..."
docker exec -it $MANAGER_NAME docker stack deploy -c /stack.yml $STACK_NAME

echo "[✓] Swarm stack deployed successfully."