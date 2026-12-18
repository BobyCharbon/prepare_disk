// Met un Mac branché en USB-C en mode DFU, ou le redémarre. Lancé en root par l'assistant (helper.sh).
//   PrepareDiskDFU etat | dfu <port> [force] | redemarrer <port> [force] | montrer <port> [force]
// Ne touche qu'au port demandé. « force » : même si le Mac est en récupération, en cours d'installation, ou a l'air d'être déjà
// en DFU (un Mac récent qui vient d'être installé garde « Debug USB » une fois démarré).
// Chaque ligne écrite est un objet JSON, lu par l'app (Sources/Core/MacDFU.swift).
//
// Les Mac Apple Silicon (et T2) acceptent, sur leur port DFU, des messages USB-PD d'Apple qui les redémarrent,
// normalement ou en DFU, même figés ou éteints. Messages documentés par le projet Asahi Linux (docs/hw/soc/usb-pd).
// Interface AppleHPMLib et déverrouillage du contrôleur d'après macvdmtool, © 2019 osy86, © 2021 The Asahi Linux
// Contributors, licence Apache 2.0 (voir LICENSE-macvdmtool).

#include "USBCPorts.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CC4(a, b, c, d) ((uint32_t)(a) << 24 | (uint32_t)(b) << 16 | (uint32_t)(c) << 8 | (uint32_t)(d))

typedef struct {
    IUNKNOWN_C_GUTS;
    uint16_t version, revision;
    IOReturn (*Read)(void *self, uint64_t chip, uint8_t reg, void *buffer, uint64_t max, uint32_t flags, uint64_t *length);
    IOReturn (*Write)(void *self, uint64_t chip, uint8_t reg, const void *buffer, uint64_t length, uint32_t flags);
    IOReturn (*Command)(void *self, uint64_t chip, uint32_t command, uint32_t flags);
} HPM;

/// Données, commande et réponse d'un seul bloc, sous le verrou de macOS. En deux temps, macOS peut glisser sa propre
/// commande au milieu, et le contrôleur se fige. Absente des anciens macOS : cherchée par son nom, qui décrit ses paramètres.
typedef IOReturn (*AtomicCommand)(void *self, uint8_t mailbox, const uint32_t *command, const void *data, const uint32_t *extra,
                                  void *result, uint32_t *extra_result, uint16_t length, uint16_t result_length, uint64_t seconds, uint64_t chip, uint32_t flags);
static AtomicCommand atomic_command;
#define HPM_LIBRARY "/System/Library/Extensions/AppleHPM.kext/Contents/PlugIns/AppleHPMLib.plugin/Contents/MacOS/AppleHPMLib"
#define ATOMIC_COMMAND "_ZN15AppleHPMLibPriv17IECSAtomicCommandEPvhyyyyyttyyj"

// Registres du contrôleur USB-C (TI TPS6598x et variantes d'Apple).
enum { REG_MODE = 0x03, REG_DATA = 0x09, REG_STATUS = 0x1a, REG_POWER = 0x3f, REG_MESSAGE = 0x4d };
// Messages d'Apple : liste des actions acceptées par le port, exécuter une action.
enum { MESSAGE_LIST = 0x5ac8010, MESSAGE_DO = 0x5ac8012 };
enum { ACTION_RECONNECT = 0x0103, ACTION_REBOOT = 0x0105, ACTION_DFU = 0x0106 };
// « Debug USB » sur les fils D+/D-, à la place de ce qui y serait, et gardé si le Mac redémarre.
enum { ACTION_DEBUG_USB = 0x01820000 | 0x4606 };
enum { MAX_HIDDEN = 8 };   // rebranchements d'un Mac en DFU que Configurator ne voit pas

typedef struct {
    USBCPort info;
    HPM **hpm;
    uint64_t before;   // appareil USB présent avant l'ordre DFU : celui d'après doit être un autre
} Port;

// MARK: Ce que l'app lit

static void print_text(const char *key, const char *text) {
    printf(",\"%s\":\"", key);
    for (; *text; text++) if ((unsigned char)*text >= 0x20) printf(*text == '"' || *text == '\\' ? "\\%c" : "%c", *text);
    printf("\"");
}

static void step(const char *name, int attempt, const Port *port) {
    printf("{\"etape\":\"%s\",\"essai\":%d,\"port\":%d}\n", name, attempt, port->info.number);
}

static int finish(const char *result, const Port *port) {
    printf("{\"resultat\":\"%s\"", result);
    if (port) {
        printf(",\"port\":%d", port->info.number);
        print_text("nom", port->info.name);
        print_text("serie", port->info.serial);
    }
    printf("}\n");
    return strcmp(result, "ok") ? 1 : 0;
}

// MARK: Contrôleur USB-C de ce Mac

static bool open_port(Port *port) {
    CFUUIDRef type = CFUUIDGetConstantUUIDWithBytes(NULL, 0x12, 0xA1, 0xDC, 0xCF, 0xCF, 0x7A, 0x47, 0x75, 0xBE, 0xE5, 0x9C, 0x43, 0x19, 0xF4, 0xCD, 0x2B);
    CFUUIDRef interface = CFUUIDGetConstantUUIDWithBytes(NULL, 0xC1, 0x3A, 0xCD, 0xD9, 0x20, 0x9E, 0x4B, 0x01, 0xB7, 0xBE, 0xE0, 0x5C, 0xD8, 0x83, 0xC7, 0xB1);
    io_service_t service = IORegistryEntryFromPath(MACH_PORT_NULL, port->info.path);
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score;
    bool ok = service && !IOCreatePlugInInterfaceForService(service, type, kIOCFPlugInInterfaceID, &plugin, &score) && plugin
        && !(*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(interface), (LPVOID *)&port->hpm) && port->hpm;
    if (service) IOObjectRelease(service);
    void *library = ok && !atomic_command ? dlopen(HPM_LIBRARY, RTLD_NOW | RTLD_NOLOAD) : NULL;
    if (library) atomic_command = (AtomicCommand)dlsym(library, ATOMIC_COMMAND);
    return ok;
}

static bool read_register(Port *port, uint8_t reg, uint8_t *data) {
    uint64_t length = 0;
    memset(data, 0, 64);
    return (*port->hpm)->Read(port->hpm, 0, reg, data, 64, 0, &length) == kIOReturnSuccess;
}

static bool is_connected(Port *port) {
    uint8_t data[64];
    return read_register(port, REG_POWER, data) && (data[0] & 1);
}

static bool wait_connected(Port *port, int tenths) {
    for (int i = 0; i < tenths && !is_connected(port); i++) usleep(100000);
    return is_connected(port);
}

static bool wait_disconnected(Port *port) {
    for (int i = 0; i < 30 && is_connected(port); i++) usleep(50000);
    return !is_connected(port);
}

static IOReturn send_command(Port *port, uint32_t name, const void *args, size_t length, uint8_t *result) {
    if (atomic_command) return atomic_command(port->hpm, 1, &name, length ? args : NULL, NULL, result, NULL, length, 1, 2, 0, 0);
    IOReturn error = length ? (*port->hpm)->Write(port->hpm, 0, REG_DATA, args, length, 0) : kIOReturnSuccess;
    if (!error) error = (*port->hpm)->Command(port->hpm, 0, name, 0);
    return !error && !read_register(port, REG_DATA, result) ? kIOReturnError : error;
}

/// Réinitialise le contrôleur de ce port, sans toucher aux autres. Vu de l'autre Mac, le câble est débranché puis rebranché.
static bool reset(Port *port) {
    uint8_t result[64] = {0};
    bool done = !send_command(port, CC4('G', 'a', 'i', 'd'), NULL, 0, result);
    wait_disconnected(port);
    wait_connected(port, 50);
    return done;
}

/// 0 : accepté ; sinon le code du contrôleur, ou -1 s'il ne répond pas. Il est alors figé : on le réinitialise.
static int command(Port *port, uint32_t name, const void *args, size_t length) {
    uint8_t result[64] = {0};
    IOReturn error = send_command(port, name, args, length, result);
    if (!error) return result[0] & 0xf;
    printf("{\"etape\":\"controleur\",\"port\":%d,\"commande\":\"%c%c%c%c\",\"erreur\":\"%x\",\"debloque\":%s}\n",
           port->info.number, name >> 24, name >> 16, name >> 8, name, error, reset(port) ? "true" : "false");
    return -1;
}

/// Ce Mac commande la connexion (il fournit le courant) : le DFU n'est fiable que dans ce sens.
static bool is_source(Port *port) {
    uint8_t data[64];
    return read_register(port, REG_POWER, data) && !(data[0] & 2);
}

static bool in_debug_mode(Port *port) {
    uint8_t data[64];
    return read_register(port, REG_MODE, data) && !memcmp(data, "DBMa", 4);
}

/// Autorise le contrôleur de ce Mac à envoyer les messages d'Apple.
static bool enter_debug_mode(Port *port) {
    if (in_debug_mode(port)) return true;
    io_name_t model = "";   // la clé est le nom de modèle de ce Mac (« J314… »)
    io_service_t platform = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOPlatformExpertDevice"));
    if (platform) { IORegistryEntryGetName(platform, model); IOObjectRelease(platform); }
    uint32_t key = CC4(model[0], model[1], model[2], model[3]);
    uint8_t on = 1;
    for (int attempt = 0; attempt < 2; attempt++) {
        if (!command(port, CC4('L', 'O', 'C', 'K'), &key, sizeof key) && !command(port, CC4('D', 'B', 'M', 'a'), &on, 1) && in_debug_mode(port)) return true;
        reset(port);
    }
    return false;
}

static void leave_debug_mode(Port *port) {
    uint8_t off = 0;
    if (in_debug_mode(port)) command(port, CC4('D', 'B', 'M', 'a'), &off, 1);
}

// MARK: Messages à l'autre Mac

/// Envoie un message et attend sa réponse. Renvoie le nombre de mots reçus, 0 sans réponse.
static int send_message(Port *port, const uint32_t *words, int count, uint32_t *reply) {
    uint8_t before[64], data[64], args[1 + 7 * 4];
    args[0] = (uint8_t)(3 << 4 | count);   // 3 : destinataire « débogage »
    memcpy(args + 1, words, count * 4);
    if (!read_register(port, REG_MESSAGE, before) || command(port, CC4('V', 'D', 'M', 's'), args, 1 + count * 4)) return 0;
    // Les contrôleurs récents mettent un moment à donner la réponse : la lire trop tôt la ferait croire absente.
    for (int i = 0; i < 400; i++, usleep(1000)) {
        if (!read_register(port, REG_MESSAGE, data) || data[0] == before[0]) continue;
        memcpy(reply, data + 1, 7 * 4);
        return reply[0] == (words[0] | 0x40) ? data[0] & 7 : 0;
    }
    return 0;
}

typedef struct { int count; uint16_t list[14]; } Actions;

/// Demande ce que le port de l'autre Mac accepte. Seul un Mac répond ; seul son port DFU propose le DFU.
static Actions ask_actions(Port *port) {
    Actions actions = {0};
    uint32_t request = MESSAGE_LIST, reply[7];
    for (int attempt = 0; attempt < 3 && !actions.count; attempt++) {
        if (attempt) usleep(150000);
        int words = send_message(port, &request, 1, reply);
        for (int i = 1; i < words; i++) {
            if (reply[i] >> 16) actions.list[actions.count++] = reply[i] >> 16;
            if (reply[i] & 0xffff) actions.list[actions.count++] = reply[i] & 0xffff;
        }
    }
    return actions;
}

static void print_actions(const Actions *actions) {
    printf(",\"actions\":\"");
    for (int i = 0; i < actions->count; i++) printf("%s%04x", i ? " " : "", actions->list[i]);
    printf("\"");
}

static bool has_action(const Actions *actions, uint16_t action) {
    for (int i = 0; i < actions->count; i++) if (actions->list[i] == action) return true;
    return false;
}

/// Exécute une action sur l'autre Mac ; vrai s'il répond.
static bool perform(Port *port, uint32_t action, uint32_t argument) {
    uint32_t message[] = {MESSAGE_DO, action, argument}, reply[7];
    return send_message(port, message, argument ? 3 : 2, reply) > 0;
}

/// Si l'autre Mac fournit le courant (il est branché sur secteur), les rôles sont inversés : on les échange. S'il
/// refuse, un débranchement simulé les redistribue.
static void become_source(Port *port) {
    for (int attempt = 0; attempt < 4 && !is_source(port); attempt++) {
        command(port, CC4('S', 'W', 'S', 'r'), NULL, 0);
        command(port, CC4('S', 'W', 'D', 'F'), NULL, 0);
        for (int i = 0; i < 10 && !is_source(port); i++) usleep(100000);
        if (is_source(port)) return;
        uint8_t seconds = 1;
        command(port, CC4('D', 'I', 'S', 'C'), &seconds, 1);
        sleep(1);
        wait_connected(port, 40);
        usleep(500000);
    }
}

/// Relit ce qui est branché sur ce port.
static Partner look(Port *port) {
    USBCPort ports[8];
    for (int i = usbc_ports(ports, 8) - 1; i >= 0; i--) if (ports[i].number == port->info.number) port->info = ports[i];
    return port->info.partner;
}

/// Vrai dès que le Mac est en DFU et visible dans Apple Configurator.
static bool wait_for_dfu(Port *port, int seconds) {
    bool asked = false;
    for (int i = 0, hidden = 0; i < seconds * 10 && hidden < 14; i++, usleep(100000)) {
        if (look(port) == PartnerDFU && !port->info.hidden && port->info.session != port->before) return true;
        // Une autre app a pris l'appareil avant le service d'Apple : on le rend visible. Sans effet après 1,5 s : il faut rebrancher.
        if (port->info.partner == PartnerDFU && ++hidden % 5 == 0) printf("{\"etape\":\"invisible\",\"port\":%d,\"corrige\":%s}\n", port->info.number, usbc_reveal(&port->info) ? "true" : "false");
        // Le Mac est là, mais macOS attend que l'utilisateur clique « Autoriser » : on lui laisse une minute.
        if (port->info.unauthorized && !asked) { asked = true; seconds = i / 10 + 60; step("autorisation", 0, port); }
    }
    return false;
}

/// Débranche et rebranche par logiciel : macOS ne cherche un nouvel appareil USB qu'après une nouvelle connexion. C'est
/// l'autre Mac qui coupe ; à défaut, et une fois sur deux, on réinitialise le contrôleur de ce port.
static void reconnect(Port *port, int attempt) {
    bool cut = false;
    if (attempt % 2 && enter_debug_mode(port)) {
        perform(port, ACTION_RECONNECT, 0x80000000);
        cut = wait_disconnected(port);
    }
    if (!cut) reset(port);
    wait_connected(port, 50);
    leave_debug_mode(port);
    printf("{\"etape\":\"rebranchement\",\"essai\":%d,\"port\":%d,\"coupe\":%s}\n", attempt, port->info.number, cut ? "true" : "false");
}

/// Attend le Mac en DFU, en le rebranchant par logiciel s'il n'apparaît pas, ou s'il est invisible dans Configurator.
static bool appear(Port *port) {
    for (int attempt = 1, hidden = 0;; attempt++) {
        if (wait_for_dfu(port, 3)) return true;   // mesuré : 1 s quand tout va bien
        bool dfu = port->info.partner == PartnerDFU;
        hidden += dfu;
        if (dfu ? hidden > MAX_HIDDEN : attempt - hidden > 2) return false;
        reconnect(port, attempt);
    }
}

// MARK: Commandes

/// Prépare la connexion et vérifie que l'autre Mac accepte l'action. Renvoie un problème, ou NULL si tout est prêt.
static const char *prepare(Port *port, uint16_t action) {
    if (!enter_debug_mode(port)) return "controleur";
    Actions actions = ask_actions(port);
    printf("{\"etape\":\"reponse\",\"source\":%s", is_source(port) ? "true" : "false");
    print_actions(&actions);
    print_text("nom", port->info.name);
    printf("}\n");
    if (!actions.count && !is_source(port)) return "sans-reponse";   // un chargeur
    if (actions.count && !has_action(&actions, action)) return "mauvais-port";
    if (!is_source(port)) {
        become_source(port);
        if (!enter_debug_mode(port)) return "controleur";   // un débranchement simulé en fait sortir
    }
    return NULL;   // sans réponse, on tente quand même et on juge au résultat : certains contrôleurs ne la donnent pas
}

static int enter_dfu(Port *port) {
    const char *problem = NULL;
    bool answered = false;
    for (int attempt = 1; attempt <= 3; attempt++) {
        step("contact", attempt, port);
        if ((problem = prepare(port, ACTION_DFU))) {
            leave_debug_mode(port);
            if (!strcmp(problem, "mauvais-port")) break;
            sleep(1);
            continue;
        }
        step("envoi", attempt, port);
        port->before = port->info.session;
        int sent = 0;
        while (sent < 3 && !perform(port, ACTION_DFU, 0x80010000)) sent++;   // sans accusé de réception, l'ordre s'est perdu
        answered |= sent < 3;
        leave_debug_mode(port);
        printf("{\"etape\":\"attente\",\"essai\":%d,\"port\":%d,\"perdus\":%d}\n", attempt, port->info.number, sent);
        if (appear(port)) return finish("ok", port);
        if (port->info.partner == PartnerDFU) return finish("invisible", port);
        problem = port->info.unauthorized ? "autorisation" : answered ? "pas-de-dfu" : "sans-reponse";
        if (attempt < 3 && enter_debug_mode(port)) {   // on recommence avec un Mac fraîchement redémarré
            perform(port, ACTION_REBOOT, 0x80000000);
            leave_debug_mode(port);
            sleep(3);
        }
    }
    return finish(problem, port);
}

/// Remet un Mac en marche normale, même s'il était en DFU.
static int restart(Port *port) {
    const char *problem = NULL;
    for (int attempt = 1; attempt <= 3; attempt++) {
        step("contact", attempt, port);
        if (!(problem = prepare(port, ACTION_REBOOT))) {
            step("envoi", attempt, port);
            bool done = perform(port, ACTION_REBOOT, 0x80000000);
            leave_debug_mode(port);
            if (done) return finish("ok", port);
            problem = "sans-reponse";
        }
        leave_debug_mode(port);
        if (!strcmp(problem, "mauvais-port")) break;
        sleep(1);
    }
    return finish(problem, port);
}

/// Demande à un Mac démarré de se présenter en USB, sans le redémarrer. À la fin d'une installation, il arrive qu'il ne
/// réapparaisse pas : Configurator l'attendrait sans fin.
static int show(Port *port) {
    for (int attempt = 1; attempt <= 2; attempt++) {   // mesuré : toujours réussi au premier ou au deuxième essai
        reset(port);   // macOS ne cherche un appareil USB qu'après une nouvelle connexion
        sleep(1);
        bool done = enter_debug_mode(port) && perform(port, ACTION_DEBUG_USB, 0);
        leave_debug_mode(port);
        printf("{\"etape\":\"montrer\",\"essai\":%d,\"port\":%d,\"accepte\":%s}\n", attempt, port->info.number, done ? "true" : "false");
        for (int i = 0; i < 40; i++, usleep(100000)) if (look(port) != PartnerMaybeMac || port->info.location) return finish("ok", port);
    }
    return finish("sans-reponse", port);
}

/// État détaillé de chaque port, pour comprendre un problème.
static int show_state(Port *ports, int count) {
    static const char *partners[] = {"rien", "peut-etre-un-mac", "dfu", "occupe", "autre"};
    for (int i = 0; i < count; i++) {
        Port *port = &ports[i];
        uint8_t mode[64], status[64], power[64];
        read_register(port, REG_MODE, mode); read_register(port, REG_STATUS, status); read_register(port, REG_POWER, power);
        printf("{\"port\":%d,\"branche\":\"%s\",\"mode\":\"%.4s\",\"statut\":\"%02x%02x%02x%02x%02x\",\"alimentation\":\"%02x%02x\",\"source\":%s,\"autorisation\":%s",
               port->info.number, partners[port->info.partner], mode, status[0], status[1], status[2], status[3], status[4], power[0], power[1],
               is_source(port) ? "true" : "false", port->info.unauthorized ? "true" : "false");
        print_text("nom", port->info.name);
        print_text("serie", port->info.serial);
        if (port->info.partner == PartnerMaybeMac && enter_debug_mode(port)) {
            Actions actions = ask_actions(port);
            print_actions(&actions);
            leave_debug_mode(port);
        }
        printf("}\n");
    }
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    const char *name = argc > 1 ? argv[1] : "";
    int wanted = argc > 2 ? atoi(argv[2]) : 0;
    bool force = argc > 3 && !strcmp(argv[3], "force"), state = !strcmp(name, "etat"), dfu = !strcmp(name, "dfu");
    bool visible = !strcmp(name, "montrer");
    if (!state && ((!dfu && !visible && strcmp(name, "redemarrer")) || !wanted)) return finish("commande", NULL);

    USBCPort infos[8];
    Port ports[8];
    int count = 0;
    for (int i = 0, found = usbc_ports(infos, 8); i < found; i++) {
        if (wanted && infos[i].number != wanted) continue;
        ports[count] = (Port){.info = infos[i]};
        if (open_port(&ports[count])) count++;
    }
    if (!count) return finish("incompatible", NULL);   // Mac Intel
    if (state) return show_state(ports, count);

    // Une seule demande à la fois par port (double clic, app et icône ensemble). Libéré d'office à la fin du programme.
    char path[80];
    snprintf(path, sizeof path, "/var/run/com.bobycharbon.preparedisk.dfu.%d.lock", wanted);
    if (open(path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0600) < 0) return finish("occupe", ports);
    // « force » : même déjà visible. Un Mac démarré pendant que ce Mac-ci était verrouillé reste sans liaison avec lui jusqu'à une nouvelle connexion.
    if (visible) return ports[0].info.partner == PartnerMaybeMac && (force || !ports[0].info.location) ? show(ports) : finish("ok", ports);
    switch (ports[0].info.partner) {
        case PartnerNone: return finish("rien", ports);
        case PartnerOther: return finish("pas-un-mac", ports);   // un disque, un iPad ou un hub n'est jamais touché
        case PartnerBusy: if (!force) return finish("installation", ports); break;
        case PartnerDFU: if (dfu && !force) return finish(appear(ports) ? "ok" : "invisible", ports); break;   // déjà en DFU : surtout ne pas recommencer
        case PartnerMaybeMac: break;
    }
    return dfu ? enter_dfu(ports) : restart(ports);
}
