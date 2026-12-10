# xnu-linux-toolchain patches

Fixes to the pinned Linux toolchain checkout
(`.cache/xnu-linux-toolchain`, `Allenwdk/xnu-linux-toolchain` at
`961412e84745aa1a4c9a8183b583cbb6c7c95ba5`).

`scripts/bootstrap-xnu-toolchain.sh` applies every `NNNN-*.patch` here with
`git apply`, skipping ones that are already applied.

| File | Change |
| --- | --- |
| `0001-iig-forwarders.patch` | The Linux `iig` shim had three problems: it emitted `#include <DriverKit/Foo.h>` for every `.iig` file (wrong for `iokit/Tests/TestServices/`, whose generated headers are local); it dropped the `@iig implementation` include block (so `TestDextRematch.iig.cpp` could not see `TestDextRematch`); and it treated array declarators (`const char reason[1024]`) as types, forwarding the length constant instead of the parameter (`Panic(kIOUserServrMaxPanicReasonLength)`). The shim now emits `#include "Foo.h"`, adds `<IOKit/Foo.h>` only when the kernel header exists, copies the implementation includes, and strips `[...]` before splitting a parameter into type and name. |

License: these patches modify the toolchain's Python and shell shims. They are
MIT-licensed, like the rest of this project's code. The toolchain itself keeps
its own notices.
