# Mini-projet 4KUBE - Déploiement de Fleetman sur un cluster Kubernetes kubeadm

Groupe : NOM Prénom 1 - NOM Prénom 2 - NOM Prénom 3

## Sommaire

1. Contenu du rendu
2. Choix techniques
3. Architecture du cluster
4. Création des 3 VMs
5. Préparation des 3 noeuds
6. Initialisation du master
7. Réseau des pods (Calico)
8. Ajout des 2 workers
9. Stockage partagé NFS pour MongoDB
10. Déploiement de l'application
11. Vérifications et test de panne d'un worker
12. Dépannage
13. Preuves (captures)

---

## 1. Contenu du rendu

```
fleetman-k8s/
  DOCUMENTATION.md            ce document
  manifests/                  un fichier par composant (Deployment + Service)
    mongodb.yaml              PVC + Deployment + Service ClusterIP
    queue.yaml                Deployment + Service ClusterIP
    position-simulator.yaml   Deployment + Service ClusterIP
    position-tracker.yaml     Deployment + Service ClusterIP
    api-gateway.yaml          Deployment + Service ClusterIP
    webapp.yaml               Deployment + Service NodePort 30080
    network-policies.yaml     isolation réseau entre composants
  storage/
    pv-nfs.yaml               PersistentVolume NFS (cluster kubeadm)
    pv-hostpath.yaml          PersistentVolume hostPath (test sur Docker Desktop)
  scripts/
    install-node.sh           préparation d'un noeud (containerd + kubeadm)
```

Correspondance avec le barème (trucks-xxx) : on a gardé les noms du fichier Docker Compose (fleetman-xxx) car les images, avec le profil `production-microservice`, contactent les autres composants par ces noms DNS (fleetman-queue, fleetman-mongodb, fleetman-position-tracker, fleetman-api-gateway).

| Barème | Deployment / Service |
|---|---|
| trucks-position-simulator | fleetman-position-simulator |
| trucks-queue | fleetman-queue |
| trucks-position-tracker | fleetman-position-tracker |
| trucks-api-gateway | fleetman-api-gateway |
| trucks-web-app | fleetman-webapp |
| MongoDB | fleetman-mongodb + mongo-pvc + mongo-pv |

## 2. Choix techniques

### Passage du Docker Compose à Kubernetes

- Un Deployment + un Service par conteneur du Compose.
- `SPRING_PROFILES_ACTIVE=production-microservice` pour simulator, tracker et gateway.
- Image web-app en `1.0.0` (et non `1.0.0-dockercompose`).
- Les `ports:` du Compose ne sont pas recopiés : dans Kubernetes, seul ce qui doit être joint par le navigateur est exposé.

### Isolation des composants

| Composant | Type de Service | Qui peut le joindre (NetworkPolicy) |
|---|---|---|
| fleetman-webapp | NodePort 30080 (externe) | tout le monde, port 80 |
| fleetman-api-gateway | ClusterIP (interne) | webapp uniquement |
| fleetman-position-tracker | ClusterIP (interne) | api-gateway uniquement |
| fleetman-queue | ClusterIP (interne) | simulator et tracker, port 61616 |
| fleetman-mongodb | ClusterIP (interne) | tracker uniquement |
| fleetman-position-simulator | ClusterIP (interne) | personne (il ne fait qu'émettre) |

- Seule l'application web est accessible depuis l'extérieur du cluster. La base, la queue et les API ne sont pas exposées (contrairement au Compose qui publiait 27017, 61616, 8161...).
- `network-policies.yaml` bloque tout le trafic entrant vers les pods du projet (label `projet: fleetman`) puis n'ouvre que les flux nécessaires. Elles sont appliquées par Calico.
- Le master garde son taint `NoSchedule` : aucun pod applicatif ne tourne sur le control plane.
- Pour la console d'admin ActiveMQ (debug) : `kubectl port-forward svc/fleetman-queue 8161:8161` puis http://localhost:8161.

### Persistance de MongoDB

- `mongo-pvc` (2 Gi, storageClassName `fleetman-storage`) monté sur `/data/db`.
- Sur le cluster : `mongo-pv` est un partage NFS hébergé par le master. Les données ne dépendent donc d'aucun worker : si le worker de MongoDB tombe, le pod redémarre sur l'autre worker et retrouve ses données.
- Pour tester en local sur Docker Desktop (1 noeud) : `pv-hostpath.yaml`, comme dans le cours.
- `persistentVolumeReclaimPolicy: Retain` : supprimer le PVC ne supprime pas les données.
- Stratégie `Recreate` : jamais deux mongod sur les mêmes fichiers.

### Disponibilité si un worker tombe

- webapp, api-gateway et position-tracker : 2 replicas, avec une `podAntiAffinity` pour qu'il y en ait un sur chaque worker. Si un worker tombe, l'autre replica continue de répondre.
- queue, simulator et mongodb : 1 seul replica (2 queues ou 2 simulateurs casseraient le fonctionnement, 2 mongod ne peuvent pas partager les mêmes fichiers). Pour eux, on réduit le délai de replanification : `tolerationSeconds: 30` sur `node.kubernetes.io/unreachable` et `not-ready` (300 s par défaut).
- Le NodePort 30080 répond sur l'IP de n'importe quel noeud : si worker1 tombe, on passe par l'IP de worker2 ou du master.
- `readinessProbe` TCP : un pod ne reçoit du trafic que quand son application écoute vraiment.

### Images et architecture processeur (important)

Les tags donnés dans le sujet (`1.0.1` et `web-app:1.0.0`) sont publiés sur Docker Hub uniquement en **arm64** (Mac Apple Silicon). Les images en **amd64** (PC Intel/AMD) sont les tags `1.1.0`. `mongo:3.6.23` existe dans les deux architectures.

Les manifestes utilisent les tags du sujet. Sur un cluster ou un Docker Desktop **amd64**, lancer avant le déploiement (depuis le dossier `fleetman-k8s`) :

Linux / macOS / Git Bash :
```
sed -i.bak -e 's#:1\.0\.1$#:1.1.0#' -e 's#web-app:1\.0\.0$#web-app:1.1.0#' manifests/*.yaml
```

PowerShell :
```
Get-ChildItem manifests\*.yaml | ForEach-Object { (Get-Content $_) -replace ':1\.0\.1$',':1.1.0' -replace 'web-app:1\.0\.0$','web-app:1.1.0' | Set-Content $_ }
```

Symptôme si on se trompe d'architecture : pods en `CrashLoopBackOff` avec `exec format error` dans `kubectl logs`.

## 3. Architecture du cluster

- Outil : **kubeadm** (Kubernetes v1.35), runtime **containerd**, CNI **Calico**.
- OS : Ubuntu Server 24.04 LTS sur les 3 VMs.

| VM | Rôle | vCPU | RAM | Disque | IP (VirtualBox) |
|---|---|---|---|---|---|
| k8s-master | control plane + serveur NFS | 2 | 2 Go | 15 Go | 192.168.56.10 |
| k8s-worker1 | worker | 2 | 3 Go | 15 Go | 192.168.56.11 |
| k8s-worker2 | worker | 2 | 3 Go | 15 Go | 192.168.56.12 |

Réseau des pods : `10.244.0.0/16` (choisi pour ne pas chevaucher le réseau des VMs).

Chaque worker doit pouvoir faire tourner toute l'application seul (cas de panne de l'autre) : 3 Go de RAM minimum par worker.

## 4. Création des 3 VMs

Choisir UNE des deux options.

### Option A - Mac Apple Silicon (M1/M2) avec Multipass

Les VMs sont en arm64 : les images du sujet tournent sans modification.

Sur le Mac (Terminal) :
```
brew install --cask multipass
multipass launch 24.04 --name k8s-master  --cpus 2 --memory 2G --disk 15G
multipass launch 24.04 --name k8s-worker1 --cpus 2 --memory 3G --disk 15G
multipass launch 24.04 --name k8s-worker2 --cpus 2 --memory 3G --disk 15G
multipass list
```

Noter les 3 IP affichées par `multipass list` (en général 192.168.64.x). Dans la suite, remplacer 192.168.56.10/11/12 par ces IP et 192.168.56.0/24 par 192.168.64.0/24.

Copier le projet sur les VMs :
```
multipass transfer -r fleetman-k8s k8s-master:/home/ubuntu/
multipass transfer fleetman-k8s/scripts/install-node.sh k8s-worker1:/home/ubuntu/
multipass transfer fleetman-k8s/scripts/install-node.sh k8s-worker2:/home/ubuntu/
```

Ouvrir un shell sur une VM : `multipass shell k8s-master` (idem worker1, worker2).

Avec Multipass il n'y a qu'une carte réseau : ignorer les étapes marquées "VirtualBox uniquement".

### Option B - PC Windows/Linux avec VirtualBox

Les VMs sont en amd64 : appliquer le `sed` de la partie 2 (tags 1.1.0).

1. VirtualBox > Fichier > Outils > Gestionnaire de réseau > Réseaux privés hôte : vérifier qu'il existe un réseau `192.168.56.1/24` (DHCP désactivé).
2. Créer une VM Ubuntu Server 24.04 (2 vCPU, 2 Go, 15 Go) avec 2 cartes : Carte 1 = NAT (Internet), Carte 2 = Réseau privé hôte. Cocher "Install OpenSSH server" pendant l'installation.
3. Cloner la VM 2 fois (Clone intégral, "Générer de nouvelles adresses MAC") pour les workers, et passer leur RAM à 3 Go.
4. Sur chaque VM, fixer le nom et l'IP de la 2e carte (exemple pour worker1) :

```
sudo hostnamectl set-hostname k8s-worker1
sudo tee /etc/netplan/60-hostonly.yaml <<EOF
network:
  version: 2
  ethernets:
    enp0s8:
      dhcp4: false
      addresses: [192.168.56.11/24]
EOF
sudo chmod 600 /etc/netplan/60-hostonly.yaml
sudo netplan apply
```

Clones : régénérer l'identifiant machine, sinon les 3 noeuds ont le même :
```
sudo rm /etc/machine-id && sudo systemd-machine-id-setup && sudo reboot
```

5. Depuis le PC : `scp -r fleetman-k8s <user>@192.168.56.10:~/` et `scp fleetman-k8s/scripts/install-node.sh <user>@192.168.56.11:~/` (idem .12).

### Sur les 3 VMs (les deux options)

Ajouter les 3 noeuds dans `/etc/hosts` (avec vos IP) :
```
sudo tee -a /etc/hosts <<EOF
192.168.56.10 k8s-master
192.168.56.11 k8s-worker1
192.168.56.12 k8s-worker2
EOF
```

## 5. Préparation des 3 noeuds

Sur **k8s-master, k8s-worker1 et k8s-worker2** :
```
sudo bash install-node.sh
```
(sur le master : `sudo bash ~/fleetman-k8s/scripts/install-node.sh`)

Le script : désactive le swap, charge `overlay` et `br_netfilter`, active l'IP forwarding, installe containerd (driver cgroup systemd), ajoute le dépôt pkgs.k8s.io v1.35, installe kubelet/kubeadm/kubectl (bloqués en version) et `nfs-common` (client NFS pour le volume MongoDB).

**VirtualBox uniquement** : forcer kubelet à utiliser l'IP du réseau privé (sinon les 3 noeuds annoncent la même IP NAT 10.0.2.15). Sur chaque VM avec son IP :
```
echo "KUBELET_EXTRA_ARGS=--node-ip=192.168.56.11" | sudo tee /etc/default/kubelet
sudo systemctl restart kubelet
```

## 6. Initialisation du master

Sur **k8s-master** :
```
sudo kubeadm init \
  --apiserver-advertise-address=192.168.56.10 \
  --pod-network-cidr=10.244.0.0/16 \
  --node-name k8s-master
```

Configurer kubectl pour l'utilisateur courant :
```
mkdir -p $HOME/.kube
sudo cp /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
kubectl get nodes
```
Le master apparaît en `NotReady` : normal tant que le CNI n'est pas installé.

## 7. Réseau des pods (Calico)

Sur **k8s-master** :
```
curl -LO https://raw.githubusercontent.com/projectcalico/calico/v3.30.0/manifests/calico.yaml
sed -i 's|# - name: CALICO_IPV4POOL_CIDR|- name: CALICO_IPV4POOL_CIDR|; s|#   value: "192.168.0.0/16"|  value: "10.244.0.0/16"|' calico.yaml
grep -A1 CALICO_IPV4POOL_CIDR calico.yaml
kubectl apply -f calico.yaml
```

**VirtualBox uniquement** : dire à Calico d'utiliser la carte du réseau privé :
```
kubectl set env daemonset/calico-node -n kube-system IP_AUTODETECTION_METHOD=cidr=192.168.56.0/24
```

Attendre que tout soit `Running` et le master `Ready` :
```
kubectl get pods -n kube-system -w
kubectl get nodes
```

Calico a été choisi (plutôt que Flannel) car il applique les NetworkPolicies.

## 8. Ajout des 2 workers

Sur **k8s-master**, générer la commande d'ajout :
```
kubeadm token create --print-join-command
```

Copier la commande affichée et la lancer avec `sudo` sur **k8s-worker1** puis **k8s-worker2** :
```
sudo kubeadm join 192.168.56.10:6443 --token xxxx --discovery-token-ca-cert-hash sha256:xxxx
```

Sur **k8s-master** :
```
kubectl label node k8s-worker1 node-role.kubernetes.io/worker=worker
kubectl label node k8s-worker2 node-role.kubernetes.io/worker=worker
kubectl get nodes -o wide
```
Résultat attendu : 3 noeuds `Ready`, rôles `control-plane`, `worker`, `worker`.

## 9. Stockage partagé NFS pour MongoDB

Sur **k8s-master** (serveur NFS) :
```
sudo apt-get install -y nfs-kernel-server
sudo mkdir -p /srv/nfs/mongo
sudo chmod 777 /srv/nfs/mongo
echo "/srv/nfs/mongo 192.168.56.0/24(rw,sync,no_subtree_check,no_root_squash)" | sudo tee -a /etc/exports
sudo exportfs -ra
sudo exportfs -v
```
`no_root_squash` : l'image mongo fait un `chown` de `/data/db` au démarrage, ce qui échoue sans cette option.

Vérifier depuis **k8s-worker1** que le partage est visible :
```
showmount -e 192.168.56.10
```

Mettre l'IP du master dans `storage/pv-nfs.yaml` (champ `nfs.server`) si elle est différente de 192.168.56.10.

## 10. Déploiement de l'application

Sur **k8s-master**, dans `~/fleetman-k8s` :

1. Architecture amd64 (VirtualBox) seulement : lancer le `sed` de la partie 2.
2. Stockage puis application :
```
kubectl apply -f storage/pv-nfs.yaml
kubectl apply -f manifests/
kubectl get pv,pvc
kubectl get deploy,pods,svc -o wide
```
Le PVC `mongo-pvc` doit être `Bound` à `mongo-pv`. Les applications Java mettent 1 à 2 minutes à démarrer.

3. Ouvrir dans un navigateur : `http://192.168.56.11:30080` (IP de n'importe quel noeud).

Si les positions ne s'affichent pas (cas prévu par le sujet) :
```
kubectl rollout restart deployment fleetman-queue
```
puis attendre une minute.

Test local sur Docker Desktop (optionnel, 1 seul noeud) : `kubectl apply -f storage/pv-hostpath.yaml` puis `kubectl apply -f manifests/`, et ouvrir http://localhost:30080.

## 11. Vérifications et test de panne d'un worker

### Répartition des pods

```
kubectl get pods -o wide
```
On doit voir un replica de webapp, api-gateway et position-tracker sur chaque worker, et aucun pod applicatif sur le master.

### Persistance de MongoDB

```
kubectl exec deploy/fleetman-mongodb -- mongo --quiet --eval "printjson(db.adminCommand('listDatabases'))"
kubectl delete pod -l app=fleetman-mongodb
kubectl get pods -l app=fleetman-mongodb -w
kubectl exec deploy/fleetman-mongodb -- mongo --quiet --eval "printjson(db.adminCommand('listDatabases'))"
ls /srv/nfs/mongo
```
Les bases sont toujours là après la recréation du pod, et les fichiers sont bien sur le partage NFS du master. Dans l'application web, les trajets déjà parcourus sont toujours affichés.

### Panne d'un worker

1. Repérer le worker qui héberge MongoDB et la queue : `kubectl get pods -o wide`.
2. Éteindre ce worker brutalement :
   - Multipass (sur le Mac) : `multipass stop --force k8s-worker1`
   - VirtualBox : Machine > Fermer > Extinction (power off)
3. Observer sur le master :
```
kubectl get nodes -w
kubectl get pods -o wide -w
```
Environ 40 s après, le noeud passe `NotReady`. 30 s plus tard, les pods du worker éteint passent `Terminating` et sont recréés sur l'autre worker. MongoDB redémarre avec ses données (NFS).
4. Pendant ce temps, l'application reste accessible via l'autre worker ou le master : `http://192.168.56.12:30080`.
5. Rallumer le worker (`multipass start k8s-worker1` ou démarrage VirtualBox) : il repasse `Ready`. Pour rééquilibrer les replicas : `kubectl rollout restart deployment fleetman-webapp fleetman-api-gateway fleetman-position-tracker`.

## 12. Dépannage

| Symptôme | Cause probable | Solution |
|---|---|---|
| `exec format error` dans les logs | mauvaise architecture d'image | voir partie 2 (tags 1.0.1 = arm64, 1.1.0 = amd64) |
| noeuds `NotReady` | CNI pas prêt | `kubectl get pods -n kube-system` |
| tous les noeuds ont l'IP 10.0.2.15 | VirtualBox, kubelet sur la carte NAT | `/etc/default/kubelet` (partie 5) |
| PVC `Pending` | PV absent ou storageClassName différent | `kubectl describe pvc mongo-pvc` |
| mongodb en `ContainerCreating` | montage NFS impossible | `nfs-common` sur les workers, `exportfs -v`, IP dans pv-nfs.yaml |
| mongodb redémarre en boucle | `chown` refusé sur le NFS | ajouter `no_root_squash` puis `sudo exportfs -ra` |
| carte affichée mais aucun véhicule | queue démarrée avant les autres | `kubectl rollout restart deployment fleetman-queue` |
| join refusé (token expiré) | token valide 24 h | `kubeadm token create --print-join-command` |

Pour isoler un problème réseau : `kubectl delete -f manifests/network-policies.yaml`, tester, puis réappliquer.

## 13. Preuves (captures)

A insérer à la place des repères ci-dessous :

1. [CAPTURE] `multipass list` ou VirtualBox avec les 3 VMs démarrées
2. [CAPTURE] fin de `kubeadm init` sur le master
3. [CAPTURE] `kubeadm join` réussi sur chaque worker
4. [CAPTURE] `kubectl get nodes -o wide` : 3 noeuds Ready (1 control-plane, 2 workers)
5. [CAPTURE] `kubectl get pods -n kube-system -o wide` : Calico, CoreDNS, etcd, apiserver...
6. [CAPTURE] `kubectl get deploy,svc,pv,pvc,networkpolicy`
7. [CAPTURE] `kubectl get pods -o wide` : répartition sur les 2 workers
8. [CAPTURE] application web avec les véhicules qui bougent (URL avec l'IP d'un noeud visible)
9. [CAPTURE] test de persistance MongoDB (listDatabases avant/après + `ls /srv/nfs/mongo`)
10. [CAPTURE] test de panne : worker `NotReady`, pods recréés sur l'autre worker, application toujours accessible
