#include "FanCtlPrivilegeBridge.h"
#include <Security/Authorization.h>
#include <ServiceManagement/ServiceManagement.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>

static OSStatus administrator(AuthorizationRef *authorization) {
    AuthorizationItem item = {"system.privilege.admin", 0, NULL, 0};
    AuthorizationRights rights = {1, &item};
    return AuthorizationCreate(&rights, kAuthorizationEmptyEnvironment,
        kAuthorizationFlagInteractionAllowed | kAuthorizationFlagExtendRights |
        kAuthorizationFlagPreAuthorize, authorization);
}

static int run_privileged(AuthorizationRef authorization, const char *path, char *const arguments[]) {
    OSStatus status = AuthorizationExecuteWithPrivileges(authorization, path,
        kAuthorizationFlagDefaults, arguments, NULL);
    if (status != errAuthorizationSuccess) return status;
    int result = 0;
    while (waitpid(-1, &result, 0) < 0) {
        if (errno != EINTR) return errno;
    }
    return WIFEXITED(result) ? WEXITSTATUS(result) : -1;
}

int32_t fctl_bless_helper(const char *label, char *error, size_t error_size) {
    AuthorizationRef authorization = NULL;
    OSStatus status = administrator(&authorization);
    if (status != errAuthorizationSuccess) {
        snprintf(error, error_size, "Administrator authorization failed (%d)", (int)status);
        return status;
    }
    CFStringRef identifier = CFStringCreateWithCString(NULL, label, kCFStringEncodingUTF8);
    CFErrorRef failure = NULL;
    char service[256];
    snprintf(service, sizeof(service), "system/%s", label);
    char *arguments[] = {"enable", service, NULL};
    (void)run_privileged(authorization, "/bin/launchctl", arguments);
    bool success = SMJobBless(kSMDomainSystemLaunchd, identifier, authorization, &failure);
    if (!success) {
        if (failure) { CFRelease(failure); failure = NULL; }
        success = SMJobBless(kSMDomainSystemLaunchd, identifier, authorization, &failure);
    }
    if (!success && failure) {
        CFStringRef description = CFErrorCopyDescription(failure);
        CFStringGetCString(description, error, error_size, kCFStringEncodingUTF8);
        CFRelease(description);
    }
    if (failure) CFRelease(failure);
    CFRelease(identifier);
    AuthorizationFree(authorization, kAuthorizationFlagDefaults);
    return success ? 0 : -1;
}
