#!/usr/bin/env bash
# Prépare un nœud Swarm pour être piloté par Ansible
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# Résolution des noms du lab
sed -i '/# swarm-lab/,/# end swarm-lab/d' /etc/hosts
printf '# swarm-lab\n%s\n# end swarm-lab\n' "$HOSTS_ENTRIES" >> /etc/hosts

# Python pour Ansible
apt-get update -qq
apt-get install -y -qq python3 python3-apt sudo >/dev/null

# Clé publique de la VM control
install -d -m 700 -o vagrant -g vagrant /home/vagrant/.ssh
AUTH=/home/vagrant/.ssh/authorized_keys
touch "$AUTH"
grep -qxF "$(cat /tmp/ansible.pub)" "$AUTH" || cat /tmp/ansible.pub >> "$AUTH"
chown vagrant:vagrant "$AUTH" && chmod 600 "$AUTH"
rm -f /tmp/ansible.pub

echo "Nœud $(hostname) prêt pour Ansible"
