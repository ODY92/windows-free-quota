# OpenCode Free Quota — Windows

Pile locale qui fait tourner un **bridge compatible OpenAI** devant les modèles
gratuits d'OpenCode, sort par **deux chemins réseau** (Cloudflare WARP et/ou IP de
la machine), et **rotateur** qui ne gaspille pas de quota quand le plafond
journalier est atteint.

Le but n'est pas de promettre un quota infini. Le but est de **ne plus perdre de
requêtes** quand une sortie est refusée, et de **savoir quand le quota revient**
au lieu de tourner en boucle.

---

## Installation en une commande

Ouvre **PowerShell** (pas besoin d'être admin, le script s'élève seul) et colle :

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/ODY92/windows-free-quota/main/install.ps1 -OutFile $env:TEMP\ofq-install.ps1; & $env:TEMP\ofq-install.ps1"
```

Le script installe, sans intervention :

| Composant | Version épinglée | Rôle |
|---|---|---|
| [Bun](https://github.com/oven-sh/bun) | `1.4.5` | exécute le bridge |
| [gost](https://github.com/go-gost/gost) | `3.3.3` | convertit le SOCKS5 de WARP en proxy HTTP |
| [Cloudflare WARP](https://1.1.1.1/) | `26.9.3927.0` (winget `Cloudflare.Warp`) | seconde sortie IP |
| bridge | locale, dans `bridge/` | API OpenAI sur `127.0.0.1:20129` |

Puis il crée deux tâches planifiées (`OpenCodeFreeBridge`, `OpenCodeFreeRotator`),
écrit le provider `free-bridge` dans `~/.config/opencode/opencode.json` et vérifie
le chemin complet par une **vraie requête** de 1 token.

À la fin, tu choisis un modèle du provider **OpenCode Free Bridge** dans OpenCode.
Le bridge doit rester lancé : les tâches s'en chargent à chaque ouverture de session.

### Options

Les options se passent à `install.ps1` et sont transmises à `setup.ps1` :

```powershell
# sans WARP : une seule sortie, l'IP de la machine
.\install.ps1 -SkipWarp

# garder le trafic derrière WARP uniquement (aucune sortie en direct)
.\install.ps1 -WarpOnly

# ne pas créer les tâches planifiées
.\install.ps1 -NoTasks

# ne pas installer le prompt système AGENTS.md
.\install.ps1 -NoAgents
```

Avec la commande en une ligne, ajoute l'option après `-File` :

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/ODY92/windows-free-quota/main/install.ps1 -OutFile $env:TEMP\ofq-install.ps1; & $env:TEMP\ofq-install.ps1 -WarpOnly"
```

### Prompt système AGENTS.md

L'installeur dépose `config/AGENTS.md` dans `~/.config/opencode/AGENTS.md` et
l'ajoute au tableau `instructions` de `opencode.json`. OpenCode le charge donc au
début de chaque session, dans tous les projets, même ceux qui ont leur propre
`AGENTS.md`.

C'est un prompt, pas un réglage : il décrit le style de réponse attendu (première
ligne `[ody|gpt]`, tutoiement, pas de données de jeu inventées, statut honnête) et
fait adopter au modèle le profil d'un développeur reverse engineering.

- Un `AGENTS.md` déjà présent est sauvegardé en `.bak.<date>` avant remplacement.
- Une entrée `instructions` déjà présente est conservée, la nouvelle est ajoutée.
- `-NoAgents` saute l'étape ; `uninstall.ps1` retire le fichier et son entrée.

Un prompt système n'est pas une garantie : le modèle peut n'en suivre qu'une
partie, et il ne change rien au quota côté amont. Édite le fichier après
installation si tu veux un autre comportement : il est relu à chaque session.

### Désinstallation

```powershell
powershell -File "$env:LOCALAPPDATA\windows-free-quota\app\uninstall.ps1"
```

Elle supprime les tâches, arrête les processus et retire le provider de la config
OpenCode. Bun, gost et WARP restent installés ; `-RemoveTools` les enlève (WARP
n'est jamais désinstallé automatiquement).

---

## Commandes utiles

```powershell
# état complet : processus, IP de sortie, pool, compteurs, dernières lignes du rotateur
powershell -File "$env:LOCALAPPDATA\windows-free-quota\app\src\status.ps1"

# forcer une rotation WARP maintenant (vérifiée par une requête réelle)
powershell -File "$env:LOCALAPPDATA\windows-free-quota\app\src\rotator.ps1" -Once

# auto-test de la logique pure (lecture du pool, calcul de /24, plafonds)
powershell -File "$env:LOCALAPPDATA\windows-free-quota\app\src\rotator.ps1" -SelfTest
```

---

## Comment ça marche

```
OpenCode ──HTTP──> 127.0.0.1:20129  (bridge Bun)
                          │
                 pool "priority-failover"
                    │                │
        WARP  ──────┘                └────── IP de la machine
     127.0.0.1:8898 (gost)
                    │
            127.0.0.1:40000 (SOCKS5 WARP)
```

Le bridge choisit une sortie par requête, dans l'ordre du pool. Quand une sortie
répond `429`, elle est mise **en cooldown** sur la durée du `Retry-After` et la
requête repart par la suivante. Plus besoin de redémarrer quoi que ce soit à la main.

Le rotateur, lui, tourne toutes les 60 s et applique trois garde-fous :

- **plafond** de 6 rotations par heure ;
- **cooldown** de 300 s entre deux rotations, et backoff de 300 s après un reset
  non prouvé ;
- **« toutes les sorties en cooldown » → aucune rotation.** C'est le cas d'un
  quota journalier : aucune rotation ne rend le quota, elle ne ferait que couper
  la session en cours.

Il ne redémarre le bridge que si WARP n'est plus joignable (tunnel mort), pas sur
un simple refus de quota.

Après chaque rotation, il efface `pool-health.json` : le cooldown appartient à
l'ancienne IP WARP et ne doit pas être hérité par la nouvelle.

---

## Ce qui est mesuré et ce qui ne l'est pas

Mesuré le **2026-12-01** sur CachyOS, même architecture logicielle (bridge v2.4.0 vendored ici) :

- Le quota est **journalier** : l'amont renvoie `429` avec `Retry-After: 20576`
  secondes, soit un reset vers **minuit UTC**. Une rotation WARP n'y change rien.
- Deux plages WARP seulement (`104.28.211.x`, `104.28.243.x`) : la rotation sature
  vite, et une IP qui change dans le même `/24` n'ouvre probablement pas un
  nouveau seau.
- Latence identique avec et sans WARP (~0,11 s sur `api.ipify.org`) : le tunnel
  n'apporte aucun gain de vitesse.
- Le volume dominant est le **contexte renvoyé à chaque étape** (248 Mo envoyés
  pour 36 Mo reçus sur une journée de travail). Ni le pool ni la rotation ne
  réduisent ça ; seules des sessions plus courtes le font.

Non vérifié, à contrôler chez toi :

- **Aucune exécution de ce portage Windows.** Il n'y avait ni machine Windows ni
  `pwsh` Windows. Ce qui a été fait : analyse syntaxique des 7 scripts par le
  parseur PowerShell 7.4.6 (0 erreur), 9 assertions de logique pure dans
  `rotator.ps1 -SelfTest`, 8 assertions sur l'écriture du JSON de config.
  Aucun test de bout en bout, aucun lancement réel.
- `warp-cli mode proxy` sur le client Windows : la commande existe dans le CLI
  (vérifié sur le client Linux) et le script **échoue franchement** si le build
  Windows la refuse, au lieu de continuer à l'aveugle. Repli documenté dans le
  message d'erreur.
- La clé de comptage exacte du quota (par IP, par `/24`, par projet, en octets ou
  en tokens). Le « ~410 Mo par IP » du README du bridge n'a jamais été mesuré.

---

## Fichiers

```
install.ps1   bootstrap : élévation, téléchargement, extraction -> setup.ps1
setup.ps1     installation réelle : outils, bridge, config, tâches, vérification
uninstall.ps1 retrait des tâches, processus et provider
src/common.ps1  chemins, détection des exécutables, lecture du pool
src/stack.ps1   démarre gost + bridge (idempotent, -Restart pour forcer)
src/rotator.ps1 surveillance + rotation gardée (-Once, -SelfTest)
src/status.ps1  état lisible : processus, IP, pool, compteurs
bridge/         bridge v2.4.0 (Bun), MIT, avec son package.json d'origine
config/opencode-provider.json  bloc provider à fusionner dans opencode.json
config/AGENTS.md              prompt système copié dans ~/.config/opencode/
```

Tout ce qui est personnel vit **hors du dépôt**, dans
`%LOCALAPPDATA%\windows-free-quota\` : `bridge\proxy.json`, `bridge\pool-health.json`,
`state\`, `logs\`. Un `install.ps1` relancé remplace `app\` et laisse ces fichiers
intacts.

---

## Dépannage

| Symptôme | Vérification |
|---|---|
| Le bridge ne démarre pas | `%LOCALAPPDATA%\windows-free-quota\logs\bridge.err.log` |
| WARP injoignable | `warp-cli --accept-tos status`, puis `warp-cli --accept-tos connect` |
| Le port 40000 ne répond pas | mode `proxy` non actif : `warp-cli --accept-tos mode proxy` |
| `429` malgré tout | c'est le quota amont ; attends le reset (voir `Retry-After`) |
| OpenCode ne voit pas les modèles | la clé du provider doit être `providers` (v2) ou `provider` (v1), le script suit celle du fichier existant |

---

## Portée et licence

Ce dépôt automatise l'usage des modèles gratuits d'OpenCode via son propre
endpoint public, sans compte payant. Il redistribue le bridge sous sa licence
d'origine (MIT, voir `bridge/package.json`). Utilise-le pour ce que tu veux :
le risque d'un changement côté amont ou d'un blocage reste le tien.

Aucune garantie. Les versions épinglées sont celles vérifiées le 2026-12-01.
