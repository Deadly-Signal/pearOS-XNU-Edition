# xnu SDK shims

Headers that `xnu-12377` includes from the KDK but that have no open-source
release. The kernel cannot compile on Linux (or anywhere without the matching
KDK) without them.

| Path | Origin | Why it is needed |
| --- | --- | --- |
| `CoreEntitlements/V2/API.h` | written for this project | 12377 includes the V2 layout; the open-source tree only has the flat headers. Forwards to them and provides the opaque `CEContext_t`. |
| `CoreEntitlements/V2/Kernel.h` | written for this project | Provides the opaque `CEKernelAPI_t` registered by AMFI at runtime. |
| `CodeSignature/Entitlements.h` | written for this project | Four public entitlement name strings used by `kern_exec.c` and `necp_client.c`. |
| `os/internal/atomic.h` | written for this project | libdispatch's kernel firehose code includes `<internal/atomic.h>`; forwards to XNU's `os/atomic*.h` and adds the field-access (`*2o`) wrappers. |

`scripts/stage-xnu-fakeroot.sh` installs these under
`$FAKEROOT/usr/local/include/`.

These shims are MIT-licensed (see `LICENSE`). The genuine Apple `TrustCache`
headers are separate, in `third_party/trustcache/`, and remain APSL 2.0.
