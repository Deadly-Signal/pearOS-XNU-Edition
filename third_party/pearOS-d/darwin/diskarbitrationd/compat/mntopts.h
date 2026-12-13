/* getmntopts as the Mac's libutil exports it (diskdev_cmds keeps the header private). */
#pragma once
#include <sys/mount.h>
struct mntopt { const char *m_option; int m_inverse, m_flag, m_altloc; };
typedef struct mntopt mntopt_t;
typedef void *mntoptparse_t;
#define MOPT_UPDATE { "update", 0, MNT_UPDATE, 0 }
#define MOPT_FORCE { "force", 0, MNT_FORCE, 0 }
#define MOPT_BROWSE { "browse", 1, MNT_DONTBROWSE, 0 }
#define MOPT_STDOPTS { "user", 0, 0, 0 }, { "suid", 1, MNT_NOSUID, 0 }, { "dev", 1, MNT_NODEV, 0 }, { "exec", 1, MNT_NOEXEC, 0 }, { "union", 0, MNT_UNION, 0 }, { "auto", 1, 0, 0 }
extern int getmnt_silent;
mntoptparse_t getmntopts(const char *options, const struct mntopt *table, int *flags, int *altflags);
void freemntopts(mntoptparse_t parse);
