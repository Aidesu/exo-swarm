# swarm-lab — Docker Swarm + Traefik avec Ansible

3 managers + 3 workers, Traefik v3.7 sur les managers. Testé en local avec Vagrant (libvirt), puis déployé on-premise avec **le même code et les mêmes versions**.

```
control   10.10.10.5      Ansible (Debian 13)
manager1  10.10.10.11     manager + Traefik         ┐
manager2  10.10.10.12     manager + Traefik         │ Debian 12
manager3  10.10.10.13     manager + Traefik         │
worker1-3 10.10.10.21-23  workers (applications)    ┘
```

> **Tu veux déployer une application sur le cluster ?** Voir [README-DEPLOIEMENT.md](README-DEPLOIEMENT.md) (GitLab CI → Harbor → Swarm).

## Sommaire

1. [Prérequis sur le PC](#1-prérequis-sur-le-pc-fedora)
2. [Démarrer le lab](#2-démarrer-le-lab)
3. [Vérifier qu'Ansible voit tout le monde](#3-vérifier-quansible-voit-tout-le-monde)
4. [Déployer](#4-déployer)
5. [Vérifier le déploiement](#5-vérifier-le-déploiement)
6. [Tester l'idempotence](#6-tester-lidempotence)
7. [Tester la haute dispo](#7-tester-la-haute-dispo)
8. [Remplacer / réinstaller un manager](#8-remplacer--réinstaller-un-manager)
9. [Boucle de travail](#9-boucle-de-travail)
10. [Mettre à jour une version](#10-mettre-à-jour-une-version)
11. [Passage en prod (on-premise)](#11-passage-en-prod-on-premise)
12. [Choix techniques](#12-choix-techniques)
13. [Checklist](#checklist-à-ne-pas-oublier)
14. [Historique des changements](#historique-des-changements)

---

## 1. Prérequis sur le PC (Fedora)

```bash
sudo dnf install vagrant vagrant-libvirt libvirt qemu-kvm rsync
sudo systemctl enable --now libvirtd
sudo usermod -aG libvirt $USER      # puis se déconnecter / reconnecter
vagrant box add debian/bookworm64 --provider libvirt   # nœuds Swarm (Debian 12)
vagrant box add debian/trixie64   --provider libvirt   # VM control (Debian 13)
```

Il faut environ **7 Go de RAM libres** (6 × 1 Go + 768 Mo).

> La VM `control` est en Debian 13, parce que les versions maintenues d'ansible-core demandent Python ≥ 3.13. Debian 12 n'a que Python 3.11.

## 2. Démarrer le lab

```bash
vagrant up
```

Ce que fait Vagrant, tout seul :
- génère une clé SSH dédiée dans `.keys/` (une seule fois, jamais commitée) ;
- crée les 7 VM sur le réseau `swarm-lab` (10.10.10.0/24) ;
- sur chaque nœud : `/etc/hosts`, Python, clé publique autorisée (`scripts/node.sh`) ;
- sur `control` : ansible-core 2.22 (via pipx), les collections `community.docker` et `community.general` (versions bornées dans `ansible/requirements.yml`), la clé privée, et le dossier `ansible/` copié dans `~/ansible` (`scripts/control.sh`).

> **Venant d'un ancien lab ?** Le réseau `traefik-public` est maintenant chiffré, et la VM `control` a changé d'OS. Il faut repartir de zéro : `vagrant destroy -f && vagrant up`.

## 3. Vérifier qu'Ansible voit tout le monde

```bash
vagrant ssh control
cd ~/ansible
ansible all -m ping          # 6 × SUCCESS attendus
```

## 4. Déployer

```bash
ansible-playbook site.yml
```

Ce qui se passe, dans l'ordre :

| Étape | Rôle | Détail |
|---|---|---|
| 1 | `common` | paquets de base, **chrony** (heure synchronisée : indispensable pour Raft et TLS) |
| 2 | `firewall` | **ufw** : SSH, ports Swarm seulement depuis `cluster_cidr`, ESP (overlay chiffré), 80/443 sur les managers, tout le reste refusé |
| 3 | `docker` | dépôt Docker (format deb822), `/etc/docker/daemon.json` (**logs limités à 100 Mo par conteneur**), Docker **29.9.3 épinglé et bloqué** (`apt hold`) |
| 4 | `swarm` | lit l'état Swarm de chaque nœud, choisit un manager **déjà actif** comme référence, n'initialise un cluster que si aucun manager n'en fait partie, puis jonction des managers **un par un**, puis des workers |
| 5 | `traefik` | réseau overlay chiffré `traefik-public`, stack `traefik` (socket-proxy + Traefik v3.7.22), stack de test `whoami` (lab uniquement) |

## 5. Vérifier le déploiement

```bash
ssh manager1 docker node ls          # 3 managers (1 Leader, 2 Reachable) + 3 workers
ssh manager1 docker service ls       # traefik_socket-proxy 3/3, traefik_traefik 3/3, whoami 3/3
ssh manager1 docker service ps traefik_traefik   # état "Running" + healthcheck
```

Depuis le PC hôte :

```bash
curl -H "Host: whoami.lab.local" http://10.10.10.11
curl -H "Host: whoami.lab.local" http://10.10.10.12   # n'importe quel manager répond
```

Dashboard (lab uniquement) : ajoute `10.10.10.11 traefik.lab.local whoami.lab.local` dans le `/etc/hosts` du PC, puis ouvre http://traefik.lab.local.

Autres contrôles :

```bash
ssh manager1 cat /etc/docker/daemon.json          # max-size 20m, max-file 5
ssh manager1 docker inspect --format '{{.HostConfig.LogConfig}}' $(ssh manager1 docker ps -q | head -1)
ssh manager1 sudo ufw status verbose              # règles du pare-feu
ssh manager1 docker network inspect traefik-public --format '{{.Options}}'   # encrypted:true
ssh manager1 apt-mark showhold                    # docker-ce, docker-ce-cli
```

## 6. Tester l'idempotence

Relancer `ansible-playbook site.yml` : il ne doit (presque) plus rien y avoir en `changed`.

## 7. Tester la haute dispo

```bash
vagrant halt manager1                # depuis le PC
vagrant ssh control -c "ssh manager2 docker node ls"   # un nouveau Leader est élu
curl -H "Host: whoami.lab.local" http://10.10.10.12     # ça répond toujours
```

Le playbook fonctionne aussi **avec manager1 éteint**. Le rôle `swarm` prend alors un autre manager actif comme référence, et Traefik se déploie sur le premier manager joignable :

```bash
vagrant ssh control -c "cd ~/ansible && ansible-playbook site.yml"
# manager1 apparaît "UNREACHABLE" : c'est normal, le reste du cluster est géré
vagrant up manager1
```

Avec 3 managers, le cluster tolère **1** manager en panne, pas 2.

**Garde-fou** : si aucun manager actif n'est trouvé **et** qu'un manager est injoignable, le playbook s'arrête au lieu d'initialiser. Le manager injoignable porte peut-être déjà le cluster, et initialiser en créerait un second, séparé.

## 8. Remplacer / réinstaller un manager

Un manager réinstallé (Docker vierge) **rejoint le cluster existant**, il n'en crée pas un nouveau. Mais l'ancienne entrée du nœud reste dans le cluster, à l'état `Down`. Il faut la retirer :

```bash
# Exemple : manager1 réinstallé (dans le lab : vagrant destroy -f manager1 && vagrant up manager1)
ssh manager2 docker node ls                    # repérer l'ancien manager1 "Down"
ssh manager2 docker node demote <ID_ANCIEN>
ssh manager2 docker node rm <ID_ANCIEN>
cd ~/ansible && ansible-playbook site.yml      # manager1 rejoint comme nouveau manager
```

## 9. Boucle de travail

- Modifier le code **sur le PC**, dans `ansible/`.
- Le pousser dans la VM : `vagrant rsync control` (ou `vagrant rsync-auto` dans un 2e terminal).
- Tout recommencer de zéro : `vagrant destroy -f && vagrant up`.

## 10. Mettre à jour une version

Toutes les versions sont épinglées **dans les defaults des rôles**, pas dans l'inventaire. Le lab teste donc exactement ce qui part en prod.

| Quoi | Où | Version |
|---|---|---|
| Traefik | `roles/traefik/defaults/main.yml` → `traefik_version` | `v3.7.22` |
| Docker socket proxy | `roles/traefik/defaults/main.yml` → `traefik_socket_proxy_version` | `v0.5.0` |
| whoami (test) | `roles/traefik/defaults/main.yml` → `traefik_whoami_version` | `v1.12.0` |
| Docker Engine | `roles/docker/defaults/main.yml` → `docker_version` | `29.9.3` |
| ansible-core | `scripts/control.sh` | `~=2.22.0` |
| Collections | `ansible/requirements.yml` | `community.docker 5.x`, `community.general 14.x` |

Procédure : changer la version → `vagrant rsync control` → `ansible-playbook site.yml` en lab → vérifier (§5 à §7) → commit → prod.

- Les versions de Docker disponibles s'obtiennent avec `apt-cache madison docker-ce` sur un nœud.
- Traefik est mis à jour manager par manager (`update_config` : un à la fois, retour arrière automatique en cas d'échec).
- Docker est redémarré **un nœud à la fois** quand `daemon.json` change, pour ne pas perdre le quorum.

## 11. Passage en prod (on-premise)

```bash
git init -b main && git add . && git commit -m "Swarm + Traefik"
git remote add origin <url-du-gitlab-on-prem>
git push -u origin main
```

Puis :
1. Remplir `ansible/inventories/prod/hosts.yml` (vraies IP) et `group_vars/all.yml` (`ansible_user`, `cluster_cidr`, `firewall_ssh_sources`, `traefik_domain`).
2. L'utilisateur `ansible_user` doit exister partout, avec sudo et ta clé SSH.
3. Si un pare-feu réseau existe entre les nœuds, ouvrir les mêmes flux que ceux de la checklist.
4. `ansible -i inventories/prod/hosts.yml all -m ping`
5. `ansible-playbook -i inventories/prod/hosts.yml site.yml`

> `ansible.cfg` pointe par défaut sur l'inventaire **lab** : sans `-i`, on ne touche jamais la prod.

Différences lab / prod (inventaires uniquement) :

| | Lab | Prod |
|---|---|---|
| Dashboard Traefik | activé | désactivé |
| Stack whoami | déployée | non |
| Groupe `docker` | `vagrant` | personne (passer par sudo) |
| Clés d'hôte SSH | `accept-new` | vérification standard |

## 12. Choix techniques

- **Leader dynamique** : le rôle `swarm` lit `docker info` sur chaque nœud et prend comme référence un manager déjà dans le Swarm. Il n'y a plus de dépendance à `manager1`, et un manager réinstallé ne crée plus un second cluster.
- **Jonction résiliente** : `remote_addrs` contient tous les managers actifs, pas un seul.
- **Socket proxy** : Traefik ne monte plus `/var/run/docker.sock`. Il passe par `tecnativa/docker-socket-proxy`, qui n'autorise que la lecture des services, tâches, réseaux et nœuds, sur un réseau overlay interne et chiffré. Le `:ro` sur le socket ne protégeait rien : lire l'API Docker d'un manager donne accès aux secrets et à la configuration du cluster.
- **Logs** : driver `json-file`, `max-size: 20m` et `max-file: 5`, soit **100 Mo maximum par conteneur**. Réglable via `docker_log_max_size` et `docker_log_max_file`. Ne s'applique qu'aux conteneurs créés après le changement.
- **Pas de `live-restore`** dans `daemon.json` : cette option est incompatible avec Swarm.
- **Pare-feu** : les ports Swarm, dont 4789/udp (VXLAN), ne sont ouverts que depuis le réseau du cluster. Attention : les ports publiés par Docker (80 de Traefik) passent par la chaîne FORWARD et **ne sont pas filtrés par ufw**. Pour les restreindre, il faut agir sur la chaîne `DOCKER-USER`.
- **Overlay chiffré** (IPsec) : `traefik-public` et `socket-proxy`. Cela demande que le protocole ESP passe entre les nœuds. Désactivable avec `traefik_network_encrypted: false`.
- **Traefik** : `--ping` + healthcheck. Le dashboard n'est activé que si `traefik_dashboard_enabled`, et aucune option `--api` n'est passée sinon.
- **Ports en mode host** + Traefik `global` sur les managers : chaque manager répond sur le port 80, et l'IP du client est conservée.

## Arborescence

```
Vagrantfile                 7 VM libvirt, génère la clé SSH
scripts/node.sh             prépare un nœud (hosts, python, clé publique)
scripts/control.sh          prépare control (ansible-core, collections, clé privée)
ansible/
  ansible.cfg               inventaire lab par défaut
  requirements.yml          collections (versions bornées)
  site.yml                  common, firewall, docker → swarm → traefik
  inventories/{lab,prod}/   hosts.yml + group_vars/all.yml
  roles/
    common/                 paquets de base, chrony
    firewall/               ufw
    docker/                 dépôt, daemon.json, Docker épinglé, handler de redémarrage
    swarm/                  init / jonction avec choix dynamique du leader
    traefik/                réseau, stack Traefik + socket-proxy, stack whoami
```

---

## Checklist à ne pas oublier

- [ ] Nombre de managers **impair** (3 ou 5)
- [ ] Ports ouverts entre nœuds : **2377/tcp**, **7946/tcp+udp**, **4789/udp**, **ESP** (overlay chiffré) ; 80 (et 443) vers les managers. Le rôle `firewall` s'en charge sur les hôtes.
- [ ] `cluster_cidr` renseigné dans l'inventaire
- [ ] Heure synchronisée partout (chrony, fait par le rôle `common`)
- [ ] `advertise_addr` = IP du réseau du cluster (pas l'interface NAT)
- [x] Versions épinglées (Traefik, Docker, images, collections) et identiques en lab et en prod
- [x] Logs Docker limités (100 Mo par conteneur)
- [x] Traefik sans accès direct au socket Docker (socket-proxy)
- [ ] Dashboard Traefik désactivé en prod, ou protégé (basic auth / IP allowlist)
- [ ] HTTPS : ajouter l'entrypoint `websecure` (443) et les certificats
- [ ] Sauvegarde de `/var/lib/docker/swarm` sur un manager
- [ ] Option : `docker swarm update --autolock=true` (chiffre les clés Raft au repos ; la clé de déverrouillage est alors à conserver)
- [ ] `.keys/` et `.vagrant/` jamais commités (déjà dans `.gitignore`)
- [ ] Option prod : `docker node update --availability drain managerX` pour ne pas faire tourner les applis sur les managers

## Historique des changements

**Revue et corrections (décembre 2026)**

| Problème | Correction |
|---|---|
| Leader fixé sur `manager1` : le playbook échouait si manager1 était éteint, et un manager1 réinstallé aurait créé un **second Swarm** | Choix dynamique d'un manager actif, init seulement si aucun manager n'est actif, garde-fou si un manager est injoignable, jonction via tous les managers |
| Play Traefik limité à `swarm_managers[0]` | Joué sur `swarm_managers` en `run_once` (premier manager joignable) |
| Traefik `v3.7` en lab mais `v3.6` en prod, tags flottants, `whoami:latest`, Docker et collections non épinglés | Tout épinglé dans les defaults des rôles : Traefik `v3.7.22`, Docker `29.9.3` (+ `apt hold`), collections bornées |
| Socket Docker monté dans Traefik (`:ro` inefficace) | `docker-socket-proxy` en lecture seule, sur un réseau interne chiffré |
| Logs Docker sans limite | `daemon.json` : 5 × 20 Mo = 100 Mo par conteneur, redémarrage Docker un nœud à la fois |
| Pare-feu seulement dans la checklist | Rôle `firewall` (ufw) |
| Overlay en clair | `traefik-public` et `socket-proxy` chiffrés (IPsec) |
| API Traefik activée même avec le dashboard désactivé | Options `--api` seulement si le dashboard est activé ; ajout de `--ping` + healthcheck |
| Pas de stratégie de mise à jour | `update_config` (rollback automatique) sur Traefik et whoami, `max_replicas_per_node: 1` sur whoami |
| Dépôt Docker : architecture codée en dur, ancien format `.list`, `apt update` à chaque exécution | Format deb822 sans architecture forcée, `cache_valid_time` |
| `vagrant` dans le groupe docker partout (équivalent root) | `docker_users` vide par défaut ; seulement en lab |
| ansible-core 2.18 (plus maintenu) sur Debian 12 | VM control en Debian 13, ansible-core 2.22 |
