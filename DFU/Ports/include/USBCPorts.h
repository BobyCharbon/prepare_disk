#ifndef USBCPorts_h
#define USBCPorts_h

#include <IOKit/IOKitLib.h>
#include <stdbool.h>

/// Ce qui est branché sur un port USB-C de ce Mac.
typedef enum {
    PartnerNone,       // rien, ou un simple chargeur
    PartnerMaybeMac,   // sans doute un Mac, même éteint
    PartnerDFU,        // un Mac en DFU
    PartnerBusy,       // un Mac en récupération ou en cours d'installation : à ne pas interrompre
    PartnerOther,      // un disque, un iPad, un hub…
} Partner;

typedef struct {
    int number;            // 1, 2, 3… comme macOS les compte (« Port-USB-C@1 »)
    Partner partner;
    bool hidden;           // en DFU, mais pas (encore) visible dans Apple Configurator
    bool unauthorized;     // macOS attend l'accord de l'utilisateur (« Autoriser l'accessoire à se connecter ? »)
    char name[128];        // nom USB de l'appareil
    char serial[256];      // numéro de série d'un Mac démarré ou en installation ; en DFU (M1, M2, T2) : puce (CPID), carte (BDID) et numéro unique (ECID)
    int location;          // emplacement USB, le même que dans Apple Configurator (cfgutil)
    uint64_t session;      // change chaque fois que l'appareil USB disparaît et revient
    int connection;        // nombre de branchements depuis le démarrage : change dès que le câble est débranché
    bool started;          // Mac démarré, vu derrière « Debug USB » : il attend d'être configuré
    io_string_t path;      // contrôleur du port, dans le registre d'entrées-sorties
} USBCPort;

/// Les ports USB-C de ce Mac, triés. Lit seulement le registre : aucun droit particulier, rien n'est envoyé.
int usbc_ports(USBCPort *ports, int max);

/// Port USB-C derrière une interface réseau privée de ce Mac (« anpi2 ») : macOS s'en sert pour parler à un Mac démarré. 0 si inconnu.
int usbc_port_of_interface(const char *name);

/// Rend visible dans Apple Configurator un Mac en DFU qui ne l'est pas (`hidden`) : pose la configuration USB que le
/// service d'Apple n'a pas pu poser. Aucun droit particulier, et rien n'est coupé.
bool usbc_reveal(const USBCPort *port);

#endif
