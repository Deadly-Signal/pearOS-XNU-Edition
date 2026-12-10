# TrustCache headers

These are the `TrustCache` headers that `xnu-12377` expects at
`<TrustCache/API.h>`. Apple ships them in the KDK's `usr/local/include`, not in
the XNU source tree.

The files are copied verbatim from Apple's `xnu` repository at tag
`xnu-8796.101.5`, path `EXTERNAL_HEADERS/TrustCache/`:

```
https://github.com/apple-oss-distributions/xnu/tree/xnu-8796.101.5/EXTERNAL_HEADERS/TrustCache
```

They were verified to be byte-identical to the copies needed by 12377. The
fakeroot staging script installs them under `$FAKEROOT/usr/local/include/TrustCache`
and checks their SHA-256.

License: APSL 2.0, the same as XNU. Keep Apple's notices; these files are not
relicensed as MIT. See `docs/LICENSING.md`.
