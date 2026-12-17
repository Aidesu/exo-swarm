# swarm-lab — Docker Swarm + Traefik avec Ansible

3 managers + 3 workers, Traefik v3.7 sur les managers. Tout tourne en VM sur **Proxmox**. Le déploiement est piloté depuis la VM **`infra`**, qui est le contrôleur Ansible.

```
infra.devops.lab               10.2.1.20       contrôleur Ansible, DNS (Bind9), NTP (Chrony), dépôts Git (Debian 13)
swarm-manager01-03.devops.lab  10.2.1.30-32    managers + Traefik        ┐ Debian 12
swarm-worker01-03.devops.lab   10.2.1.33-35    workers (applications)    ┘
```

> Ces noms et adresses sont ceux de l'inventaire `inventories/prod`. En cas de changement, mettre à jour `hosts.yml` et `cluster_cidr`.

> **Déploiement d'une application sur le cluster** : voir [README-DEPLOIEMENT.md](README-DEPLOIEMENT.md) (GitLab CI → Harbor → Swarm).

## Sommaire

1. [Créer les VM sur Proxmox](#1-créer-les-vm-sur-proxmox)
2. [Préparer les nœuds Swarm](#2-préparer-les-nœuds-swarm)
3. [Préparer la VM infra (contrôleur Ansible)](#3-préparer-la-vm-infra-contrôleur-ansible)
4. [Renseigner l'inventaire](#4-renseigner-linventaire)
5. [Vérifier qu'Ansible voit tout le monde](#5-vérifier-quansible-voit-tout-le-monde)
6. [Déployer](#6-déployer)
7. [Vérifier le déploiement](#7-vérifier-le-déploiement)
8. [Tester l'idempotence](#8-tester-lidempotence)
9. [Tester la haute dispo](#9-tester-la-haute-dispo)
10. [Remplacer / réinstaller un manager](#10-remplacer--réinstaller-un-manager)
11. [Boucle de travail](#11-boucle-de-travail)
12. [Mettre à jour une version](#12-mettre-à-jour-une-version)
13. [Choix techniques](#13-choix-techniques)
14. [Checklist](#checklist-à-ne-pas-oublier)

---

## 1. Créer les VM sur Proxmox

| VM | OS | vCPU | RAM | Disque |
|---|---|---|---|---|
| `infra` | Debian 13 | 1 | 1 Go | 10 Go |
| `swarm-manager01` à `03` | Debian 12 | 2 | 2 Go | 20 Go |
| `swarm-worker01` à `03` | Debian 12 | 2 | 2 Go (plus selon les applis) | 20 Go |

- Les 7 VM sont sur le **même bridge Proxmox** (ex. `vmbr1`), donc sur le même réseau (`10.2.1.0/24`).
- **IP fixes** (statiques ou réservées en DHCP) : l'inventaire et le Swarm s'appuient dessus.
- Le **pare-feu Proxmox** (s'il est activé au niveau datacenter, nœud ou VM) doit laisser passer entre les VM : 2377/tcp, 7946/tcp+udp, 4789/udp et le protocole **ESP**, plus 80/443 vers les managers. Le pare-feu des VM elles-mêmes est géré par le rôle `firewall`.
- Astuce : préparer un **template** Debian 12 (cloud-init : utilisateur, clé SSH, IP) puis le cloner six fois, plutôt que d'installer chaque nœud à la main.
- Activer le **QEMU guest agent** (option de la VM + paquet `qemu-guest-agent`) : Proxmox affiche alors les IP et arrête proprement les VM.

> `infra` est en Debian 13, parce que les versions maintenues d'ansible-core demandent Python ≥ 3.13. Debian 12 n'a que Python 3.11.

## 2. Préparer les nœuds Swarm

Sur **chaque** manager et worker (ou une seule fois dans le template) :

```bash
apt update && apt install -y python3 python3-apt sudo qemu-guest-agent
adduser --disabled-password --gecos "" deploy
echo "deploy ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/deploy
chmod 440 /etc/sudoers.d/deploy
hostnamectl set-hostname swarm-manager01   # nom de la VM, différent sur chaque nœud
```

L'utilisateur `deploy` est celui défini par `ansible_user` dans l'inventaire. La clé SSH de `infra` lui est ajoutée à l'étape suivante.

## 3. Préparer la VM infra (contrôleur Ansible)

Tout se fait **sur `infra`**, avec un compte d'administration disposant de `sudo`.

```bash
sudo apt update && sudo apt install -y python3 pipx git rsync qemu-guest-agent

# ansible-core 2.22 (branche maintenue)
pipx install "ansible-core~=2.22.0"
pipx ensurepath && exec $SHELL

# Le dépôt
git clone https://gitlab.devops.lab/<groupe>/exo-swarm.git ~/exo-swarm
cd ~/exo-swarm/ansible
ansible-galaxy collection install -r requirements.yml   # versions bornées

# Clé SSH dédiée à Ansible, déposée sur les 6 nœuds
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N ""
for h in swarm-manager0{1..3} swarm-worker0{1..3}; do
  ssh-copy-id deploy@$h.devops.lab
done
```

Pour pouvoir faire `ssh swarm-manager01` depuis `infra`, ajouter dans `~/.ssh/config` :

```
Host swarm-*
  HostName %h.devops.lab
  User deploy
```

> La clé privée reste **uniquement sur `infra`**. Elle ne doit jamais être commitée.

## 4. Renseigner l'inventaire

Sur `infra`, dans `~/exo-swarm/ansible` :

1. `inventories/prod/hosts.yml` : les noms et IP des 6 VM (déjà renseignés).
2. `inventories/prod/group_vars/all.yml` :
   - `ansible_user: deploy`
   - `cluster_cidr` : le réseau du cluster (`10.2.1.0/24`)
   - `firewall_ssh_sources` : `["10.2.1.20/32"]`, soit `infra` uniquement (ajouter le runner GitLab s'il déploie sur les managers)
   - `chrony_servers` : `["10.2.1.20"]`, les nœuds prennent l'heure sur `infra`
   - `traefik_domain` : `devops.lab`

> `ansible.cfg` pointe par défaut sur l'inventaire `lab` (lab local Vagrant). Sur Proxmox, on passe **toujours** `-i inventories/prod/hosts.yml`.

## 5. Vérifier qu'Ansible voit tout le monde

```bash
cd ~/exo-swarm/ansible
ansible -i inventories/prod/hosts.yml all -m ping          # 6 × SUCCESS attendus
```

À la première connexion, SSH demande de valider la clé d'hôte de chaque nœud : faire un `ssh deploy@<ip>` une fois par nœud avant, ou lancer `ssh-keyscan` vers `~/.ssh/known_hosts`.

## 6. Déployer

```bash
ansible-playbook -i inventories/prod/hosts.yml site.yml
```

Ce qui se passe, dans l'ordre :

| Étape | Rôle | Détail |
|---|---|---|
| 1 | `common` | paquets de base, **chrony** synchronisé sur `infra` (heure commune : indispensable pour Raft et TLS) |
| 2 | `firewall` | **ufw** : SSH, ports Swarm seulement depuis `cluster_cidr`, ESP (overlay chiffré), 80/443 sur les managers, tout le reste refusé |
| 3 | `docker` | dépôt Docker (format deb822), `/etc/docker/daemon.json` (**logs limités à 100 Mo par conteneur**), Docker **29.9.3 épinglé et bloqué** (`apt hold`) |
| 4 | `swarm` | lit l'état Swarm de chaque nœud, choisit un manager **déjà actif** comme référence, n'initialise un cluster que si aucun manager n'en fait partie, puis jonction des managers **un par un**, puis des workers |
| 5 | `traefik` | réseau overlay chiffré `traefik-public`, stack `traefik` (socket-proxy + Traefik v3.7.22), stack de test `whoami` (si `traefik_deploy_whoami`) |

## 7. Vérifier le déploiement

Depuis `infra` :

```bash
ssh swarm-manager01 sudo docker node ls          # 3 managers (1 Leader, 2 Reachable) + 3 workers
ssh swarm-manager01 sudo docker service ls       # traefik_socket-proxy 3/3, traefik_traefik 3/3
ssh swarm-manager01 sudo docker service ps traefik_traefik   # état "Running" + healthcheck
curl -i http://10.2.1.30                  # Traefik répond (404 tant qu'aucune appli n'est routée)
```

Pour tester le routage de bout en bout, déployer temporairement la stack `whoami` :

```bash
ansible-playbook -i inventories/prod/hosts.yml site.yml -e traefik_deploy_whoami=true
curl -H "Host: whoami.devops.lab" http://10.2.1.30
curl -H "Host: whoami.devops.lab" http://10.2.1.31    # n'importe quel manager répond
ssh swarm-manager01 sudo docker stack rm whoami                     # nettoyage après le test
```

Autres contrôles :

```bash
ssh swarm-manager01 cat /etc/docker/daemon.json          # max-size 20m, max-file 5
ssh swarm-manager01 sudo ufw status verbose              # règles du pare-feu
ssh swarm-manager01 sudo docker network inspect traefik-public --format '{{.Options}}'   # encrypted:true
ssh swarm-manager01 apt-mark showhold                    # docker-ce, docker-ce-cli
```

## 8. Tester l'idempotence

Relancer `ansible-playbook -i inventories/prod/hosts.yml site.yml` : il ne doit (presque) plus rien y avoir en `changed`.

## 9. Tester la haute dispo

Éteindre `swarm-manager01` depuis l'interface Proxmox (**Shutdown**), ou en CLI sur l'hôte Proxmox : `qm shutdown <vmid>`.

```bash
# depuis infra
ssh swarm-manager02 sudo docker node ls          # un nouveau Leader est élu
curl -i http://10.2.1.31                  # Traefik répond toujours
```

Le playbook fonctionne aussi **avec swarm-manager01 éteint**. Le rôle `swarm` prend alors un autre manager actif comme référence, et Traefik se déploie sur le premier manager joignable :

```bash
ansible-playbook -i inventories/prod/hosts.yml site.yml
# swarm-manager01 apparaît "UNREACHABLE" : c'est normal, le reste du cluster est géré
```

Puis redémarrer `swarm-manager01` dans Proxmox (**Start** ou `qm start <vmid>`).

Avec 3 managers, le cluster tolère **1** manager en panne, pas 2.

**Garde-fou** : si aucun manager actif n'est trouvé **et** qu'un manager est injoignable, le playbook s'arrête au lieu d'initialiser. Le manager injoignable porte peut-être déjà le cluster, et initialiser en créerait un second, séparé.

## 10. Remplacer / réinstaller un manager

Un manager réinstallé (Docker vierge, ex. VM recréée depuis le template Proxmox) **rejoint le cluster existant**, il n'en crée pas un nouveau. Mais l'ancienne entrée du nœud reste dans le cluster, à l'état `Down`. Il faut la retirer :

```bash
# depuis infra, après avoir recréé swarm-manager01 (même IP, étape 2 refaite, clé SSH redéposée)
ssh-keygen -R swarm-manager01.devops.lab            # sa clé d'hôte SSH a changé
ssh swarm-manager02 sudo docker node ls                    # repérer l'ancien swarm-manager01 "Down"
ssh swarm-manager02 sudo docker node demote <ID_ANCIEN>
ssh swarm-manager02 sudo docker node rm <ID_ANCIEN>
ansible-playbook -i inventories/prod/hosts.yml site.yml   # swarm-manager01 rejoint comme nouveau manager
```

## 11. Boucle de travail

- Modifier le code (sur un poste de travail ou directement sur `infra`), commit, push sur GitLab.
- Sur `infra` : `cd ~/exo-swarm && git pull`, puis relancer le playbook.
- Avant une modification risquée : faire un **snapshot Proxmox** des VM concernées (et de `infra`) pour pouvoir revenir en arrière.

## 12. Mettre à jour une version

Toutes les versions sont épinglées **dans les defaults des rôles**, pas dans l'inventaire.

| Quoi | Où | Version |
|---|---|---|
| Traefik | `roles/traefik/defaults/main.yml` → `traefik_version` | `v3.7.22` |
| Docker socket proxy | `roles/traefik/defaults/main.yml` → `traefik_socket_proxy_version` | `v0.5.0` |
| whoami (test) | `roles/traefik/defaults/main.yml` → `traefik_whoami_version` | `v1.12.0` |
| Docker Engine | `roles/docker/defaults/main.yml` → `docker_version` | `29.9.3` |
| ansible-core | installé par pipx sur `infra` (§3) | `~=2.22.0` |
| Collections | `ansible/requirements.yml` | `community.docker 5.x`, `community.general 14.x` |

Procédure : changer la version → commit/push → `git pull` sur `infra` → snapshot Proxmox → `ansible-playbook -i inventories/prod/hosts.yml site.yml` → vérifier (§7 à §9).

- Les versions de Docker disponibles s'obtiennent avec `apt-cache madison docker-ce` sur un nœud.
- Traefik est mis à jour manager par manager (`update_config` : un à la fois, retour arrière automatique en cas d'échec).
- Docker est redémarré **un nœud à la fois** quand `daemon.json` change, pour ne pas perdre le quorum.
- ansible-core : `pipx install --force "ansible-core~=2.XX.0"` sur `infra`.

## 13. Choix techniques

- **Contrôleur dédié** : Ansible ne tourne que sur la VM `infra`. La clé SSH qui donne accès aux nœuds n'existe qu'à cet endroit.
- **Leader dynamique** : le rôle `swarm` lit `docker info` sur chaque nœud et prend comme référence un manager déjà dans le Swarm. Aucun manager n'est indispensable, et un manager réinstallé rejoint le cluster existant au lieu d'en créer un second.
- **Jonction résiliente** : `remote_addrs` contient tous les managers actifs, pas un seul.
- **Socket proxy** : Traefik ne monte pas `/var/run/docker.sock`. Il passe par `tecnativa/docker-socket-proxy`, qui n'autorise que la lecture des services, tâches, réseaux et nœuds, sur un réseau overlay interne et chiffré. Monter le socket, même en `:ro`, ne protège rien : lire l'API Docker d'un manager donne accès aux secrets et à la configuration du cluster.
- **Logs** : driver `json-file`, `max-size: 20m` et `max-file: 5`, soit **100 Mo maximum par conteneur**. Réglable via `docker_log_max_size` et `docker_log_max_file`. Ne s'applique qu'aux conteneurs créés après le changement.
- **Pas de `live-restore`** dans `daemon.json` : cette option est incompatible avec Swarm.
- **Pare-feu** : les ports Swarm, dont 4789/udp (VXLAN), ne sont ouverts que depuis le réseau du cluster. Attention : les ports publiés par Docker (80 de Traefik) passent par la chaîne FORWARD et **ne sont pas filtrés par ufw**. Pour les restreindre, il faut agir sur la chaîne `DOCKER-USER` (ou sur le pare-feu Proxmox).
- **Overlay chiffré** (IPsec) : `traefik-public` et `socket-proxy`. Cela demande que le protocole ESP passe entre les nœuds. Désactivable avec `traefik_network_encrypted: false`.
- **Traefik** : `--ping` + healthcheck. Le dashboard n'est activé que si `traefik_dashboard_enabled`, et aucune option `--api` n'est passée sinon.
- **Ports en mode host** + Traefik `global` sur les managers : chaque manager répond sur le port 80, et l'IP du client est conservée.

## Arborescence

```
ansible/
  ansible.cfg               inventaire lab par défaut (toujours passer -i en Proxmox)
  requirements.yml          collections (versions bornées)
  site.yml                  common, firewall, docker → swarm → traefik
  inventories/prod/         inventaire Proxmox : hosts.yml + group_vars/all.yml
  inventories/lab/          lab local (Vagrant)
  roles/
    common/                 paquets de base, chrony
    firewall/               ufw
    docker/                 dépôt, daemon.json, Docker épinglé, handler de redémarrage
    swarm/                  init / jonction avec choix dynamique du leader
    traefik/                réseau, stack Traefik + socket-proxy, stack whoami
scripts/                    préparation du lab Vagrant (non utilisé sur Proxmox)
```

---

## Checklist à ne pas oublier

- [ ] Nombre de managers **impair** (3 ou 5)
- [ ] Ports ouverts entre nœuds : **2377/tcp**, **7946/tcp+udp**, **4789/udp**, **ESP** (overlay chiffré) ; 80 (et 443) vers les managers. Le rôle `firewall` s'en charge dans les VM ; vérifier aussi le pare-feu Proxmox.
- [ ] IP fixes pour les 7 VM
- [ ] `cluster_cidr` renseigné dans l'inventaire
- [ ] SSH vers les nœuds limité à `infra` (`firewall_ssh_sources`)
- [ ] Heure synchronisée partout sur `infra` (chrony, rôle `common` + `chrony_servers`)
- [ ] `advertise_addr` = IP du réseau du cluster (pas une autre interface)
- [x] Versions épinglées (Traefik, Docker, images, collections)
- [x] Logs Docker limités (100 Mo par conteneur)
- [x] Traefik sans accès direct au socket Docker (socket-proxy)
- [ ] Dashboard Traefik désactivé, ou protégé (basic auth / IP allowlist)
- [ ] HTTPS : ajouter l'entrypoint `websecure` (443) et les certificats
- [ ] Sauvegarde de `/var/lib/docker/swarm` sur un manager (et sauvegardes Proxmox / PBS des VM)
- [ ] Option : `docker swarm update --autolock=true` (chiffre les clés Raft au repos ; la clé de déverrouillage est alors à conserver)
- [ ] Clé privée SSH uniquement sur `infra`, jamais commitée
- [ ] Option : `docker node update --availability drain swarm-manager0X` pour ne pas faire tourner les applis sur les managers
