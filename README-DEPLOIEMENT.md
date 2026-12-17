# Déployer une application sur le cluster Swarm

Ce document s'adresse aux équipes de développement qui déploient une application sur le cluster Docker Swarm `devops.lab`. Il décrit la mise en ligne d'une application, sa mise à jour, sa supervision et le retour à une version précédente.

> L'installation du cluster lui-même (VM Proxmox, Ansible depuis la VM `infra`) est décrite dans [README.md](README.md). Ce document suppose que le cluster est opérationnel.

## Sommaire

1. [Comment ça marche](#1-comment-ça-marche)
2. [Mettre une nouvelle application sur le cluster](#2-mettre-une-nouvelle-application-sur-le-cluster) (une seule fois par appli)
3. [Déployer au quotidien](#3-déployer-au-quotidien)
4. [Vérifier et consulter les logs](#4-vérifier-et-consulter-les-logs)
5. [Revenir en arrière](#5-revenir-en-arrière)
6. [Secrets (mots de passe, clés d'API)](#6-secrets-mots-de-passe-clés-dapi)
7. [Règles de déploiement](#7-règles-de-déploiement)
8. [Dépannage](#8-dépannage)
9. [Annexe : prérequis côté Team Swarm](#annexe--prérequis-côté-team-swarm)

---

## 1. Comment ça marche

```
 Développeur                GitLab CI                    Harbor                    Cluster Swarm
 ───────────                ─────────                    ──────                    ─────────────
 git push ───────────►  build de l'image  ──push──►  stockage + scan
                              │                       de sécurité (Trivy)
                              │
                        clic "deploy" ─── docker stack deploy (SSH) ──►  manager
                                                                            │
                                                   pull de l'image ◄── workers
                                                                            │
                                                     Traefik voit les labels et
                                                     publie http://monapp.devops.lab
```

| Outil | Rôle |
|---|---|
| **GitLab CI** | construit l'image à chaque push et déploie sur clic |
| **Harbor** | registre d'images privé : stocke les images, les analyse, refuse celles qui ont des failles critiques |
| **Swarm** | fait tourner les conteneurs sur les workers et les relance s'ils tombent |
| **Traefik** | reçoit le trafic HTTP sur les managers et l'envoie vers la bonne application, d'après les **labels** du `stack.yml` |

Il n'y a **rien à configurer dans Traefik** : il suffit de mettre les bons labels dans la stack.

---

## 2. Mettre une nouvelle application sur le cluster

À faire **une seule fois** par application.

### Étape 1 : demander les accès

| Quoi | Qui le fait | Détail |
|---|---|---|
| Projet Harbor | Team Harbor | un projet par équipe ou par application, ex. `monprojet` |
| 2 comptes robot Harbor | Team Harbor | un robot **push** (pour le build), un robot **pull** (pour le déploiement) |
| Nom DNS | Team PKI (Bind9 sur `infra`) | `monapp.devops.lab` doit pointer vers les managers (ou vers le load balancer devant eux) |
| Clé SSH de déploiement | Team Swarm | clé autorisée pour l'utilisateur `deploy-ci` sur les managers |

### Étape 2 : ajouter un `Dockerfile` au dépôt

Contraintes :
- l'application écoute sur **un port HTTP fixe** (ex. `8080`) ;
- elle expose une route de santé (ex. `/health`) qui répond `200` quand elle est prête ;
- l'image contient `wget` ou `curl` pour le healthcheck, sinon adapter la commande de test ;
- le conteneur ne tourne pas en root (`USER` dans le Dockerfile) si possible.

### Étape 3 : ajouter `stack.yml` à la racine du dépôt

Modèle à copier. Remplacer `monapp`, le port et le domaine.

```yaml
services:
  web:
    image: ${IMAGE}:${TAG}                 # rempli par la CI, ne pas modifier
    networks: [traefik-public]
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://localhost:8080/health"]
      interval: 10s
      timeout: 5s
      retries: 3
      start_period: 20s
    deploy:
      replicas: 2                          # au moins 2 pour ne pas couper pendant les mises à jour
      placement:
        constraints: [node.role == worker] # les applis ne tournent jamais sur les managers
      resources:
        limits:   { cpus: "0.50", memory: 256M }
        reservations: { memory: 128M }
      update_config:
        parallelism: 1
        delay: 10s
        order: start-first                 # le nouveau conteneur démarre avant l'arrêt de l'ancien
        failure_action: rollback           # healthcheck KO => retour automatique à l'ancienne version
      rollback_config:
        parallelism: 1
      labels:
        - traefik.enable=true
        - traefik.http.routers.monapp.rule=Host(`monapp.devops.lab`)
        - traefik.http.routers.monapp.entrypoints=web
        - traefik.http.services.monapp.loadbalancer.server.port=8080

networks:
  traefik-public:
    external: true                         # réseau créé par Team Swarm, partagé avec Traefik
```

Attention : le nom du routeur (`routers.monapp`) et celui du service Traefik (`services.monapp`) doivent être **uniques sur tout le cluster**. On utilise le nom de l'application.

### Étape 4 : ajouter `.gitlab-ci.yml`

```yaml
stages: [build, deploy]

variables:
  IMAGE: $HARBOR_HOST/monprojet/monapp
  TAG: $CI_COMMIT_SHORT_SHA                # un tag par commit, jamais "latest"
  STACK_NAME: monapp

build:
  stage: build
  image: docker:29
  services: [docker:29-dind]
  script:
    - echo "$HARBOR_PUSH_PASSWORD" | docker login "$HARBOR_HOST" -u "$HARBOR_PUSH_USER" --password-stdin
    - docker build -t "$IMAGE:$TAG" .
    - docker push "$IMAGE:$TAG"

.deploy:
  stage: deploy
  image: docker:29-cli
  variables:
    DOCKER_HOST: ssh://deploy-ci@$SWARM_MANAGER
  before_script:
    - apk add --no-cache openssh-client
    - chmod 600 "$SSH_PRIVATE_KEY" && eval $(ssh-agent -s) && ssh-add "$SSH_PRIVATE_KEY"
    - mkdir -p ~/.ssh && cp "$SSH_KNOWN_HOSTS" ~/.ssh/known_hosts
    - echo "$HARBOR_PULL_PASSWORD" | docker login "$HARBOR_HOST" -u "$HARBOR_PULL_USER" --password-stdin
  script:
    - docker stack deploy -c stack.yml --with-registry-auth --detach=false "$STACK_NAME"

deploy_prod:
  extends: .deploy
  environment:
    name: production
    url: http://monapp.devops.lab
  rules:
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
      when: manual                         # la prod se déploie sur clic, jamais tout seul
```

À quoi servent les options :
- `--with-registry-auth` : transmet le compte robot **pull** aux nœuds, pour que les workers puissent télécharger l'image depuis Harbor.
- `--detach=false` : le job attend que tous les conteneurs soient démarrés et en bonne santé. Si le déploiement rate, **le pipeline passe en rouge**.

### Étape 5 : renseigner les variables GitLab

*Settings > CI/CD > Variables*, toutes en **Protected** (utilisables uniquement sur les branches protégées) :

| Variable | Type | Valeur | Masquée |
|---|---|---|---|
| `HARBOR_HOST` | Variable | `harbor.devops.lab` | non |
| `HARBOR_PUSH_USER` | Variable | nom du robot push | non |
| `HARBOR_PUSH_PASSWORD` | Variable | secret du robot push | **oui** |
| `HARBOR_PULL_USER` | Variable | nom du robot pull | non |
| `HARBOR_PULL_PASSWORD` | Variable | secret du robot pull | **oui** |
| `SWARM_MANAGER` | Variable | nom DNS des managers | non |
| `SSH_PRIVATE_KEY` | **File** | clé privée de déploiement | (impossible pour une clé SSH) |
| `SSH_KNOWN_HOSTS` | **File** | sortie de `ssh-keyscan <managers>` fournie par Team Swarm | non |

Ces variables peuvent être définies **une fois au niveau du groupe GitLab** au lieu de chaque projet.

### Étape 6 : premier déploiement

Pousser sur la branche principale, puis faire comme au quotidien (§3). Vérifier ensuite que `http://monapp.devops.lab` répond.

---

## 3. Déployer au quotidien

1. **Pousser** son code sur la branche principale (en général via une merge request).
2. Le job **build** construit l'image `monapp:<sha-du-commit>` et l'envoie dans Harbor.
3. Harbor **analyse l'image**. En cas de faille critique, elle sera refusée au déploiement.
4. Dans GitLab : *Build > Pipelines*, cliquer sur **▶ deploy_prod**.
5. Le job met à jour les conteneurs **un par un**, sans coupure. Il passe au vert quand tout est en place.

Si le nouveau conteneur ne démarre pas, ou si son healthcheck échoue, Swarm **remet l'ancienne version tout seul** et le job passe en rouge.

---

## 4. Vérifier et consulter les logs

Les commandes se lancent **sur un manager** (accès demandé à Team Swarm) :

```bash
docker stack ls                                  # toutes les applis déployées
docker stack services monapp                     # réplicas : "2/2" = tout va bien
docker service ps monapp_web --no-trunc          # état de chaque conteneur + erreurs
docker service logs -f --tail 100 monapp_web     # logs de tous les conteneurs du service
docker service inspect monapp_web --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'   # version en cours
```

Dans GitLab, *Operate > Environments > production* montre quel commit est déployé, et l'historique des déploiements.

Les logs de chaque conteneur sont limités à **100 Mo** sur le nœud. Au-delà, les plus anciens sont supprimés. Pour garder un historique, il faut une centralisation des logs.

---

## 5. Revenir en arrière

| Situation | Que faire |
|---|---|
| Le déploiement échoue (healthcheck KO) | Rien : Swarm revient tout seul à la version précédente |
| La nouvelle version tourne mais a un bug | GitLab : *Operate > Environments > production*, puis **Re-deploy** sur le déploiement précédent |
| Urgence, retour immédiat à la version d'avant | Sur un manager : `docker service rollback monapp_web` |

Comme chaque image est taguée avec le commit, redéployer un ancien pipeline remet **exactement** l'ancienne image.

---

## 6. Secrets (mots de passe, clés d'API)

**Jamais** de mot de passe en clair dans `stack.yml`, dans le Dockerfile ou dans le dépôt Git.

On utilise les **Docker secrets**. L'application lit le secret comme un fichier, dans `/run/secrets/<nom>` :

```yaml
services:
  web:
    secrets:
      - source: monapp_db_password_v1
        target: db_password            # lu dans /run/secrets/db_password
    environment:
      DB_PASSWORD_FILE: /run/secrets/db_password

secrets:
  monapp_db_password_v1:
    external: true
```

Créer le secret (sur un manager, une fois) :

```bash
printf '%s' 'le-mot-de-passe' | docker secret create monapp_db_password_v1 -
```

**Changer un secret** : un secret Swarm ne peut pas être modifié.
1. Créer `monapp_db_password_v2`.
2. Mettre `v2` dans `stack.yml` et déployer.
3. Supprimer l'ancien : `docker secret rm monapp_db_password_v1`.

---

## 7. Règles de déploiement

- **Nommage** : stack = nom de l'appli (`monapp`), routeur et service Traefik = nom de l'appli, secrets préfixés par le nom de l'appli et suffixés par une version (`monapp_xxx_v1`).
- **Images** : toujours taguées avec le commit. `latest` est interdit.
- **Placement** : toujours `node.role == worker`. Les managers sont réservés au cluster et à Traefik.
- **Réplicas** : au moins 2, sinon il y a une coupure à chaque mise à jour ou à chaque panne de nœud.
- **Ressources** : toujours des `limits`. Une appli sans limite peut saturer un worker et faire tomber ses voisines.
- **Healthcheck** : obligatoire. Sans lui, le retour automatique en arrière ne fonctionne pas.
- **Prod** : déploiement manuel (clic), uniquement depuis la branche principale.
- **Données persistantes** : pas de base de données sur le cluster sans validation de Team Swarm. Un volume Docker est local à un nœud et ne suit pas le conteneur s'il change de nœud.
- **HTTPS** : le cluster ne sert que du HTTP (port 80) pour l'instant. Ne pas exposer d'appli sensible sur Internet avant que Team Swarm ait activé HTTPS.

---

## 8. Dépannage

| Symptôme | Cause probable | Solution |
|---|---|---|
| Job build : `unauthorized` sur le push | robot push mal saisi ou sans droit sur le projet | vérifier `HARBOR_PUSH_*` et les droits du robot dans Harbor |
| Job deploy : `Permission denied (publickey)` | mauvaise clé ou variable `SSH_PRIVATE_KEY` non protégée sur une branche non protégée | vérifier la variable et que la branche est protégée |
| Job deploy : `Host key verification failed` | `SSH_KNOWN_HOSTS` absent ou obsolète | demander à Team Swarm la sortie à jour de `ssh-keyscan` |
| Réplicas à `0/2`, `No such image` | les workers n'arrivent pas à télécharger l'image | oubli de `--with-registry-auth`, ou robot pull sans droit |
| `x509: certificate signed by unknown authority` | les nœuds ne connaissent pas le certificat de Harbor | à corriger par Team Swarm (voir annexe) |
| Image refusée, message de vulnérabilité | Harbor a trouvé une faille critique | mettre à jour l'image de base ou les dépendances, puis rebuild |
| Conteneurs qui redémarrent en boucle | appli qui plante, ou healthcheck qui échoue | `docker service ps monapp_web --no-trunc` puis `docker service logs monapp_web` |
| Conteneur tué, `OOMKilled` | limite mémoire trop basse | augmenter `limits.memory` |
| `404 page not found` sur l'URL | labels Traefik faux ou réseau `traefik-public` manquant | vérifier `traefik.enable=true`, la règle `Host()`, le port et le réseau |
| `502 Bad Gateway` | mauvais port dans `loadbalancer.server.port` | mettre le port réel d'écoute de l'appli |
| Le job deploy tourne longtemps puis échoue | healthcheck jamais vert | augmenter `start_period`, vérifier la route `/health` |

Si le problème persiste, contacter Team Swarm avec : le nom de la stack, le lien du pipeline, et la sortie de `docker service ps <stack>_<service> --no-trunc`.

---

## Annexe : prérequis côté Team Swarm

Ces éléments sont réalisés **une fois par Team Swarm**. Ils ne sont **pas encore automatisés** dans les rôles Ansible de ce dépôt.

1. **Utilisateur `deploy-ci` sur les managers**, membre du groupe `docker`. Sa clé publique est limitée à l'API Docker dans `~deploy-ci/.ssh/authorized_keys` :
   ```
   command="docker system dial-stdio",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 AAAA... gitlab-ci
   ```
   Si la clé fuit, elle ne donne pas de shell. Elle reste toutefois puissante, puisqu'elle pilote Docker : la garder en variable *Protected*.
2. **Certificat de Harbor** sur tous les nœuds, si Harbor utilise une autorité interne : `/etc/docker/certs.d/harbor.devops.lab/ca.crt`.
3. **Pare-feu** : le runner GitLab doit joindre le port SSH des managers (`firewall_ssh_sources` dans l'inventaire). Les nœuds doivent joindre Harbor en 443.
4. **DNS** : un enregistrement par application, ou un wildcard `*.devops.lab`, vers les managers.
5. **Harbor**, par projet :
   - *Scan on push* activé ;
   - *Prevent vulnerable images from running* (sévérité Critical) ;
   - règle de rétention, par exemple garder les 20 derniers tags ;
   - tags immuables (optionnel).
6. **Fournir aux équipes de développement** : la sortie de `ssh-keyscan` des managers, et l'accès en lecture aux managers pour les commandes du §4.
