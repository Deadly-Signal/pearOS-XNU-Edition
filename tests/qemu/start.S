/* SPDX-License-Identifier: MIT */

.section .text.boot, "ax"
.global _start

_start:
    /* QEMU enters with an undefined stack pointer; set one up first. */
    ldr x0, =_stack_top
    mov sp, x0
    bl kmain

1:
    wfi
    b 1b

.section .bss
.align 12
_stack:
    .space 16384
_stack_top:
