# Nouveautés de Prepare Disk

Chaque version commence par `## numéro — date`, suivi de quelques lignes simples.
C'est ce texte qui s'affiche sur GitHub et dans l'app (Réglages › Mise à jour).

## 1.6.2 — 18 décembre 2026

- Corrigé : à la fin d'une restauration, l'app pouvait déconnecter et reconnecter sans arrêt le port d'un Mac resté sur la pomme. Elle n'y touche plus tant que le Mac n'a pas redémarré, n'essaie ensuite que quelques fois, puis dit quoi faire.
- « Où brancher le câble » est plus clair : une carte dessinée par famille de Mac, avec le port DFU en bleu et un repère simple (« le plus près de l'écran », « celui du milieu »). Les ports sont dessinés dans leur vrai sens : couchés sur les portables, debout sur les Mac de bureau. Le Mac Pro est ajouté.
- Rappel avant et pendant une restauration : pour l'inscription automatique, branchez le câble Ethernet du Mac avant la fin. Elle ne se lance qu'à son premier démarrage.

## 1.6.1 — 17 décembre 2026

- Un son prévient quand un Mac est restauré. Son volume se règle de 0 à 100 % dans « DFU et installation », et il s'entend même si le son de ce Mac est baissé ou coupé : le volume est réglé le temps du son, puis remis comme avant. Une case permet de le désactiver.
- Pendant une restauration, le Finder ne s'ouvre plus tout seul sur le Mac en cours d'installation.
- Chaque Mac en cours de restauration a son compteur. À la fin, la durée reste affichée jusqu'à ce qu'on débranche le Mac, et elle est rappelée dans la notification.
- Nouveaux raccourcis : ⌥⇧E met en DFU (c'était ⌘D, il reste modifiable) et ⌥⇧R ouvre « Effacer et installer… », toujours avec confirmation.
- Un Mac restauré pendant que ce Mac est verrouillé n'est plus annoncé en échec. Apple Configurator ne le voyait pas démarrer et abandonnait au bout de 10 minutes : l'app le reconnecte au déverrouillage, sans toucher au câble, et vérifie elle-même le système installé. S'il s'est endormi entre-temps, elle demande de le réveiller (une touche suffit).
- Assistant système plus sûr. L'installateur macOS est lancé depuis une copie vérifiée que personne ne peut modifier, et seul le vrai programme d'Apple est accepté. Ranger un installateur ou mettre à jour l'app ne peut plus être détourné vers un autre dossier, et un ancien assistant ne peut plus être remis en place. La première fois, macOS contrôle la copie de chaque version de macOS (environ 2 minutes) ; ensuite, plus d'attente.

## 1.6.0 — 16 décembre 2026

- Nouvelle page « DFU et installation » : un clic, ou ⌘D, met en DFU les Mac branchés en USB-C. L'app vérifie qu'Apple Configurator voit bien chaque Mac ; sinon elle corrige toute seule, sans toucher au câble. Si ça ne suffit pas, elle dit quoi faire : mauvais port, câble, autorisation de macOS.
- Apple Configurator ne voit plus aucun Mac en DFU après un moment d'inactivité : c'est un défaut de Configurator. Prepare Disk le remarque et le remet en marche.
- On installe un système directement depuis l'app, comme avec Apple Configurator : on choisit un IPSW, le Mac passe en DFU, il est effacé, puis le système est installé, avec sa progression. Il faut l'app gratuite Apple Configurator.
- Plusieurs Mac s'installent en même temps si la place libre le permet, sinon l'un après l'autre, tout seuls. La place libre est affichée en vert quand trois Mac peuvent s'installer à la fois, en orange pour un ou deux, en rouge s'il n'y en a pas assez.
- On coche les ports USB-C à commander, un ou plusieurs. Un Mac en cours d'installation n'est pas interrompu.
- Chaque Mac branché affiche son modèle, sa version de macOS et son numéro de série, qu'un clic copie. Ils apparaissent pendant une installation ; pour un Mac déjà allumé, cliquez « Identifier ». Un Mac en DFU ne les donne pas, mais l'app retrouve le numéro de série de ceux qu'elle a déjà vus.
- Une installation interrompue laissait jusqu'à 27 Go de fichiers temporaires d'Apple Configurator sur le disque : ils sont supprimés tout seuls.
- Un clic redémarre aussi un Mac branché, même figé. Le choix des ports, le DFU et le redémarrage sont aussi dans l'icône de la barre des menus.
- Le raccourci se change, et peut marcher dans toutes les apps.
- Les téléchargements suivent un ordre, du plus récent au moins récent : les Mac, puis les iPad en commençant par l'A16. Pour le changer, glissez une ligne ou cliquez « En premier » : le téléchargement placé en tête démarre tout de suite.
- Chaque téléchargement a son bouton pause. Il reste en pause même si l'app est fermée, et reprend où il en était.
- Correction : annuler un téléchargement juste après l'avoir lancé pouvait faire planter l'app.
- Disque déjà préparé : on choisit quels macOS refaire. Les autres sont gardés, le disque n'est pas effacé.
- Chaque macOS écrit sur un disque est relu en entier et comparé à l'original : un installateur abîmé est signalé tout de suite, au lieu d'être découvert au moment d'installer.
- Les installateurs macOS de ce Mac sont eux aussi contrôlés de bout en bout, comme les IPSW.
- Les installateurs macOS gardent la signature d'Apple, que macOS vérifie avant d'installer. Ceux d'avant, sans elle, sont signalés et à retélécharger.
- Brancher un disque déjà préparé lance le contrôle de ses macOS.

## 1.5.11 — 4 novembre 2026

- L'icône de la barre des menus devient une petite app à part : un clic sur Prepare Disk ouvre toujours la fenêtre du premier coup, et quitter l'app ne touche plus à l'icône.
- Après une mise à jour, l'icône ne reste plus bloquée sur l'ancienne version.

## 1.5.10 — 3 novembre 2026

- Bouton pause dans l'icône de la barre des menus : les téléchargements s'arrêtent pendant 1 heure, puis reprennent tout seuls où ils en étaient. Le bouton lecture les relance tout de suite.

## 1.5.9 — 3 novembre 2026

- Mémoire : la vérification des IPSW ne prend plus des Go de RAM (jusqu'à faire planter un Mac au premier lancement).
- Téléchargements : un fichier n'est plus téléchargé deux fois en même temps (par l'app et l'icône de la barre des menus, ou pendant la pause avant un nouvel essai).
- « Tout télécharger » (IPSW et loops) ne prend plus les IPSW décochés, qui étaient supprimés juste après.
- Une page d'erreur du serveur n'est plus prise pour un téléchargement réussi.
- L'icône de la barre des menus se réinstalle si elle ne démarre plus après une réinstallation de l'app.
- Assistant système plus strict sur les chemins (mis à jour tout seul, sans mot de passe).
- Messages plus justes : mot de passe annulé, mot de passe non demandé quand l'assistant est configuré.

## 1.5.8 — 2 novembre 2026

- Une seule icône Prepare Disk dans le Dock : l'icône de la barre des menus n'y apparaît plus comme une deuxième app.

## 1.5.7 — 2 novembre 2026

- Accès complet au disque : mieux détecté sur un compte récent (le bandeau rouge restait affiché alors que l'accès était activé).

## 1.5.6 — 2 novembre 2026

- Désinstallation complète : Réglages › Général › Désinstaller…, ou dans le Terminal avec `curl -fsSL https://raw.githubusercontent.com/BobyCharbon/prepare_disk/main/uninstall.sh | bash`.
- L'icône de la barre des menus se réinstalle toute seule si elle a été arrêtée.
- Mot de passe administrateur laissé vide : un message explique que macOS l'exige.

## 1.5.5 — 2 novembre 2026

- Correction : l'app s'ouvre de nouveau quand l'icône de la barre des menus est en marche (y compris après « Relancer »).

## 1.5.4 — 2 novembre 2026

- Mise à jour possible sans mot de passe administrateur : la nouvelle version s'installe alors dans le dossier Applications de l'utilisateur.
- Plus de copies de l'app qui s'empilent après une mise à jour ratée, et une seule fenêtre Prepare Disk à la fois.
- Accès complet au disque : un bouton « Relancer », car macOS ne l'applique qu'au lancement suivant.
- Sur un compte standard, la configuration unique demande le nom et le mot de passe d'un administrateur.

## 1.5.3 — 2 novembre 2026

- Correction de l'affichage sur un Mac neuf : la fenêtre n'est plus coupée en haut et les onglets de gauche s'affichent de nouveau.

## 1.5.2 — 30 octobre 2026

- Icône de la barre des menus plus lisible : un grand ✓ quand tout est à jour, une flèche pendant un téléchargement, un « ! » s'il manque quelque chose.
- Les loops GarageBand ne sont plus dans Versions validées : elles se choisissent dans Préparer un disque.

## 1.5.1 — 30 octobre 2026

- Corrigé : un installateur ou un IPSW vérifié pendant qu'on le copiait restait marqué « abîmé ». Il est maintenant revérifié dès qu'il change, et rien n'est vérifié tant qu'une copie est en cours.
- L'icône de la barre des menus et l'app partagent leurs vérifications.

## 1.5.0 — 30 octobre 2026

- L'app s'ouvre sur Versions validées ; tout réglage manquant (accès complet au disque, configuration unique, arrière-plan, notifications) s'affiche en rouge tout en haut, avec un bouton qui y mène, et disparaît une fois réglé.
- L'icône de la barre des menus s'installe d'office avec l'app.
- Téléchargements : reprise là où ils en étaient après une coupure (Wi-Fi, app quittée, redémarrage), attente du retour du réseau au lieu d'échouer, temps restant plus juste et total en haut de la page.
- Chaque fichier est certifié intact avant d'être marqué « Sur ce Mac » (empreinte SHA-1 des IPSW, signature Apple et version des macOS) ; un fichier abîmé est retéléchargé.
- Les téléchargements de l'icône sont visibles et annulables dans l'app, et l'icône montre ceux de l'app.
- Les anciennes versions sont supprimées définitivement, seulement une fois leur remplaçante certifiée.
- Espace disque libre et nécessaire affiché dans Versions validées et dans l'icône.
- Mise à jour obligatoire : installée seule, même sans droits administrateur ; l'app est bloquée tant qu'elle n'est pas faite.
- La configuration unique ne sera plus jamais à refaire : l'assistant se met à jour tout seul (dernière fois pour cette version).

## 1.4.0 — 30 octobre 2026

- App signée par un développeur Apple et notarisée : elle s'ouvre directement, sans avertissement ni passage par les Réglages.
- Icône dans la barre des menus : elle montre si toutes les versions validées sont sur le Mac, même quand l'app est fermée.
- Téléchargement automatique (interrupteur dans Versions validées) : télécharge seul les versions validées, garde le Mac éveillé, recommence en cas d'échec sans inonder le réseau.
- Les macOS sont téléchargés depuis le paquet officiel d'Apple : plus rapide, plus de blocage sur les anciennes versions, ni passage par Applications.
- Configuration unique : le mot de passe administrateur n'est demandé qu'une seule fois.
- Plus de demande du trousseau au démarrage ni en changeant de version.
- Dernières versions d'Apple en rose, versions validées aux couleurs de l'entreprise ; menu réorganisé.

## 1.3.0 — 30 octobre 2026

- Mode administrateur activable d'un clic, en haut de Versions validées : on peut changer et télécharger d'autres versions sans rien publier, et publier seulement si on le veut.
- En coupant le mode administrateur, le Mac revient à la liste publiée.
- « Versions validées » est maintenant tout en haut du menu, et « Préparer un disque » a sa propre section.

## 1.2.0 — 30 octobre 2026

- Versions validées centralisées : l'administrateur choisit les versions et les publie, tous les Mac les reçoivent automatiquement (au démarrage et toutes les 30 minutes).
- Sur les Mac des utilisateurs, ces versions sont verrouillées ; une notification invite à télécharger les nouvelles.
- Nouvel onglet Réglages › Administration pour activer le mode administrateur.
- L'app se met à jour toute seule, sans réglage : au démarrage, puis toutes les heures dès que rien n'est en cours.

## 1.1.0 — 30 octobre 2026

- Chaque IPSW est reconnu par son contenu (modèles d'iPad et numéro de build), plus seulement par son nom : un fichier renommé ou posé dans le mauvais dossier est repéré et proposé au rangement.
- « Tout ranger » ne demande le mot de passe qu'une seule fois.
- L'app se met à jour toute seule : elle relit les fichiers en continu et vérifie les versions d'Apple régulièrement, plus besoin du bouton Actualiser.

## 1.0.0 — 30 octobre 2026

- Première version de l'app, qui remplace le script prepare_disk.
- Télécharge les 3 macOS validés et crée le disque bootable (une partition par macOS + DataExternalDrive).
- Ajoute les IPSW iPad et Mac (seulement des versions encore signées par Apple) et, si on veut, les loops GarageBand.
- Onglet « Versions validées » : toutes les versions au même endroit, « sur ce Mac » et « dernière version Apple » visibles d'un coup d'œil, bouton « Tout télécharger ».
- Range tout dans ~/prepare_disk, renomme les IPSW « Modèle - Version », retrouve les fichiers ailleurs sur le Mac et les range en un clic (un seul mot de passe).
- Un téléchargement raté recommence tout seul ; les anciennes versions vont à la corbeille une fois les nouvelles téléchargées.
- Compare un disque déjà préparé avec les versions validées et les dernières d'Apple.
- Se met à jour toute seule depuis GitHub.
