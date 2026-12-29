# update-proxmox

Met à jour le nœud Proxmox VE, ses conteneurs LXC et, en option, ses VMs Linux, puis envoie un rapport par email et/ou Telegram.

- Nœud : `apt-get dist-upgrade`, requis par Proxmox VE.
- Conteneurs et VMs : `apt`, `apk` (Alpine) ou `dnf`, détecté automatiquement.
- VMs : par clé SSH. L'agent QEMU doit être installé et activé. Les VMs Windows sont ignorées.
- Chaque conteneur et VM apparaît avec son nom et son IPv4, si elle est connue. Pour une VM, il faut l'agent QEMU ou une IP fixe cloud-init.
- Le rapport liste les échecs, les éléments ignorés et les redémarrages nécessaires. Le script ne redémarre jamais rien.

Testé sur Proxmox VE avec Debian 13 (trixie) : nœud et conteneurs LXC. La mise à jour des VMs n'a été testée qu'en simulation.

## Installation

En root, sur le nœud :

```bash
apt install git curl jq
git clone https://github.com/rto54/update-proxmox /root/update-proxmox
cd /root/update-proxmox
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

Lancer la mise à jour manuelle dans `tmux` ou `screen` : une coupure SSH pourrait interrompre `apt`. L'écran reste muet pendant les mises à jour, le détail va dans le log :

```bash
tail -f "$(ls -t /var/log/proxmox-update/update-*.log | head -1)"
```

Exemple de rapport :

```text
Mise à jour Proxmox pve3 : OK

Redémarrage nécessaire (2) :
- Nœud pve3 (noyau 7.0.14-36-pve, installé 7.0.14-37-pve)
- CT 102 (web, 192.168.1.12)

Mis à jour (3) :
- Nœud pve3
- CT 102 (web, 192.168.1.12)
- CT 103 (dns, 192.168.1.13)

Ignorés (1) :
- VM 200 (win-ad, 192.168.1.20) : mise à jour des VMs désactivée
```

Code retour : 0 si tout est bon, 1 en cas d'échec, 2 si le script n'a pas pu démarrer.

## Planification

`crontab -e` en root, le dimanche à 4 h. Dans un cluster, décaler l'heure sur chaque nœud.

```cron
0 4 * * 0 /usr/local/sbin/update-proxmox.sh >/dev/null
```

Un log par exécution est créé dans `/var/log/proxmox-update`, conservé 30 jours.

Configurer au moins une notification : sans elle, un échec ou un redémarrage nécessaire passe inaperçu.

## Après la mise à jour

Redémarrer le nœud redémarre aussi ses conteneurs. Avant de le faire :

- En cluster, vérifier le quorum (`pvecm status`) et traiter un seul nœud à la fois.
- Vérifier que les conteneurs et VMs ont `onboot: 1`, sinon ils resteront arrêtés.

Le script ne fait ni snapshot ni sauvegarde : le planifier après les sauvegardes.

## Dépannage

| Message | Cause probable |
|---|---|
| `Nœud … : apt a échoué` | Voir le log. Sans abonnement, le dépôt `enterprise` renvoie une erreur 401 : utiliser `pve-no-subscription`. |
| `CT … : code 100` | `apt` a échoué dans le conteneur (dépôt, réseau, paquet cassé). Voir le log. |
| `gestionnaire de paquets non géré` | Ni `apt`, ni `apk`, ni `dnf` dans l'invité. |
| `IP inconnue` | Agent QEMU absent ou désactivé dans la VM. |
| `SSH ou sudo refusé` | Clé non installée, ou `sudo` demande un mot de passe. Home Assistant OS : l'ajouter à `IGNORED_VMS`. |
| `droits trop ouverts` | `chmod 600 /etc/update-proxmox.conf` |

## Mettre à jour le script

```bash
cd /root/update-proxmox && git pull
install -m 755 update-proxmox.sh /usr/local/sbin/update-proxmox.sh
```
