#include "USBCPorts.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <string.h>

// Un Mac en DFU s'annonce « DFU Mode » (M1, M2, T2), ou « Debug USB » s'il a une puce récente (MacBook Neo…).
// Juste après une installation, un Mac démarré s'annonce encore : il attend d'être configuré.
enum { APPLE = 0x05ac, USB_DFU = 0x1227, USB_DFU_RECENT = 0x1881, USB_STARTED = 0x1905 };

static CFTypeRef property(io_registry_entry_t entry, const char *key, IOOptionBits options) {
    CFStringRef name = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFTypeRef value = IORegistryEntrySearchCFProperty(entry, kIOServicePlane, name, kCFAllocatorDefault, options);
    CFRelease(name);
    return value;
}

static int get_number(io_registry_entry_t entry, const char *key, IOOptionBits options, int missing) {
    CFTypeRef value = property(entry, key, options);
    int number = missing;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberIntType, &number);
    if (value) CFRelease(value);
    return number;
}

static bool get_string(io_registry_entry_t entry, const char *key, IOOptionBits options, char *out, size_t size) {
    CFTypeRef value = property(entry, key, options);
    bool ok = value && CFGetTypeID(value) == CFStringGetTypeID() && CFStringGetCString(value, out, size, kCFStringEncodingUTF8);
    if (value) CFRelease(value);
    if (!ok) out[0] = 0;
    return ok;
}

/// Vrai si la propriété est « Yes », ou un tableau non vide.
static bool is_set(io_registry_entry_t entry, const char *key, IOOptionBits options) {
    CFTypeRef value = property(entry, key, options);
    bool yes = value && ((CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value))
                         || (CFGetTypeID(value) == CFArrayGetTypeID() && CFArrayGetCount(value) > 0));
    if (value) CFRelease(value);
    return yes;
}

/// Carte d'identité USB-PD de l'appareil branché (premier mot) ; 0 s'il n'en donne pas, comme un Mac éteint.
static uint32_t identity(io_service_t controller) {
    uint32_t header = 0;
    io_iterator_t iterator;
    if (IORegistryEntryCreateIterator(controller, kIOServicePlane, kIORegistryIterateRecursively, &iterator)) return 0;
    for (io_registry_entry_t entry; (entry = IOIteratorNext(iterator)); IOObjectRelease(entry)) {
        char name[16];   // « SOP » : l'appareil ; « SOP' » : le câble
        if (header || !get_string(entry, "ComponentName", 0, name, sizeof name) || strcmp(name, "SOP")) continue;
        CFTypeRef metadata = property(entry, "Metadata", 0);
        CFTypeRef words = metadata && CFGetTypeID(metadata) == CFDictionaryGetTypeID() ? CFDictionaryGetValue(metadata, CFSTR("VDOs")) : NULL;
        CFTypeRef first = words && CFGetTypeID(words) == CFArrayGetTypeID() && CFArrayGetCount(words) ? CFArrayGetValueAtIndex(words, 0) : NULL;
        if (first && CFGetTypeID(first) == CFDataGetTypeID() && CFDataGetLength(first) >= 4) memcpy(&header, CFDataGetBytePtr(first), 4);
        if (metadata) CFRelease(metadata);
    }
    IOObjectRelease(iterator);
    return header;
}

/// macOS a préparé une liaison USB sur ce port : jamais pour un chargeur, toujours pour un Mac, même éteint.
static bool carries_usb(io_service_t controller) {
    CFTypeRef transports = property(controller, "TransportsProvisioned", kIORegistryIterateRecursively);
    bool usb = transports && CFGetTypeID(transports) == CFArrayGetTypeID()
        && CFArrayContainsValue(transports, CFRangeMake(0, CFArrayGetCount(transports)), CFSTR("USB2"));
    if (transports) CFRelease(transports);
    return usb;
}

/// Ce qui est branché, d'après sa carte d'identité. Un chargeur ne compte pas : le port est « libre ».
static Partner partner_on_cable(io_service_t controller) {
    if (!is_set(controller, "ConnectionActive", kIORegistryIterateRecursively)) return PartnerNone;
    uint32_t header = identity(controller);
    if ((header >> 23 & 7) == 3 || (!header && !carries_usb(controller))) return PartnerNone;   // « power brick », ou un chargeur muet
    return header && (header & 0xffff) != APPLE ? PartnerOther : PartnerMaybeMac;
}

/// Appareil Apple qui n'est pas un Mac : iPhone, iPad, écran, clavier…
static bool is_accessory(const char *name) {
    static const char *words[] = {"iPhone", "iPad", "iPod", "Display", "Keyboard", "Trackpad", "Mouse", "Hub", "Adapter", "Watch", "AirPods", "SuperDrive"};
    for (size_t i = 0; i < sizeof words / sizeof *words; i++) if (strcasestr(name, words[i])) return true;
    return false;
}

/// Le service d'Apple qui parle aux Mac en DFU s'est attaché à cet appareil : Apple Configurator le voit. Il arrive qu'une
/// autre app (navigateur, Spotify…) ouvre l'appareil avant lui ; il n'insiste pas, et il faut rebrancher.
static bool has_interface(io_service_t device) {
    bool found = false;
    io_iterator_t children;
    if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &children)) return false;
    for (io_registry_entry_t child; (child = IOIteratorNext(children)); IOObjectRelease(child)) found |= IOObjectConformsTo(child, "IOUSBHostInterface");
    IOObjectRelease(children);
    return found;
}

/// Vrai si l'emplacement USB `device` est derrière `hub` : il commence pareil (0x01110000 est derrière 0x01100000).
static bool is_behind(uint32_t device, uint32_t hub) {
    uint32_t mask = ~0u;
    while (hub && !(hub & ~(mask << 4))) mask <<= 4;
    return hub && device != hub && (device & mask) == hub;
}

/// Range un appareil USB sur son port (aussi s'il est derrière un hub). Un Mac configuré n'apparaît pas en USB : s'il
/// s'annonce autrement qu'en DFU, c'est qu'il est en récupération ou en cours d'installation.
/// `tunnel` : appareils sans port physique. Pendant une installation, un Mac récent passe par un bus virtuel dans
/// « Debug USB », qui reste là jusqu'au débranchement : c'est alors ce qu'il y a derrière qui dit où en est le Mac.
static void add_device(io_service_t device, USBCPort *ports, int count, bool tunnel) {
    io_string_t path;   // le contrôleur USB indique le port physique qu'il dessert
    if (get_string(device, "UsbIOPort", kIORegistryIterateRecursively | kIORegistryIterateParents, path, sizeof path) == tunnel) return;
    int location = get_number(device, "locationID", 0, 0);
    uint64_t session = 0;   // numéro d'inscription dans le registre : il ne fait que monter
    IORegistryEntryGetRegistryEntryID(device, &session);
    for (int i = 0; i < count; i++) {
        USBCPort *port = &ports[i];
        if (tunnel ? !is_behind(location, port->location) : strncmp(path, port->path, strlen(port->path)) != 0) continue;
        // Plus ancien que « Debug USB » : un reste du branchement précédent, que macOS met parfois 30 s à retirer.
        if (tunnel && session < port->session) continue;
        bool apple = get_number(device, "idVendor", 0, 0) == APPLE;
        int product = get_number(device, "idProduct", 0, 0);
        char name[128];
        if (!get_string(device, "USB Product Name", 0, name, sizeof name)) get_string(device, "kUSBProductString", 0, name, sizeof name);
        Partner partner = PartnerOther;
        if (apple && (product == USB_DFU || product == USB_DFU_RECENT)) partner = PartnerDFU;
        else if (apple && product == USB_STARTED) partner = PartnerMaybeMac;
        else if (apple && !is_accessory(name)) partner = PartnerBusy;
        static const int importance[] = {[PartnerNone] = 0, [PartnerMaybeMac] = 1, [PartnerOther] = 2, [PartnerDFU] = 3, [PartnerBusy] = 4};
        if (importance[partner] < importance[port->partner] && !(tunnel && port->partner == PartnerDFU)) return;
        port->partner = partner;
        port->hidden = product == USB_DFU_RECENT && !has_interface(device);
        port->started = product == USB_STARTED;
        if (!tunnel) {
            port->location = location;
            port->session = session;
        }
        strlcpy(port->name, name, sizeof port->name);
        char serial[256];   // un Mac en installation se présente deux fois, et pas toujours avec son numéro
        if (get_string(device, "USB Serial Number", 0, serial, sizeof serial) || get_string(device, "kUSBSerialNumberString", 0, serial, sizeof serial))
            strlcpy(port->serial, serial, sizeof port->serial);
        return;
    }
}

int usbc_ports(USBCPort *ports, int max) {
    int count = 0;
    io_iterator_t iterator;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("AppleHPM"), &iterator)) return 0;
    for (io_service_t service; (service = IOIteratorNext(iterator)); IOObjectRelease(service)) {
        char type[64];
        USBCPort port = {.partner = PartnerNone};
        if (count == max || (get_string(service, "PortTypeDescription", kIORegistryIterateRecursively, type, sizeof type) && strcmp(type, "USB-C"))) continue;
        port.number = get_number(service, "PortNumber", kIORegistryIterateRecursively, get_number(service, "RID", 0, 0) + 1);
        port.partner = partner_on_cable(service);
        port.connection = get_number(service, "ConnectionCount", kIORegistryIterateRecursively, 0);
        port.unauthorized = is_set(service, "TransportsUnauthorized", kIORegistryIterateRecursively);
        if (IORegistryEntryGetPath(service, kIOServicePlane, port.path)) continue;   // sans lui, impossible de savoir ce qui est branché dessus
        int at = count++;
        for (; at > 0 && ports[at - 1].number > port.number; at--) ports[at] = ports[at - 1];
        ports[at] = port;
    }
    IOObjectRelease(iterator);
    for (int tunnel = 0; tunnel < 2; tunnel++) {
        if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("IOUSBHostDevice"), &iterator)) return count;
        for (io_service_t device; (device = IOIteratorNext(iterator)); IOObjectRelease(device)) add_device(device, ports, count, tunnel);
        IOObjectRelease(iterator);
    }
    return count;
}

/// Pose la configuration USB de cet appareil, même si une autre app l'a ouvert.
static bool configure(io_service_t device) {
    IOCFPlugInInterface **plugin = NULL;
    IOUSBDeviceInterface320 **usb = NULL;
    SInt32 score;
    if (IOCreatePlugInInterfaceForService(device, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score) || !plugin) return false;
    (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID320), (LPVOID *)&usb);
    bool done = false;
    if (usb && (!(*usb)->USBDeviceOpen(usb) || !(*usb)->USBDeviceOpenSeize(usb))) {
        done = !(*usb)->SetConfiguration(usb, 1);
        (*usb)->USBDeviceClose(usb);
    }
    if (usb) (*usb)->Release(usb);
    IODestroyPlugInInterface(plugin);
    return done;
}

bool usbc_reveal(const USBCPort *port) {
    bool done = false;
    io_iterator_t iterator;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("IOUSBHostDevice"), &iterator)) return false;
    for (io_service_t device; (device = IOIteratorNext(iterator)); IOObjectRelease(device)) {
        if (get_number(device, "idVendor", 0, 0) == APPLE && get_number(device, "idProduct", 0, 0) == USB_DFU_RECENT
            && get_number(device, "locationID", 0, 0) == port->location && !has_interface(device)) done |= configure(device);
    }
    IOObjectRelease(iterator);
    return done;
}

int usbc_port_of_interface(const char *name) {
    int number = 0;
    io_registry_entry_t entry = IOServiceGetMatchingService(MACH_PORT_NULL, IOBSDNameMatching(MACH_PORT_NULL, 0, name));
    while (entry) {
        io_name_t node = "";   // « usb-drd2 » : le contrôleur de ce port, pour les deux sens de la liaison
        IORegistryEntryGetName(entry, node);
        if (!strncmp(node, "usb-drd", 7)) break;
        io_registry_entry_t parent = 0;
        IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent);
        IOObjectRelease(entry);
        entry = parent;
    }
    io_string_t path;
    if (entry && get_string(entry, "UsbIOPort", kIORegistryIterateRecursively, path, sizeof path)) {
        USBCPort ports[8];
        for (int i = usbc_ports(ports, 8) - 1; i >= 0; i--) if (!strncmp(path, ports[i].path, strlen(ports[i].path))) number = ports[i].number;
    }
    if (entry) IOObjectRelease(entry);
    return number;
}
