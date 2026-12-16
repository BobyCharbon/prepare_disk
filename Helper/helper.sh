#!/bin/bash
# Assistant de Prepare Disk : seules ces opérations sont permises en root, sans mot de passe.
# Installé une fois (mot de passe administrateur), il se met ensuite à jour tout seul depuis l'app signée.
HELPER_VERSION=9
HELPER=/Library/PrivilegedHelperTools/com.bobycharbon.preparedisk.helper
TEAM='identifier "com.bobycharbon.preparedisk" and anchor apple generic and certificate leaf[subject.OU] = "GS2B6GA9JA"'
DFU='identifier "com.bobycharbon.preparedisk.dfu" and anchor apple generic and certificate leaf[subject.OU] = "GS2B6GA9JA"'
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
# Installateur macOS dont createinstallmedia est signé par Apple.
installer() {
    [[ "$(basename "$1")" == Install\ macOS*.app ]] || return 1
    codesign --verify -R="anchor apple" "$1/Contents/Resources/createinstallmedia" 2>/dev/null
}
# Copie l'app dans un dossier de root ($dir), puis vérifie la copie : entre la vérification et son usage, plus personne ne peut la changer.
signed_copy() {
    [[ "$(basename "$1")" == "Prepare Disk.app" ]] || refuse "app $1"
    dir=$(mktemp -d /var/root/preparedisk.XXXXXX) || refuse "copie"
    trap 'rm -rf "$dir"' EXIT
    ditto "$1" "$dir/Prepare Disk.app" || refuse "copie"
    codesign --verify --deep --strict -R="$TEAM" "$dir/Prepare Disk.app" || refuse "signature"
}

case "${1:-}" in
    version)
        echo "$HELPER_VERSION" ;;
    selfupdate)
        # Nouvelle version de l'assistant, prise dans une app signée par l'équipe.
        signed_copy "${2:-}"
        install -o root -g wheel -m 755 "$dir/Prepare Disk.app/Contents/Resources/helper.sh" "$HELPER" || refuse "copie"
        "$HELPER" version ;;
    update)
        # Remplace l'app par sa nouvelle version, seulement si elle est signée par l'équipe de l'app.
        dest="${3:-}"
        [[ "$(basename "$dest")" == "Prepare Disk.app" ]] || refuse "mise à jour"
        [[ "$dest" == /Applications/* || "$dest" == /Users/* ]] || refuse "mise à jour"
        signed_copy "${2:-}"
        rm -rf "$dest.old"
        [ -e "$dest" ] && mv "$dest" "$dest.old"
        if ditto "$dir/Prepare Disk.app" "$dest"; then rm -rf "$dest.old"; else rm -rf "$dest"; mv "$dest.old" "$dest"; refuse "copie"; fi ;;
    erase)
        disk="${2:-}"
        [[ "$disk" =~ ^disk[0-9]+$ ]] && external "$disk" || refuse "disque $disk"
        shift 2
        diskutil unmountDisk force "/dev/$disk"
        exec diskutil partitionDisk "/dev/$disk" GPT "$@" ;;
    createinstallmedia)
        app="${2:-}"; volume="${3:-}"
        installer "$app" || refuse "installateur $app"
        [[ "$volume" == /Volumes/* ]] && external "$volume" || refuse "volume $volume"
        exec "$app/Contents/Resources/createinstallmedia" --volume "$volume" --nointeraction ;;
    rename)
        part="${2:-}"
        [[ "$part" =~ ^disk[0-9]+s[0-9]+$ ]] && external "$part" || refuse "partition $part"
        exec diskutil rename "$part" "${3:-}" ;;
    move)
        src="${2:-}"; dst="${3:-}"
        [[ "$(basename "$src")" == Install\ macOS*.app && "$(basename "$dst")" == Install\ macOS*.app ]] || refuse "déplacement"
        [[ "$src" == /Applications/* || "$src" == /Users/* ]] && [[ "$dst" == /Users/* ]] || refuse "déplacement"
        mkdir -p "$(dirname "$dst")"
        exec mv -n "$src" "$dst" ;;
    mac)
        # Mac branché en USB-C : le mettre en DFU, le redémarrer, ou le faire apparaître en USB. Le programme de l'app est copié dans un dossier
        # de root, puis sa signature est vérifiée, et c'est cette copie qui est lancée.
        app="${2:-}"; action="${3:-}"; port="${4:-}"; force="${5:-}"
        [[ "$action" =~ ^(etat|dfu|redemarrer|montrer)$ && "$port" =~ ^[0-9]?$ && "$force" =~ ^(force)?$ ]] || refuse "Mac $action"
        dir=$(mktemp -d /var/root/preparedisk.XXXXXX) || refuse "copie"
        trap 'rm -rf "$dir"' EXIT
        cp "$app/Contents/MacOS/PrepareDiskDFU" "$dir/dfu" || refuse "copie"
        codesign --verify --strict -R="$DFU" "$dir/dfu" || refuse "signature"
        "$dir/dfu" "$action" ${port:+"$port"} ${force:+"$force"} ;;
    uninstall)
        # Désinstallation : l'app de /Applications, les autorisations système, la règle sudo et l'assistant lui-même.
        rm -rf "/Applications/Prepare Disk.app"
        tccutil reset All com.bobycharbon.preparedisk >/dev/null 2>&1
        rm -f /etc/sudoers.d/preparedisk
        exec rm -f "$HELPER" ;;
    *)
        refuse "commande ${1:-}" ;;
esac
