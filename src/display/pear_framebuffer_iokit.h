/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_PEAR_FRAMEBUFFER_IOKIT_H
#define PEAROS_PEAR_FRAMEBUFFER_IOKIT_H

#include <stddef.h>
#include <stdint.h>

/* Narrow IOKitLib ABI surface used by the pearOS display client. */
typedef uint32_t PearIOObject;
typedef uint32_t PearIOService;
typedef uint32_t PearIOConnect;
typedef uint32_t PearMachPort;
typedef uint64_t PearMachAddress;
typedef uint64_t PearMachSize;

enum {
	kPearIOMapAnywhere = 1,
};

extern PearIOService IOServiceGetMatchingService(PearMachPort masterPort,
    void *matching);
extern void *IOServiceMatching(const char *name);
extern int32_t IOServiceOpen(PearIOService service, PearMachPort owningTask,
    uint32_t type, PearIOConnect *connection);
extern int32_t IOObjectRelease(PearIOObject object);
extern int32_t IOServiceClose(PearIOConnect connection);
extern int32_t IOConnectCallMethod(PearIOConnect connection,
    uint32_t selector, const uint64_t *scalarInput, uint32_t scalarInputCount,
    const void *structureInput, size_t structureInputSize,
    uint64_t *scalarOutput, uint32_t *scalarOutputCount,
    void *structureOutput, size_t *structureOutputSize);
extern int32_t IOConnectCallStructMethod(PearIOConnect connection,
    uint32_t selector, const void *input, size_t inputSize,
    void *output, size_t *outputSize);
extern int32_t IOConnectMapMemory64(PearIOConnect connection,
    uint32_t memoryType, PearMachPort intoTask, PearMachAddress *address,
    PearMachSize *size, uint32_t options);
extern int32_t IOConnectUnmapMemory64(PearIOConnect connection,
    uint32_t memoryType, PearMachPort fromTask, PearMachAddress address);
extern PearMachPort mach_task_self_;

#endif /* PEAROS_PEAR_FRAMEBUFFER_IOKIT_H */
