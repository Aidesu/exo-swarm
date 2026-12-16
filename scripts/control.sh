#!/usr/bin/env bash
# Prépare la VM control : Ansible + clé SSH + collections
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

sed -i '/# swarm-lab/,/# end swarm-lab/d' /etc/hosts
printf '# swarm-lab\n%s\n# end swarm-lab\n' "$HOSTS_ENTRIES" >> /etc/hosts

apt-get update -qq
apt-get install -y -qq python3 pipx git rsync >/dev/null

# Clé privée Ansible
install -d -m 700 -o vagrant -g vagrant /home/vagrant/.ssh
install -m 600 -o vagrant -g vagrant /tmp/ansible_key /home/vagrant/.ssh/id_ed25519
rm -f /tmp/ansible_key

# ssh manuel vers les nœuds (ssh manager1 ...) : le lab est recréé souvent,
# on accepte les nouvelles clés d'hôte comme le fait Ansible
cat > /home/vagrant/.ssh/config <<'EOF'
Host manager* worker* 10.10.10.*
  StrictHostKeyChecking accept-new
EOF
chown vagrant:vagrant /home/vagrant/.ssh/config && chmod 600 /home/vagrant/.ssh/config

# ansible-core 2.22 (branche maintenue, demande Python >= 3.13 => VM control en Debian 13)
# --force : réinstalle si la version demandée change
sudo -u vagrant -H bash -lc '
  pipx install --force "ansible-core~=2.22.0" >/dev/null
  pipx ensurepath >/dev/null
  export PATH="$HOME/.local/bin:$PATH"
  cd ~/ansible && ansible-galaxy collection install --upgrade -r requirements.yml
'

echo "VM control prête : vagrant ssh control puis cd ~/ansible"
