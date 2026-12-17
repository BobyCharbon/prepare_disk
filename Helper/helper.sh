#!/bin/bash
# Assistant de Prepare Disk : seules ces opérations sont permises en root, sans mot de passe.
# Installé une fois (mot de passe administrateur), il se met ensuite à jour tout seul depuis l'app signée.
HELPER_VERSION=13
HELPER=/Library/PrivilegedHelperTools/com.bobycharbon.preparedisk.helper
TEAM='identifier "com.bobycharbon.preparedisk" and anchor apple generic and certificate leaf[subject.OU] = "GS2B6GA9JA"'
DFU='identifier "com.bobycharbon.preparedisk.dfu" and anchor apple generic and certificate leaf[subject.OU] = "GS2B6GA9JA"'
CHECKED=/var/root/preparedisk-installateurs   # installateurs macOS vérifiés (voir installer_copy)
CREATOR='identifier "com.apple.InstallAssistant.createinstallmedia" and anchor apple'
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
refuse() { echo "Assistant : refusé ($*)" >&2; exit 2; }
# Aucun « .. » : « /Users/../etc » passerait sinon la vérification du dossier.
for arg in "$@"; do [[ "/$arg/" == */../* ]] && refuse "chemin $arg"; done
# Disque ou volume externe et physique uniquement (jamais le disque interne).
external() {
    local info
    info=$(diskutil info -plist "$1" 2>/dev/null) || return 1
    [ "$(plutil -extract Internal raw -o - - <<<"$info" 2>/dev/null)" = "false" ]
}
# Renomme sans jamais suivre de lien : un lien posé à la place du nom d'arrivée est remplacé, pas suivi (mv, lui, le suivrait).
rename_to() {
    /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' -- "$1" "$2"
}
# Dossier de root ($dir), effacé à la fin : ce qu'on y copie puis vérifie, plus personne ne peut le changer avant son usage.
private_folder() {
    dir=$(mktemp -d /var/root/preparedisk.XXXXXX) || refuse "copie"
    trap 'rm -rf "$dir"' EXIT
}
# Copie l'app Prepare Disk dans $dir et vérifie qu'elle est signée par l'équipe.
signed_copy() {
    [[ "$(basename "$1")" == "Prepare Disk.app" ]] || refuse "app $1"
    private_folder
    ditto "$1" "$dir/Prepare Disk.app" || refuse "copie"
    codesign --verify --deep --strict -R="$TEAM" "$dir/Prepare Disk.app" || refuse "signature"
}
# Programme ou bibliothèque (Mach-O), d'après ses 4 premiers octets.
is_program() {
    local LC_ALL=C magic=
    IFS= read -r -d '' -n 4 magic < "$1"
    [[ "$magic" == $'\xcf\xfa\xed\xfe' || "$magic" == $'\xca\xfe\xba\xbe' || "$magic" == $'\xca\xfe\xba\xbf' || "$magic" == $'\xce\xfa\xed\xfe' ]]
}
# Copie vérifiée d'un installateur macOS ($installer), dans un dossier de root. Chaque programme qu'il contient doit être signé par
# Apple : la signature de l'app elle-même ne couvre pas son contenu. Sur le même disque, la copie est un clone : instantanée, sans
# place prise tant que l'original existe. Elle est alors gardée d'une fois à l'autre, car macOS fait passer plus de 2 minutes
# d'antivirus à une copie qu'il ne connaît pas ; elle est refaite si l'original change, et effacée s'il disparaît.
installer_copy() {
    local name stamp key
    name=$(basename "$1")
    [[ "$name" == Install\ macOS*.app ]] || refuse "installateur $1"
    forget_stale
    stamp=$(identity "$1")
    local words=($stamp)
    [ ${#words[@]} -eq 6 ] || refuse "installateur incomplet $1"
    # Une copie gardée n'arrive dans $CHECKED qu'une fois vérifiée, et n'y est plus jamais modifiée.
    key=$(printf '%s|%s' "$1" "$stamp" | shasum | cut -c1-16)
    installer="$CHECKED/$key/$name"
    [ -d "$installer" ] && return
    private_folder
    cp -cRp "$1" "$dir/$name" 2>/dev/null || ditto "$1" "$dir/$name" || refuse "copie de l'installateur : assez de place sur ce Mac ?"
    # Un lien qui sort de la copie mènerait à des fichiers modifiables.
    [ -z "$(find "$dir/$name" -type l \( -lname '/*' -o -lname '*..*' \))" ] || refuse "liens de $1"
    # Le programme lancé en root est bien celui d'Apple pour créer un disque, pas un autre de ses outils renommé.
    codesign --verify --ignore-resources -R="$CREATOR" "$dir/$name/Contents/Resources/createinstallmedia" || refuse "signature de $1"
    while IFS= read -r -d '' file; do
        if is_program "$file"; then codesign --verify --ignore-resources -R="anchor apple" "$file" || refuse "signature de $1"
        elif [ -x "$file" ]; then chmod a-x "$file"; fi   # un script : aucun dans un installateur d'Apple
    done < <(find "$dir/$name" -type f -print0)
    installer="$dir/$name"
    # Sur un autre disque, c'est une vraie copie de 17 Go : elle sert cette fois, puis elle est effacée.
    [ "$(stat -f %d "$1")" = "$(stat -f %d /var/root)" ] || return 0
    printf '%s\n%s\n' "$1" "$stamp" > "$dir/origine"
    mkdir -p -m 700 "$CHECKED" || return 0
    [ -e "$CHECKED/$key" ] || mv "$dir" "$CHECKED/$key" || return 0
    installer="$CHECKED/$key/$name"
}
# Fichier, taille et date de l'Info.plist et de l'image système : change dès que l'installateur est remplacé.
identity() {
    stat -f '%i %z %m' "$1/Contents/Info.plist" "$1/Contents/SharedSupport/SharedSupport.dmg" 2>/dev/null | tr '\n' ' '
}
# Copies dont l'original a disparu ou changé : elles prendraient jusqu'à 17 Go chacune pour rien.
forget_stale() {
    local entry origin stamp
    for entry in "$CHECKED"/*; do
        [ -e "$entry" ] || continue
        origin=""; stamp=""
        { IFS= read -r origin; IFS= read -r stamp; } < "$entry/origine" 2>/dev/null
        [ -n "$origin" ] && [ "$(identity "$origin")" = "$stamp" ] || rm -rf "$entry"
    done
    # Dossiers de travail laissés par un assistant interrompu net (Mac éteint en pleine copie).
    find /var/root -maxdepth 1 -type d -name 'preparedisk.*' -mmin +1440 -print0 | xargs -0 rm -rf
}

case "${1:-}" in
    version)
        # Appelé à chaque lancement de l'app : c'est là qu'on rend la place des copies devenues inutiles.
        forget_stale 2>/dev/null
        echo "$HELPER_VERSION" ;;
    selfupdate)
        # Nouvelle version de l'assistant, prise dans une app signée par l'équipe. Jamais une plus ancienne : elle ramènerait ses failles.
        signed_copy "${2:-}"
        new=$(sed -n 's/^HELPER_VERSION=//p' "$dir/Prepare Disk.app/Contents/Resources/helper.sh" | head -1)
        [[ "$new" =~ ^[0-9]+$ ]] && [ "$new" -ge "$HELPER_VERSION" ] || refuse "assistant plus ancien ($new)"
        install -o root -g wheel -m 755 "$dir/Prepare Disk.app/Contents/Resources/helper.sh" "$HELPER" || refuse "copie"
        "$HELPER" version ;;
    update)
        # Remplace l'app par sa nouvelle version, seulement si elle est signée par l'équipe de l'app.
        # On se place dans le dossier de l'app (vrai chemin vérifié), et tout se fait par renommage : un lien ne mène nulle part ailleurs.
        dest="${3:-}"
        [[ "$(basename "$dest")" == "Prepare Disk.app" ]] || refuse "mise à jour"
        cd "$(dirname "$dest")" && [[ "$(pwd -P)" == /Applications || "$(pwd -P)" == /Users/* ]] || refuse "mise à jour"
        signed_copy "${2:-}"
        app="Prepare Disk.app"; old=".Prepare Disk.app.ancienne-$$"
        [ -L "$app" ] && refuse "mise à jour"
        [ -e "$app" ] && { rename_to "$app" "$old" || refuse "mise à jour"; }
        if rename_to "$dir/Prepare Disk.app" "$app"; then rm -rf "$old"; else [ -e "$old" ] && rename_to "$old" "$app"; refuse "copie"; fi ;;
    erase)
        disk="${2:-}"
        [[ "$disk" =~ ^disk[0-9]+$ ]] && external "$disk" || refuse "disque $disk"
        shift 2
        diskutil unmountDisk force "/dev/$disk"
        exec diskutil partitionDisk "/dev/$disk" GPT "$@" ;;
    createinstallmedia)
        volume="${3:-}"
        installer_copy "${2:-}"
        # Vérifié juste avant d'écrire : la copie de l'installateur a pu prendre du temps.
        [[ "$volume" == /Volumes/* ]] && external "$volume" || refuse "volume $volume"
        "$installer/Contents/Resources/createinstallmedia" --volume "$volume" --nointeraction ;;
    rename)
        part="${2:-}"
        [[ "$part" =~ ^disk[0-9]+s[0-9]+$ ]] && external "$part" || refuse "partition $part"
        exec diskutil rename "$part" "${3:-}" ;;
    move)
        src="${2:-}"; dst="${3:-}"
        [[ "$(basename "$src")" == Install\ macOS*.app && "$(basename "$dst")" == Install\ macOS*.app ]] || refuse "déplacement"
        [[ "$src" == /Applications/* || "$src" == /Users/* ]] || refuse "déplacement"
        # Dans le dossier d'arrivée (créé par l'app, vrai chemin vérifié), par renommage : ni un lien du chemin, ni un lien à la
        # place du nom ne peuvent envoyer l'installateur ailleurs.
        cd "$(dirname "$dst")" && [[ "$(pwd -P)" == /Users/* ]] || refuse "déplacement"
        name=$(basename "$dst")
        { [ -e "$name" ] || [ -L "$name" ]; } && refuse "déplacement : $name existe déjà"
        rename_to "$src" "$name" || refuse "déplacement" ;;
    mac)
        # Mac branché en USB-C : le mettre en DFU, le redémarrer, ou le faire apparaître en USB. Le programme de l'app est copié dans un dossier
        # de root, puis sa signature est vérifiée, et c'est cette copie qui est lancée.
        app="${2:-}"; action="${3:-}"; port="${4:-}"; force="${5:-}"
        [[ "$action" =~ ^(etat|dfu|redemarrer|montrer)$ && "$port" =~ ^[0-9]?$ && "$force" =~ ^(force)?$ ]] || refuse "Mac $action"
        private_folder
        cp "$app/Contents/MacOS/PrepareDiskDFU" "$dir/dfu" || refuse "copie"
        codesign --verify --strict -R="$DFU" "$dir/dfu" || refuse "signature"
        "$dir/dfu" "$action" ${port:+"$port"} ${force:+"$force"} ;;
    uninstall)
        # Désinstallation : l'app de /Applications, les autorisations système, la règle sudo et l'assistant lui-même.
        rm -rf "/Applications/Prepare Disk.app"
        tccutil reset All com.bobycharbon.preparedisk >/dev/null 2>&1
        rm -f /etc/sudoers.d/preparedisk
        rm -rf "$CHECKED"
        exec rm -f "$HELPER" ;;
    *)
        refuse "commande ${1:-}" ;;
esac
