/* SPDX-License-Identifier: MIT
 *
 * Run the interactive console job in its own session, not launchd's
 * process group. The BSD tty can then deliver VINTR/VSUSP to the shell's
 * foreground process group (and Bash can implement job control).
 *
 * This tiny dynamically linked launcher follows pearOS d's SDK-free
 * libSystem ABI convention; using main preserves argv and the environment
 * without decoding a raw Mach-O startup stack.
 */
extern int setsid(void);
extern int getsid(int pid);
extern int getpid(void);
extern int getpgrp(void);
extern int tcsetpgrp(int fd, int pgrp);
extern int ioctl(int fd, unsigned long request, ...);
extern int execve(const char *path, char *const argv[], char *const envp[]);
extern long write(int fd, const void *bytes, unsigned long count);

/* XNU bsd/sys/ttycom.h: _IO('t', 97), with IOC_VOID from ioccom.h. */
#define DARWIN_TIOCSCTTY 0x20007461UL

#define MESSAGE(s) ((void)write(2, (s), sizeof(s) - 1))

int
main(int argc, char **argv, char **envp)
{
	if (argc < 2) {
		MESSAGE("pear-console-session: missing shell program\n");
		return 64;
	}

	if ((setsid() >= 0 || getsid(0) == getpid()) &&
	    ioctl(0, DARWIN_TIOCSCTTY, (void *)0) == 0 &&
	    tcsetpgrp(0, getpgrp()) == 0) {
		MESSAGE("pear-console-session: controlling tty ready\n");
	} else {
		/* A recovery image must still offer a shell if no tty is
		 * available. Make the degraded job-control state explicit. */
		MESSAGE("pear-console-session: cannot acquire controlling tty\n");
	}

	execve(argv[1], argv + 1, envp);
	MESSAGE("pear-console-session: cannot exec shell\n");
	return 127;
}
