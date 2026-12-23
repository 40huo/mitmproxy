# iStoreOS ARM64

The **iStoreOS ARM64** workflow produces a native OpenWrt 24.10
`aarch64_generic` IPK for the NanoPi R4S. Run it from Actions, or push a
change to the application, web UI, lockfile or package recipe on main.

Download the artifact for the desired commit and extract it. Verify the
checksum in that directory and install the IPK with opkg on the router.

```sh
sha256sum -c SHA256SUMS
opkg install ./mitmproxy_*_aarch64_generic.ipk
mitmweb --version
```

The package provides mitmproxy, mitmdump and mitmweb. It runs directly on
the router with a private CPython and musl runtime in /usr/lib/mitmproxy.
The file REVISION records the source commit. No service is enabled, no CA
is installed and no traffic is redirected during package installation.
Use an unprivileged account and a private configuration directory for tests.

The builder uses Docker on a native ARM64 runner. It rebuilds the web UI
from source, checks the source archives against uv.lock, builds the Rust
extension with Cargo.lock, and tests the extracted IPK in a minimal chroot.
The separate Linux eBPF redirector for local-process capture is omitted.
The router integration uses transparent mode. The LuCI package and its
firewall rules are managed separately.

To remove the core after stopping any service that uses it, run
`opkg remove mitmproxy`.
