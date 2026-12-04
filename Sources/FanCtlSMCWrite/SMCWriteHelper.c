#include "FanCtlSMCWrite.h"
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <IOKit/IOKitLib.h>
#include <dispatch/dispatch.h>
#include <libproc.h>
#include <os/log.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <xpc/xpc.h>

#define SERVICE "in.anseoj.MFC.Helper"
#define APP_ID "in.anseoj.MFC"
#define TEAM_ID "93BTXAM95W"
#define CLIENT_REQUIREMENT "anchor apple generic and identifier \"" APP_ID "\" and certificate leaf[subject.OU] = \"" TEAM_ID "\""
#ifndef FCTL_HELPER_VERSION
#define FCTL_HELPER_VERSION "0"
#endif

__attribute__((used, section("__TEXT,__info_plist")))
static const char helper_info[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>"
    "<key>CFBundleIdentifier</key><string>" SERVICE "</string>"
    "<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>"
    "<key>CFBundleName</key><string>MFC Helper</string>"
    "<key>CFBundleVersion</key><string>" FCTL_HELPER_VERSION "</string>"
    "<key>SMAuthorizedClients</key><array><string>" CLIENT_REQUIREMENT "</string></array>"
    "</dict></plist>";
__attribute__((used, section("__TEXT,__launchd_plist")))
static const char helper_launchd[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>"
    "<key>Label</key><string>" SERVICE "</string>"
    "<key>MachServices</key><dict><key>" SERVICE "</key><true/></dict>"
    "<key>RunAtLoad</key><true/></dict></plist>";

typedef struct {
    uint32_t key;
    struct { uint8_t major, minor, build, reserved; uint16_t release; } version;
    struct { uint16_t version, length; uint32_t cpu, gpu, memory; } limits;
    struct { uint32_t size, type; uint8_t attributes; } info;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t bytes[32];
} smc_data;
_Static_assert(sizeof(smc_data) == 80, "AppleSMC request ABI");
_Static_assert(offsetof(smc_data, result) == 40, "AppleSMC result ABI");
_Static_assert(offsetof(smc_data, bytes) == 48, "AppleSMC payload ABI");
static io_connect_t smc;
static xpc_connection_t owner;
static pid_t owner_pid;
static uint64_t owner_start;
static os_log_t logger;
typedef struct key_metadata {
    uint32_t key, size;
    struct key_metadata *next;
} key_metadata;
static key_metadata *metadata;

bool fctl_same_session_owner(uintptr_t owned, int32_t owned_pid, uint64_t owned_start,
    uintptr_t connection, int32_t pid, uint64_t start) {
    if (!owned) return false;
    if (owned == connection) return true;
    return pid > 0 && pid == owned_pid && start != 0 && start == owned_start;
}
static int nibble(char value) {
    if (value >= '0' && value <= '9') return value - '0';
    if (value >= 'a' && value <= 'f') return value - 'a' + 10;
    if (value >= 'A' && value <= 'F') return value - 'A' + 10;
    return -1;
}
bool fctl_decode_hex(const char *text, uint8_t *bytes, uint32_t *size) {
    if (!text || !bytes || !size) return false;
    size_t length = strnlen(text, 65);
    if (length == 0 || length > 64 || length % 2) return false;
    for (size_t i = 0; i < length; i += 2) {
        int high = nibble(text[i]), low = nibble(text[i + 1]);
        if (high < 0 || low < 0) return false;
        bytes[i / 2] = (uint8_t)((high << 4) | low);
    }
    *size = (uint32_t)(length / 2);
    return true;
}
int32_t fctl_mfc_write_status(int32_t kernel, uint8_t firmware) {
    (void)firmware;
    return kernel;
}
static uint64_t start_time(pid_t pid) {
    struct proc_bsdinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return 0;
    return (info.pbi_start_tvsec << 20) | info.pbi_start_tvusec;
}
static bool is_owner(xpc_connection_t connection) {
    pid_t pid = xpc_connection_get_pid(connection);
    return fctl_same_session_owner((uintptr_t)owner, owner_pid, owner_start,
        (uintptr_t)connection, pid, start_time(pid));
}
static void reset_session(const char *reason) {
    os_log_info(logger, "SMC session closed: %{public}s", reason);
    if (smc) IOServiceClose(smc);
    smc = 0;
    if (owner) xpc_release(owner);
    owner = NULL;
    owner_pid = 0;
    owner_start = 0;
}
static void reply(xpc_object_t request, int64_t type, const char *message) {
    xpc_object_t response = xpc_dictionary_create_reply(request);
    if (!response) return;
    xpc_dictionary_set_string(response, "command", "reply");
    xpc_dictionary_set_int64(response, "type", type);
    xpc_dictionary_set_string(response, "msg", message);
    xpc_connection_send_message(xpc_dictionary_get_remote_connection(request), response);
    xpc_release(response);
}
static kern_return_t smc_open(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return kIOReturnNotFound;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, &smc);
    IOObjectRelease(service);
    return status;
}
static kern_return_t smc_call(smc_data *input, smc_data *output) {
    size_t size = sizeof(*output);
    return IOConnectCallStructMethod(smc, 2, input, sizeof(*input), output, &size);
}
static kern_return_t smc_write(const char *key, const uint8_t *bytes, uint32_t size) {
    smc_data input = {0}, output = {0};
    for (int i = 0; i < 4; i++) input.key = (input.key << 8) | (uint8_t)key[i];
    key_metadata *entry = metadata;
    while (entry && entry->key != input.key) entry = entry->next;
    kern_return_t status;
    uint32_t expected;
    if (entry) expected = entry->size;
    else {
        input.command = 9;
        status = smc_call(&input, &output);
        if (status != kIOReturnSuccess) return status;
        expected = output.info.size;
        if (expected > 0 && expected <= 32) {
            entry = calloc(1, sizeof(*entry));
            if (entry) { entry->key = input.key; entry->size = expected; entry->next = metadata; metadata = entry; }
        }
    }
    if (expected == 0 || expected > 32 || expected != size) return kIOReturnError;
    input.info.size = expected;
    input.command = 5;
    status = smc_call(&input, &output);
    if (status != kIOReturnSuccess) return status;
    memset(&output, 0, sizeof(output));
    input.command = 6;
    memcpy(input.bytes, bytes, size);
    status = smc_call(&input, &output);
    os_log_debug(logger, "SMC write key=%{public}s size=%u kernel=%d firmware=0x%x",
        key, size, status, output.result);
    return fctl_mfc_write_status(status, output.result);
}
static void process_command(xpc_connection_t connection, xpc_object_t request) {
    const char *command = xpc_dictionary_get_string(request, "command");
    if (!command) { reply(request, 1, "No command specified"); return; }
    if (strcmp(command, "open") == 0) {
        if (smc && is_owner(connection)) { reply(request, 0, "Already open for owner"); return; }
        if (smc) {
            uint64_t alive = start_time(owner_pid);
            if (alive && alive == owner_start) { reply(request, 1, "SMC session is owned by a live process"); return; }
            reset_session("previous owner is gone");
        }
        kern_return_t status = smc_open();
        if (status != kIOReturnSuccess) { reply(request, 1, mach_error_string(status)); return; }
        owner = xpc_retain(connection);
        owner_pid = xpc_connection_get_pid(connection);
        owner_start = start_time(owner_pid);
        os_log_info(logger, "SMC session opened pid=%d start=%llu", owner_pid, owner_start);
        reply(request, 0, "SMC opened");
    } else if (strcmp(command, "close") == 0) {
        if (!smc || !is_owner(connection)) { reply(request, 1, "Not the SMC session owner"); return; }
        reset_session("explicit close");
        reply(request, 0, "SMC closed");
    } else if (strcmp(command, "write") == 0) {
        if (!smc || !is_owner(connection)) { reply(request, 1, "Not the SMC session owner"); return; }
        const char *key = xpc_dictionary_get_string(request, "key");
        const char *value = xpc_dictionary_get_string(request, "value");
        uint8_t bytes[32] = {0};
        uint32_t size = 0;
        if (!key || strnlen(key, 5) != 4 || !fctl_decode_hex(value, bytes, &size)) {
            reply(request, 1, "Invalid SMC key or hexadecimal payload"); return;
        }
        kern_return_t status = smc_write(key, bytes, size);
        reply(request, status == kIOReturnSuccess ? 0 : 1,
            status == kIOReturnSuccess ? "SMC write succeeded" : mach_error_string(status));
    } else reply(request, 1, "Unknown command");
}
void fctl_run_smc_write_helper(void) {
    logger = os_log_create(SERVICE, "smcwrite");
    dispatch_queue_t queue = dispatch_queue_create(SERVICE ".session", DISPATCH_QUEUE_SERIAL);
    xpc_connection_t listener = xpc_connection_create_mach_service(SERVICE, queue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
    if (!listener) exit(EXIT_FAILURE);
    int error = xpc_connection_set_peer_code_signing_requirement(listener, CLIENT_REQUIREMENT);
    if (error != 0) {
        os_log_fault(logger, "Cannot enforce client signature requirement: %d", error);
        exit(EXIT_FAILURE);
    }
    xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
        if (xpc_get_type(event) != XPC_TYPE_CONNECTION) return;
        xpc_connection_t peer = (xpc_connection_t)event;
        xpc_connection_set_event_handler(peer, ^(xpc_object_t request) {
            if (xpc_get_type(request) == XPC_TYPE_DICTIONARY) process_command(peer, request);
            else if ((request == XPC_ERROR_CONNECTION_INVALID || request == XPC_ERROR_TERMINATION_IMMINENT)
                && owner == peer) reset_session("peer disconnected");
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
    dispatch_main();
}
