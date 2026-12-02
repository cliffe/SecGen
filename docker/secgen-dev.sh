#!/bin/bash
# Run the SecGen KubeVirt development container (docker/Dockerfile.dev: Ruby, kubectl, virtctl,
# and Vagrant with the vagrant-kubevirt plugin, which builds the labs). By default it is a
# pod in the Kubernetes cluster on this machine, so the machine needs nothing but kubectl:
# the image is built in the cluster too. --docker runs it with Docker/Podman instead.
# Either way the checkout is mounted at /secgen and commands run as you, so projects/ and
# your edits stay on the host.
#
#   docker/secgen-dev.sh start | stop | shell        # the pod (builds the image if needed)
#   docker/secgen-dev.sh run -s scenarios/...        # = ruby secgen.rb ... in it
#   docker/secgen-dev.sh <command ...>               # any other command, in /secgen
#   docker/secgen-dev.sh --docker start | stop | shell | run ... | <command ...> | build
#
# Kubernetes: a Deployment in namespace secgen-dev, on the RKE2 cluster on this machine
# (scripts/kubevirt-rke2-setup --dev-container sets one up): the checkout is a hostPath, and
# the image is built by a BuildKit Job that imports it into the node's containerd. The
# kubeconfig is $KUBECONFIG, else the setup script's ~/.kube/rke2.yaml (or, as root, RKE2's
# own); anything that is not a cluster with a node on this machine is refused, and the pods
# are pinned to that node. Its service account is bound to cluster-admin (SecGen creates lab
# namespaces, VMs, networks, ...), so it needs no kubeconfig. `stop` deletes the namespace;
# lab namespaces are untouched.
# --docker: uses the host's network and its ~/.kube (config and rke2.yaml), so a cluster on
# 127.0.0.1:6443 works as it does from the host.
set -e

repo=$(cd "$(dirname "$0")/.." && pwd)
name=${SECGEN_CONTAINER:-secgen-dev}
k8s_ns=${SECGEN_DEV_NAMESPACE:-secgen-dev}
host_uid=${HOST_UID:-$(id -u)}
host_gid=${HOST_GID:-$(id -g)}
# Golden image boxes that SecGen downloads (lib/helpers/kubevirt_golden.rb), kept on the host
# so a new container does not download them again: the host user's ~/.cache/secgen/boxes
box_cache=${SECGEN_BOX_CACHE_HOST:-$(getent passwd "$host_uid" | cut -d: -f6)/.cache/secgen/boxes}
BUILDKIT_VERSION=${BUILDKIT_VERSION:-v0.35.1}
# RKE2's containerd and its ctr, on the node (the BuildKit Job mounts them)
RKE2_BIN=/var/lib/rancher/rke2/bin
CONTAINERD_SOCK=/run/k3s/containerd/containerd.sock

die() { echo "secgen-dev: $*" >&2; exit 1; }

mode=k8s
if [ "${1:-}" = --docker ]; then mode=docker; shift; fi

# Tagged by content, so an unchanged image is never rebuilt
image() {
  local sum
  sum=$(cd "$repo" && cat docker/Dockerfile.dev docker/entrypoint.sh Gemfile Gemfile.lock | sha256sum | cut -c1-12)
  echo "docker.io/library/secgen-dev:$sum"
}

# ---------------------------------------------------------------- Kubernetes (default)

# The local cluster's kubeconfig, unless KUBECONFIG says otherwise: never the ambient
# ~/.kube/config, which may well be some other cluster
k8s_kubeconfig() {
  [ -z "${KUBECONFIG:-}" ] || return 0
  if [ -r "$HOME/.kube/rke2.yaml" ]; then export KUBECONFIG=$HOME/.kube/rke2.yaml
  elif [ -r /etc/rancher/rke2/rke2.yaml ]; then export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
  else die "no kubeconfig for this machine's cluster: ~/.kube/rke2.yaml is missing (scripts/kubevirt-rke2-setup writes it; or set KUBECONFIG)"
  fi
}

# Refuse any cluster without a node on this machine (the checkout and containerd are
# hostPaths), and find that node: sets node
k8s_local_node() {
  command -v kubectl >/dev/null || die "kubectl not found"
  k8s_kubeconfig
  local nodes mine n ip
  nodes=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}') ||
    die "cannot reach the cluster in $KUBECONFIG"
  mine=" $(ip -o addr show | awk '{sub(/\/.*/, "", $4); printf "%s ", $4}')"
  node=
  while read -r n ip; do
    case $mine in *" $ip "*) node=$n; break ;; esac
  done <<<"$nodes"
  [ -n "$node" ] || die "the cluster in $KUBECONFIG ($(kubectl config current-context)) has no node on this machine; refusing (nodes: $(echo $nodes))"
}

k8s_base() {
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $k8s_ns
  labels:
    # hostPath mounts, and the privileged BuildKit Job
    pod-security.kubernetes.io/enforce: privileged
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: secgen-dev
  namespace: $k8s_ns
---
# SecGen creates and deletes lab namespaces, VMs, DataVolumes, NetworkAttachmentDefinitions
# and Kube-OVN VPCs/subnets, and grants clones from the golden namespace: a development
# cluster's admin. Do not deploy this to a shared cluster.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: $k8s_ns-cluster-admin
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
- kind: ServiceAccount
  name: secgen-dev
  namespace: $k8s_ns
EOF
}

# Build the image with BuildKit in a Job and import it into the node's containerd (k8s.io
# namespace, where the kubelet finds it). The Job exits at once if the image is already there.
k8s_build() {
  local img=$1 job=secgen-dev-build
  kubectl -n "$k8s_ns" delete job "$job" --ignore-not-found --wait=true >/dev/null
  kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  namespace: $k8s_ns
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 86400
  template:
    spec:
      restartPolicy: Never
      nodeSelector: {kubernetes.io/hostname: "$node"}
      containers:
      - name: buildkit
        image: docker.io/moby/buildkit:$BUILDKIT_VERSION
        securityContext:
          privileged: true
        env:
        - {name: IMAGE, value: "$img"}
        command:
        - sh
        - -ec
        - |
          ctr() { /rke2-bin/ctr --address /containerd.sock -n k8s.io "\$@"; }
          if ctr images ls -q | grep -qxF "\$IMAGE"; then echo "\$IMAGE is already built"; exit 0; fi
          buildctl-daemonless.sh build --frontend dockerfile.v0 \\
            --local context=/secgen --local dockerfile=/secgen/docker --opt filename=Dockerfile.dev \\
            --output "type=docker,name=\$IMAGE,dest=/var/lib/buildkit/secgen-dev.tar"
          ctr images import /var/lib/buildkit/secgen-dev.tar
          rm -f /var/lib/buildkit/secgen-dev.tar
          echo "\$IMAGE built and imported"
        volumeMounts:
        - {name: checkout, mountPath: /secgen, readOnly: true}
        - {name: rke2-bin, mountPath: /rke2-bin, readOnly: true}
        - {name: containerd-sock, mountPath: /containerd.sock}
        - {name: cache, mountPath: /var/lib/buildkit}
      volumes:
      - name: checkout
        hostPath: {path: "$repo", type: Directory}
      - name: rke2-bin
        hostPath: {path: "$RKE2_BIN", type: Directory}
      - name: containerd-sock
        hostPath: {path: "$CONTAINERD_SOCK", type: Socket}
      # BuildKit's layer cache, kept on the node so rebuilds after a Gemfile change are quick
      - name: cache
        hostPath: {path: /var/lib/rancher/secgen-dev-buildkit, type: DirectoryOrCreate}
EOF
  echo "secgen-dev: building $img in the cluster (the first build takes ~10 min)"
  local started=$((SECONDS + 600)) deadline=$((SECONDS + 3600)) status
  # Follow the build's log once its pod has started, then read the Job's outcome
  until kubectl -n "$k8s_ns" logs -f "job/$job" 2>/dev/null; do
    status=$(kubectl -n "$k8s_ns" get job "$job" -o jsonpath='{.status.failed}')
    [ -z "$status" ] || break
    if ((SECONDS >= started)); then
      kubectl -n "$k8s_ns" describe pod -l "job-name=$job" | tail -15 >&2
      die "the build Job's pod did not start within 10 minutes"
    fi
    sleep 3
  done
  until status=$(kubectl -n "$k8s_ns" get job "$job" -o jsonpath='{.status.succeeded}/{.status.failed}') \
        && [ "$status" != / ]; do
    ((SECONDS < deadline)) || die "timed out waiting for the build Job"
    sleep 2
  done
  [ "${status%/*}" = 1 ] || {
    kubectl -n "$k8s_ns" describe "job/$job" | tail -15 >&2
    die "the image build failed (kubectl -n $k8s_ns logs job/$job)"
  }
}

# The box cache, owned by the host user (who the commands in the container run as)
make_box_cache() {
  mkdir -p "$box_cache"
  if [ "$(id -u)" = 0 ]; then chown "$host_uid:$host_gid" "$box_cache" "$(dirname "$box_cache")"; fi
}

k8s_start() {
  local img; img=$(image)
  make_box_cache
  k8s_base
  k8s_build "$img"
  # Not containerd's AppArmor profile (Ubuntu): commands come in by kubectl exec, which labels
  # them apart from the container, and the profile then refuses signals between them, so SecGen
  # could not stop the port-forwards it starts. This pod is cluster-admin already; the profile
  # would add little. securityContext.appArmorProfile is Kubernetes 1.30+; older clusters
  # reject the field, and take the (since deprecated) annotation instead.
  local minor apparmor_annotation='' apparmor_context=''
  minor=$(kubectl get --raw /version | sed -n 's/.*"minor": *"\([0-9]*\).*/\1/p')
  if [ "${minor:-0}" -ge 30 ]; then
    apparmor_context='
        securityContext:
          appArmorProfile: {type: Unconfined}'
  else
    apparmor_annotation='
      annotations:
        container.apparmor.security.beta.kubernetes.io/secgen: unconfined'
  fi
  kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: secgen-dev
  namespace: $k8s_ns
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: secgen-dev
  template:
    metadata:
      labels:
        app: secgen-dev$apparmor_annotation
    spec:
      serviceAccountName: secgen-dev
      nodeSelector: {kubernetes.io/hostname: "$node"}
      terminationGracePeriodSeconds: 2
      containers:
      - name: secgen
        image: $img
        # Built on the node by the Job above, never pulled
        imagePullPolicy: Never
        args: [sleep, infinity]$apparmor_context
        env:
        - {name: HOST_UID, value: "$host_uid"}
        - {name: HOST_GID, value: "$host_gid"}
        volumeMounts:
        - {name: checkout, mountPath: /secgen}
        - {name: home, mountPath: /home/secgen}
        - {name: box-cache, mountPath: /home/secgen/.cache/secgen/boxes}
      volumes:
      - name: checkout
        hostPath: {path: "$repo", type: Directory}
      - name: home
        emptyDir: {}
      - name: box-cache
        hostPath: {path: "$box_cache", type: Directory}
EOF
  kubectl -n "$k8s_ns" rollout status deploy/secgen-dev --timeout=300s
}

k8s_running() {
  [ "$(kubectl -n "$k8s_ns" get deploy secgen-dev -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ] &&
    [ "$(kubectl -n "$k8s_ns" get deploy secgen-dev -o jsonpath='{.spec.template.spec.containers[0].image}')" = "$(image)" ]
}

k8s_stop() {
  kubectl delete clusterrolebinding "$k8s_ns-cluster-admin" --ignore-not-found
  kubectl delete namespace "$k8s_ns" --ignore-not-found
}

exec_k8s() {
  k8s_running || k8s_start
  local tty=-i
  [ -t 0 ] && [ -t 1 ] && tty=-it
  kubectl -n "$k8s_ns" exec $tty deploy/secgen-dev -- /usr/local/bin/secgen-entrypoint "$@"
}

# ---------------------------------------------------------------- --docker

builder() {
  if [ -n "${SECGEN_BUILDER:-}" ]; then echo "$SECGEN_BUILDER"
  elif command -v docker >/dev/null; then echo docker
  elif command -v podman >/dev/null; then echo podman
  else die "neither docker nor podman is installed (without --docker, the container runs in Kubernetes)"; fi
}

build() {
  local b img; b=$(builder); img=$(image)
  if "$b" image inspect "$img" >/dev/null 2>&1; then return 0; fi
  "$b" build -f "$repo/docker/Dockerfile.dev" -t "$img" "$repo"
}

running() { [ "$("$(builder)" inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ]; }

start() {
  running && return 0
  local b img userns=(); b=$(builder); img=$(image)
  build
  "$b" rm -f "$name" >/dev/null 2>&1 || true
  mkdir -p "$HOME/.kube"
  make_box_cache
  # Rootless podman: map the host user to itself, or files written to the checkout would
  # belong to a subordinate uid
  if [ "$b" = podman ] && [ "$(id -u)" != 0 ]; then userns=(--userns=keep-id); fi
  "$b" run -d --name "$name" --network host "${userns[@]}" \
    -e HOST_UID="$host_uid" -e HOST_GID="$host_gid" \
    -e KUBECONFIG=/home/secgen/.kube/config:/home/secgen/.kube/rke2.yaml \
    -v "$repo":/secgen -v "$HOME/.kube":/home/secgen/.kube \
    -v "$box_cache":/home/secgen/.cache/secgen/boxes \
    "$img" sleep infinity >/dev/null
  echo "secgen-dev: container '$name' started ($img)"
}

stop() { "$(builder)" rm -f "$name" >/dev/null && echo "secgen-dev: container '$name' stopped"; }

exec_local() {
  start
  local tty=-i
  [ -t 0 ] && [ -t 1 ] && tty=-it
  "$(builder)" exec $tty -e HOST_UID="$host_uid" -e HOST_GID="$host_gid" -w /secgen "$name" \
    /usr/local/bin/secgen-entrypoint "$@"
}

# ----------------------------------------------------------------

if [ "$mode" = k8s ]; then
  case "${1:-}" in ""|-h|--help) ;; *) k8s_local_node ;; esac
  do_start=k8s_start do_stop=k8s_stop do_exec=exec_k8s do_build=
else
  do_start=start do_stop=stop do_exec=exec_local do_build=build
fi
case "${1:-}" in
  ""|-h|--help) sed -n '2,/^set -e/{/^#/{s/^# \{0,1\}//;p}}' "$0" ;;
  start) $do_start ;;
  stop) $do_stop ;;
  shell) $do_exec bash ;;
  build) [ -n "$do_build" ] || die "build is --docker only (start builds the image in the cluster)"; $do_build ;;
  # secgen.rb's commands (and its options, which may come first)
  run|r|build-project|p|build-vms|v|create-forensic-image|*-post-build|kubevirt-*|\
  test-scenario|test-module|destroy-project|list-scenarios|list-projects|delete-all-projects|-*)
    $do_exec ruby secgen.rb "$@" ;;
  *) $do_exec "$@" ;;
esac
