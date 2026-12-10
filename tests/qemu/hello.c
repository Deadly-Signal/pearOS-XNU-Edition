/* SPDX-License-Identifier: MIT */
#define UART0_BASE 0x09000000UL

static void uart_putc(char c)
{
    *(volatile unsigned int *)UART0_BASE = (unsigned int)(unsigned char)c;
}

static void uart_puts(const char *s)
{
    while (*s != '\0') {
        if (*s == '\n') {
            uart_putc('\r');
        }
        uart_putc(*s++);
    }
}

void kmain(void)
{
    uart_puts("pearOS QEMU smoke OK\n");

    for (;;) {
        __asm__ volatile("wfi");
    }
}
