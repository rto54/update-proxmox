# update-proxmox

Met à jour le nœud Proxmox VE, ses conteneurs LXC et, en option, ses VMs Linux, puis envoie un rapport par email et/ou Telegram.

- Nœud : `apt-get dist-upgrade`, requis par Proxmox VE.
- Conteneurs et VMs : `apt`, `apk` (Alpine) ou `dnf`, détecté automatiquement.
- VMs : par clé SSH. L'agent QEMU doit être installé et activé. Les VMs Windows sont ignorées.
- Le rapport liste les échecs, les éléments ignorés et les redémarrages nécessaires. Le script ne redémarre jamais rien.

## Installation

```bash
apt install curl jq
install -m 755 update-proxmox.sh /usr/local/sbin/update-proxmox.sh
install -m 600 update-proxmox.conf.example /etc/update-proxmox.conf
nano /etc/update-proxmox.conf
```

Dans un cluster, installer le script sur chaque nœud : il ne traite que les invités du nœud local.

## VMs (option)

```bash
ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519   # si la clé n'existe pas, sans phrase secrète
ssh-copy-id -i /root/.ssh/id_ed25519.pub root@IP_DE_LA_VM
```

Puis `UPDATE_VMS="yes"` dans la configuration.

## Utilisation

```bash
update-proxmox.sh --dry-run      # liste ce qui serait traité et teste les accès SSH
update-proxmox.sh --test-notif   # teste l'email et Telegram
update-proxmox.sh                # mise à jour réelle
```

Code retour : 0 si tout est bon, 1 en cas d'échec, 2 si le script n'a pas pu démarrer.

## Planification

`crontab -e` en root, le dimanche à 4 h. Dans un cluster, décaler l'heure sur chaque nœud.

```cron
0 4 * * 0 /usr/local/sbin/update-proxmox.sh >/dev/null
```

Un log par exécution est créé dans `/var/log/proxmox-update`, conservé 30 jours.
