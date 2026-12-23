#!/bin/sh
# Executed on a native ARM64 runner inside the pinned Alpine builder.
set -eu
[ "$(uname -m)" = aarch64 ]
: "${SOURCE_DATE_EPOCH:?}" "${GITHUB_SHA:?}"
apk add --no-cache build-base cargo rust linux-headers openssl-dev pkgconf tar gzip busybox-static
python -m pip install --disable-pip-version-check uv==0.13.8 maturin==1.16.0
export UV_PYTHON_DOWNLOADS=never UV_PYTHON=/usr/local/bin/python3 UV_LINK_MODE=copy
work=$(mktemp -d)
root=$work/root
prefix=$root/usr/lib/mitmproxy
stdlib=$prefix/lib/python3.14
site=$stdlib/site-packages
mkdir -p "$work/source" "$root/usr/bin" "$site" "$work/control"

# All wheels other than the two Rust projects are available for musllinux.
uv export --frozen --no-dev --no-emit-project --no-emit-package mitmproxy-rs \
    --no-emit-package mitmproxy-linux -o "$work/requirements.txt" >/dev/null
uv pip install --target "$site" --only-binary :all: --no-deps --require-hashes -r "$work/requirements.txt"
cp -R mitmproxy pyproject.toml README.md LICENSE MANIFEST.in "$work/source/"
cp release/specs/mitmproxy release/specs/mitmdump release/specs/mitmweb "$prefix/"
cp release/istoreos/launch.sh "$prefix/python"
chmod 755 "$prefix/python"
cd "$work"

# Fetch the same source distributions used by uv, including Cargo.lock.
python - <<'PY'
import hashlib, pathlib, tarfile, tomllib, urllib.request

packages = tomllib.loads(pathlib.Path("/src/uv.lock").read_text())["package"]
for name in ("mitmproxy-rs", "mitmproxy-linux"):
    sdist = next(p for p in packages if p["name"] == name)["sdist"]
    path = pathlib.Path(name + ".tar.gz")
    urllib.request.urlretrieve(sdist["url"], path)
    if "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest() != sdist["hash"]:
        raise SystemExit(f"Invalid {name} source hash")
    with tarfile.open(path) as archive:
        archive.extractall(filter="data")
PY

# The local-process eBPF redirector is not used by transparent router mode.
# The extension imports its companion Python module on every Linux startup.
cp -R mitmproxy_linux-*/mitmproxy_linux "$site/"
if ! ls /wheels/mitmproxy_rs-*.whl >/dev/null 2>&1; then
    (
        cd mitmproxy_rs-*/
        export CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
        export RUSTFLAGS="-C target-feature=-crt-static"
        # The published sdist omits three Linux workspace members that
        # remain in its lockfile. Allow Cargo to prune them, but never add
        # a new dependency version or change a registry checksum.
        cp Cargo.lock original.lock
        cargo tree --depth 0
        python - <<'PYLOCK'
import tomllib
def packages(path):
    with open(path, "rb") as f:
        return {(p["name"], p["version"], p.get("source"), p.get("checksum"))
                for p in tomllib.load(f)["package"]}
if added := packages("Cargo.lock") - packages("original.lock"):
    raise SystemExit(f"Unexpected Rust dependency changes: {added}")
PYLOCK
        maturin build --locked --release --strip --compatibility linux \
            --interpreter /usr/local/bin/python3 --out /wheels
    )
fi
uv pip install --no-deps --target "$site" /wheels/mitmproxy_rs-*.whl ./source
rm -rf "${site:?}/bin"
cp source/LICENSE "$prefix/"
printf '%s\n' "$GITHUB_SHA" > "$prefix/REVISION"

# Ship a private Python and musl loader. Never overwrite the router's libc.
cp /usr/local/bin/python3.14 "$prefix/"
cp -L /lib/ld-musl-aarch64.so.1 "$prefix/lib/"
tar -C /usr/local/lib/python3.14 --exclude=site-packages --exclude=__pycache__ \
    --exclude=ensurepip --exclude=idlelib --exclude=tkinter --exclude='_tkinter.*' --exclude='config-*' \
    -cf stdlib.tar .
tar -C "$stdlib" -xf stdlib.tar
find "$prefix" -name __pycache__ -type d -prune -exec rm -rf {} +
python - "$prefix" <<'PY'
import pathlib, re, shutil, subprocess, sys

prefix = pathlib.Path(sys.argv[1])
pending = [prefix / "python3.14", *prefix.rglob("*.so*")]
included = {p.name for p in pending} | {"libc.musl-aarch64.so.1"}
while pending:
    path = pending.pop()
    if not path.is_file():
        continue
    with path.open("rb") as f:
        if f.read(4) != b"\x7fELF":
            continue
    info = subprocess.check_output(["readelf", "-d", path], text=True)
    for name in re.findall(r"\(NEEDED\).*?\[(.*?)\]", info):
        if name in included:
            continue
        src = next((pathlib.Path(d) / name for d in ("/usr/local/lib", "/usr/lib", "/lib")
                    if (pathlib.Path(d) / name).is_file()), None)
        if not src:
            raise SystemExit(f"Missing {name} required by {path}")
        dst = prefix / "lib" / name
        shutil.copy2(src, dst)
        pending.append(dst)
        included.add(name)
PY

for tool in mitmproxy mitmdump mitmweb; do
    cat > "$root/usr/bin/$tool" <<EOF2
#!/bin/sh
base=\${0%/*}/../lib/mitmproxy
exec "\$base/python" "\$base/$tool" "\$@"
EOF2
    chmod 755 "$root/usr/bin/$tool"
done

# Build the gzip/tar opkg format used by OpenWrt 24.10.
version=$(cd source && python -c 'from mitmproxy.version import VERSION; print(VERSION.replace(".dev", "~dev"))')
version="$version.$SOURCE_DATE_EPOCH.g$(printf %.8s "$GITHUB_SHA")-1"
package="mitmproxy_${version}_aarch64_generic.ipk"
pack() {
    tar --format=gnu --sort=name --numeric-owner --owner=0 --group=0 \
        --mtime="@$SOURCE_DATE_EPOCH" -cf "$1.tar" -C "$2" .
    gzip -n -9 "$1.tar"
}
pack data "$root"
cat > control/control <<EOF2
Package: mitmproxy
Version: $version
Architecture: aarch64_generic
Section: net
Maintainer: 40huo
License: MIT
Installed-Size: $(python -c 'import gzip; print(len(gzip.open("data.tar.gz").read()))')
Description: mitmproxy, mitmdump and mitmweb for iStoreOS ARM64 (no local eBPF mode)
EOF2
pack control control
echo 2.0 > debian-binary
tar --format=gnu --numeric-owner --owner=0 --group=0 --mtime="@$SOURCE_DATE_EPOCH" \
    -cf package.tar ./debian-binary ./control.tar.gz ./data.tar.gz
gzip -n -c package.tar > "/out/$package"

# Test the actual archive without access to the builder's Python or libraries.
mkdir verify
tar -xzf "/out/$package" -C verify
mkdir -p verify/fs/bin verify/fs/tmp
tar -xzf verify/data.tar.gz -C verify/fs
cp /bin/busybox.static verify/fs/bin/sh
mkdir -p verify/fs/dev verify/fs/etc
touch verify/fs/dev/null
echo '127.0.0.1 localhost' > verify/fs/etc/hosts
for tool in mitmproxy mitmdump mitmweb; do
    chroot verify/fs "/usr/bin/$tool" --version
done
chroot verify/fs /usr/lib/mitmproxy/python -c 'import mitmproxy_rs, ssl, sqlite3, pathlib
from mitmproxy.tools.web import app
assert list(pathlib.Path(app.__file__).parent.glob("static/index-*.js"))'
cd /out
sha256sum "$package" > SHA256SUMS
ls -lh "$package"
