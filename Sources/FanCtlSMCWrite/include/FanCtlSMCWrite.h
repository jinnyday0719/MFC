#pragma once
#include <stdbool.h>
#include <stdint.h>
bool fctl_same_session_owner(uintptr_t owner_connection, int32_t owner_pid,
    uint64_t owner_start, uintptr_t connection, int32_t pid, uint64_t start);
bool fctl_decode_hex(const char *text, uint8_t *bytes, uint32_t *size);
int32_t fctl_mfc_write_status(int32_t kernel_status, uint8_t firmware_status);
void fctl_run_smc_write_helper(void) __attribute__((noreturn));
