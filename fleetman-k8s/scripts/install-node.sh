#!/usr/bin/env bash
# Preparation d'un noeud Kubernetes (a lancer sur LES 3 VMs : master, worker1, worker2)
# Ubuntu Server 24.04 - containerd + kubeadm/kubelet/kubectl
# Usage : sudo bash install-node.sh
set -euo pipefail

K8S_VERSION="v1.35"

# 1) Desactiver le swap (obligatoire pour kubelet)
swapoff -a
sed -i '/ swap / s/^\(.*\)$/#\1/' /etc/fstab

# 2) Modules noyau + parametres reseau necessaires au reseau des pods
cat > /etc/modules-load.d/k8s.conf <<EOF
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

cat > /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system

# 3) Runtime de conteneurs : containerd (avec le driver cgroup systemd)
apt-get update
apt-get install -y containerd apt-transport-https ca-certificates curl gpg nfs-common
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd

# 4) Depot officiel Kubernetes + kubeadm, kubelet, kubectl
mkdir -p /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list
apt-get update
apt-get install -y kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl
systemctl enable kubelet

echo "Noeud pret. Versions :"
kubeadm version -o short
containerd --version
