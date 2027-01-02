#!/usr/bin/env bash
# Reproducibly builds a size-optimized, network-hardened local Swift package
# (Packages/BitcoinDevKitSlim) from pinned upstream bitcoindevkit/bdk-ffi v3.2.0
# for iOS (arm64), iOS Simulator (arm64+x86_64), and macOS (arm64+x86_64).
#
# Upstream attribution:
#   Bitcoin Dev Kit (`bdk-ffi` v3.2.0): https://github.com/bitcoindevkit/bdk-ffi
#   Pinned commit: f18b1896142aedfc033d40f6529dde389976eeae
#   Dual-licensed under MIT OR Apache-2.0.
#
# Key size & security modifications vs upstream bdk-swift 3.2.0:
# 1. Links Apple's system libsqlite3.dylib instead of rusqlite's bundled ~1 MB sqlite3.o
# 2. Enables secp256k1 `lowmemory` (drops ~1 MB precomputed_ecmult table to ~32 KB)
# 3. Drops unused bdk_kyoto (BIP157/158 CBF + tokio)
# 4. Uses Apple Security.framework (native-tls) for both Esplora and Electrum, completely
#    removing rustls, ring, webpki, and webpki-roots from the dependency graph and binary
# 5. Enables true cross-crate fat LTO (`lto = "fat"`, `opt-level = "z"`, `codegen-units = 1`,
#    `panic = "abort"`, `crate-type = ["cdylib", "staticlib"]`) so unused code and LLVM bitcode
#    sections (`__LLVM,__bitcode`) are completely eliminated from libbdkffi.a
# 6. Hardens esplora-client & minreq against HTTPS->HTTP redirect downgrade, loopback SSRF,
#    and unbounded header/status-line/body OOM DoS (redirects disabled, 64 KiB headers, 8 KiB
#    status line, 32 MiB body cap)
# 7. Hardens electrum-client against unbounded JSON-RPC line OOM DoS (32 MiB line cap) and
#    implements a strict TLS 1.2+ native-tls transport (direct TCP + SOCKS5/Tor)
# 8. Remaps local developer paths in RUSTFLAGS and CFLAGS so /Users/<user> is never embedded
#    in compiled static libraries, and compiles with release-smaller + -Os
set -euo pipefail

for cmd in git cargo rustup python3 lipo xcodebuild; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: required tool '$cmd' not found in PATH." >&2
        exit 1
    fi
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BDK_FFI_TAG="v3.2.0"
BDK_FFI_COMMIT="f18b1896142aedfc033d40f6529dde389976eeae"
PKG_DIR="$REPO_ROOT/Packages/BitcoinDevKitSlim"

CLEANUP_WORK_DIR=0
if [ $# -ge 1 ] && [ -n "$1" ]; then
    WORK_DIR="$1"
    mkdir -p "$WORK_DIR"
else
    WORK_DIR="$(mktemp -d)"
    CLEANUP_WORK_DIR=1
fi

cleanup() {
    if [ "$CLEANUP_WORK_DIR" -eq 1 ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

find_cached_crate() {
    local crate_dir="$1"
    local expected_name="$2"
    local expected_version="$3"
    local cargo_home="${CARGO_HOME:-$HOME/.cargo}"
    local registry_root="$cargo_home/registry/src"

    if [ ! -d "$registry_root" ]; then
        echo "Error: Cargo registry cache not found at $registry_root." >&2
        return 1
    fi

    local match=""
    local count=0
    local candidate
    # Iterate registry indices in deterministic lexical order and verify exact name + version.
    while IFS= read -r candidate; do
        [ -f "$candidate/Cargo.toml" ] || continue
        if python3 - "$candidate/Cargo.toml" "$expected_name" "$expected_version" <<'PY'
import re, sys
path, exp_name, exp_ver = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path, encoding="utf-8").read()
pkg = text.split("[package]", 1)[1].split("\n[", 1)[0] if "[package]" in text else ""
name_m = re.search(r'(?m)^name\s*=\s*"([^"]+)"', pkg)
ver_m = re.search(r'(?m)^version\s*=\s*"([^"]+)"', pkg)
ok = bool(name_m and ver_m and name_m.group(1) == exp_name and ver_m.group(1) == exp_ver)
sys.exit(0 if ok else 1)
PY
        then
            if [ -z "$match" ]; then
                match="$candidate"
            fi
            count=$((count + 1))
        fi
    done < <(find "$registry_root" -mindepth 2 -maxdepth 2 -type d -name "$crate_dir" | LC_ALL=C sort)

    if [ "$count" -eq 0 ]; then
        echo "Error: failed to locate verified $crate_dir ($expected_name $expected_version) in $registry_root." >&2
        return 1
    fi
    if [ "$count" -gt 1 ]; then
        echo "Warning: multiple Cargo registry indices contain $crate_dir; using deterministic match: $match" >&2
    fi
    printf '%s\n' "$match"
}

echo "Working in: $WORK_DIR"
git clone --depth 1 --branch "$BDK_FFI_TAG" https://github.com/bitcoindevkit/bdk-ffi.git "$WORK_DIR/bdk-ffi"

ACTUAL_COMMIT="$(git -C "$WORK_DIR/bdk-ffi" rev-parse HEAD)"
if [ "$ACTUAL_COMMIT" != "$BDK_FFI_COMMIT" ]; then
    echo "Error: bdk-ffi tag '$BDK_FFI_TAG' resolved to $ACTUAL_COMMIT, expected pinned commit $BDK_FFI_COMMIT." >&2
    exit 1
fi
echo "Verified upstream bdk-ffi commit: $ACTUAL_COMMIT"

cd "$WORK_DIR/bdk-ffi/bdk-ffi"
rm -f rust-toolchain.toml

# Fetch upstream crates strictly against upstream v3.2.0's Cargo.lock first so our
# local patch sources come from the exact lockfile-verified versions.
cargo fetch --locked
cp Cargo.lock Cargo.lock.upstream

mkdir -p patches
BDK_CHAIN_SRC="$(find_cached_crate 'bdk_chain-0.23.4' 'bdk_chain' '0.23.4')"
ELECTRUM_SRC="$(find_cached_crate 'electrum-client-0.25.2' 'electrum-client' '0.25.2')"
ESPLORA_SRC="$(find_cached_crate 'esplora-client-0.12.3' 'esplora-client' '0.12.3')"
MINREQ_SRC="$(find_cached_crate 'minreq-2.14.1' 'minreq' '2.14.1')"

cp -R "$BDK_CHAIN_SRC" patches/bdk_chain
cp -R "$ELECTRUM_SRC" patches/electrum-client
cp -R "$ESPLORA_SRC" patches/esplora-client
cp -R "$MINREQ_SRC" patches/minreq

python3 - <<'PY'
def replace_once(content: str, old: str, new: str, label: str) -> str:
    count = content.count(old)
    assert count == 1, f"Expected 1 occurrence of {label}, found {count}"
    return content.replace(old, new, 1)

# 1. bdk_chain: use modern_sqlite (system libsqlite3) instead of bundled sqlite3.o
p = "patches/bdk_chain/Cargo.toml"
s = open(p, encoding="utf-8").read()
s = replace_once(s, 'features = ["bundled"]', 'features = ["modern_sqlite"]', f"{p}: bundled sqlite")
open(p, "w", encoding="utf-8").write(s)

# 2. electrum-client: add `native-tls` / `use-native-tls` transport backed by Apple Security.framework
#    (replacing rustls + ring + webpki + webpki-roots) and keep rustls-ring narrowed if ever enabled.
p = "patches/electrum-client/Cargo.toml"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    '"rustls/default"',
    '"rustls/ring",\n    "rustls/logging",\n    "rustls/std",\n    "rustls/tls12"',
    f"{p}: rustls/default",
)
s = replace_once(
    s,
    'openssl = ["dep:openssl"]\n',
    'native-tls = ["dep:native-tls"]\nopenssl = ["dep:openssl"]\n',
    f"{p}: native-tls feature",
)
s = replace_once(
    s,
    'use-openssl = ["openssl"]\n',
    'use-native-tls = ["native-tls"]\nuse-openssl = ["openssl"]\n',
    f"{p}: use-native-tls feature",
)
s = replace_once(
    s,
    '[dependencies.openssl]\nversion = "0.10"\noptional = true\n',
    '[dependencies.native-tls]\nversion = "0.2"\noptional = true\n\n[dependencies.openssl]\nversion = "0.10"\noptional = true\n',
    f"{p}: native-tls dependency",
)
open(p, "w", encoding="utf-8").write(s)

p = "patches/electrum-client/src/lib.rs"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    '#[cfg(feature = "openssl")]\nextern crate openssl;\n',
    '#[cfg(feature = "native-tls")]\nextern crate native_tls;\n#[cfg(feature = "openssl")]\nextern crate openssl;\n',
    f"{p}: extern crate native_tls",
)
open(p, "w", encoding="utf-8").write(s)

p = "patches/electrum-client/src/types.rs"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    '''    #[cfg(any(feature = "rustls", feature = "rustls-ring"))]
    /// Could not create a rustls client connection
    CouldNotCreateConnection(rustls::Error),''',
    '''    #[cfg(any(feature = "rustls", feature = "rustls-ring"))]
    /// Could not create a rustls client connection
    CouldNotCreateConnection(rustls::Error),
    #[cfg(all(
        feature = "native-tls",
        not(any(feature = "rustls", feature = "rustls-ring"))
    ))]
    /// Could not create a native-tls client connection
    CouldNotCreateConnection(String),''',
    f"{p}: CouldNotCreateConnection variant",
)
s = replace_once(
    s,
    '''            #[cfg(any(
                feature = "rustls",
                feature = "rustls-ring",
            ))]
            Error::CouldNotCreateConnection(e) => Display::fmt(e, f),''',
    '''            #[cfg(any(
                feature = "rustls",
                feature = "rustls-ring",
                feature = "native-tls",
            ))]
            Error::CouldNotCreateConnection(e) => Display::fmt(e, f),''',
    f"{p}: CouldNotCreateConnection Display",
)
open(p, "w", encoding="utf-8").write(s)

p = "patches/electrum-client/src/stream.rs"
s = open(p, encoding="utf-8").read()
s += '''

#[cfg(feature = "native-tls")]
/// TLS transport adapter backed by `native_tls::TlsStream` (Apple Security.framework on iOS/macOS).
pub struct NativeTlsStream(native_tls::TlsStream<std::net::TcpStream>);

#[cfg(feature = "native-tls")]
impl std::fmt::Debug for NativeTlsStream {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NativeTlsStream").finish_non_exhaustive()
    }
}

#[cfg(feature = "native-tls")]
impl Read for NativeTlsStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.read(buf)
    }
}

#[cfg(feature = "native-tls")]
impl Write for NativeTlsStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

#[cfg(feature = "native-tls")]
pub(crate) fn connect_native_tls(
    domain: Option<&str>,
    validate_domain: bool,
    tcp_stream: std::net::TcpStream,
) -> Result<NativeTlsStream, crate::types::Error> {
    use crate::types::Error;
    use native_tls::{HandshakeError, Protocol, TlsConnector};

    let domain = domain.map(str::trim).filter(|d| !d.is_empty());

    let mut builder = TlsConnector::builder();
    builder.min_protocol_version(Some(Protocol::Tlsv12));

    let connect_domain = if validate_domain {
        // Strict X.509 certificate chain + hostname verification via platform trust store
        // (Apple Security.framework on iOS/macOS). Never relax validation when validate_domain=true.
        builder.danger_accept_invalid_certs(false);
        builder.danger_accept_invalid_hostnames(false);
        builder.use_sni(true);
        domain.ok_or(Error::MissingDomain)?
    } else {
        // Explicit opt-out matching upstream electrum-client `validate_domain: false` semantics.
        builder.danger_accept_invalid_certs(true);
        builder.danger_accept_invalid_hostnames(true);
        match domain {
            Some(host) => {
                builder.use_sni(true);
                host
            }
            None => {
                builder.use_sni(false);
                ""
            }
        }
    };

    let connector = builder
        .build()
        .map_err(|e| Error::CouldNotCreateConnection(e.to_string()))?;

    match connector.connect(connect_domain, tcp_stream) {
        Ok(stream) => Ok(NativeTlsStream(stream)),
        Err(HandshakeError::Failure(e)) => Err(Error::CouldNotCreateConnection(e.to_string())),
        Err(HandshakeError::WouldBlock(_)) => Err(Error::IOError(io::Error::new(
            io::ErrorKind::TimedOut,
            "TLS handshake timed out",
        ))),
    }
}
'''
open(p, "w", encoding="utf-8").write(s)

p = "patches/electrum-client/src/client.rs"
s = open(p, encoding="utf-8").read()
assert s.count('any(feature = "openssl", feature = "rustls", feature = "rustls-ring")') == 4, (
    f"Unexpected SSL feature-gate count in {p}"
)
s = s.replace(
    'any(feature = "openssl", feature = "rustls", feature = "rustls-ring")',
    'any(feature = "openssl", feature = "rustls", feature = "rustls-ring", feature = "native-tls")',
)
s = replace_once(
    s,
    '"SSL connections require one of the following features to be enabled: openssl, rustls, or rustls-ring"',
    '"SSL connections require one of the following features to be enabled: native-tls, openssl, rustls, or rustls-ring"',
    f"{p}: SSL feature error message",
)
open(p, "w", encoding="utf-8").write(s)

# 3. electrum-client: wire native-tls RawClient<ElectrumSslStream> + SOCKS5 TLS, and
#    cap JSON-RPC line reads at 32 MiB to prevent unbounded OOM DoS
p = "patches/electrum-client/src/raw_client.rs"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    '#[cfg(feature = "proxy")]\n/// Transport type used to establish a connection to a server through a socks proxy',
    '''#[cfg(all(
    feature = "native-tls",
    not(any(feature = "openssl", feature = "rustls", feature = "rustls-ring"))
))]
/// Transport type used to establish a native-tls encrypted/authenticated connection with the server
pub type ElectrumSslStream = crate::stream::NativeTlsStream;

#[cfg(all(
    feature = "native-tls",
    not(any(feature = "openssl", feature = "rustls", feature = "rustls-ring"))
))]
impl RawClient<ElectrumSslStream> {
    /// Creates a new SSL client and tries to connect to `socket_addrs`. Optionally, if
    /// `validate_domain` is `true`, validates the server's certificate chain and hostname.
    pub fn new_ssl<A: ToSocketAddrsDomain + Clone>(
        socket_addrs: A,
        validate_domain: bool,
        timeout: Option<Duration>,
        auth_provider: Option<AuthProvider>,
    ) -> Result<Self, Error> {
        debug!(
            "new_ssl socket_addrs.domain():{:?} validate_domain:{} timeout:{:?}",
            socket_addrs.domain(),
            validate_domain,
            timeout
        );

        if validate_domain {
            socket_addrs
                .domain()
                .map(str::trim)
                .filter(|d| !d.is_empty())
                .ok_or(Error::MissingDomain)?;
        }

        match timeout {
            Some(timeout) => {
                let stream = connect_with_total_timeout(socket_addrs.clone(), timeout)?;
                stream.set_read_timeout(Some(timeout))?;
                stream.set_write_timeout(Some(timeout))?;
                Self::new_ssl_from_stream(socket_addrs, validate_domain, stream, auth_provider)
            }
            None => {
                let stream = TcpStream::connect(socket_addrs.clone())?;
                Self::new_ssl_from_stream(socket_addrs, validate_domain, stream, auth_provider)
            }
        }
    }

    /// Create a new SSL client using an existing TcpStream (direct TCP or SOCKS5 tunnel).
    pub fn new_ssl_from_stream<A: ToSocketAddrsDomain>(
        socket_addr: A,
        validate_domain: bool,
        tcp_stream: TcpStream,
        auth_provider: Option<AuthProvider>,
    ) -> Result<Self, Error> {
        let stream = crate::stream::connect_native_tls(
            socket_addr.domain(),
            validate_domain,
            tcp_stream,
        )?;

        let client = Self::from(stream)
            .with_auth(auth_provider)
            .negotiate_protocol_version()?;

        Ok(client)
    }
}

#[cfg(feature = "proxy")]
/// Transport type used to establish a connection to a server through a socks proxy''',
    f"{p}: native-tls RawClient impl",
)
s = replace_once(
    s,
    '''    #[cfg(all(
        any(feature = "openssl", feature = "rustls", feature = "rustls-ring",),
        feature = "proxy",
    ))]''',
    '''    #[cfg(all(
        any(feature = "openssl", feature = "rustls", feature = "rustls-ring", feature = "native-tls"),
        feature = "proxy",
    ))]''',
    f"{p}: new_proxy_ssl feature gate",
)
s = replace_once(
    s,
    '''    pub fn new_proxy_ssl<T: ToTargetAddr>(
        target_addr: T,
        validate_domain: bool,
        proxy: &crate::Socks5Config,
        timeout: Option<Duration>,
        auth_provider: Option<AuthProvider>,
    ) -> Result<RawClient<ElectrumSslStream>, Error> {
        let target = target_addr.to_target_addr()?;''',
    '''    pub fn new_proxy_ssl<T: ToTargetAddr>(
        target_addr: T,
        validate_domain: bool,
        proxy: &crate::Socks5Config,
        timeout: Option<Duration>,
        auth_provider: Option<AuthProvider>,
    ) -> Result<RawClient<ElectrumSslStream>, Error> {
        let target = target_addr.to_target_addr()?;
        if validate_domain {
            target
                .domain()
                .map(str::trim)
                .filter(|d| !d.is_empty())
                .ok_or(Error::MissingDomain)?;
        }''',
    f"{p}: new_proxy_ssl fail-fast domain check",
)
s = replace_once(
    s,
    '''                    let read_result = reader.read_line(&mut raw_resp).and_then(|bytes_read| {
                        if bytes_read == 0 {
                            trace!("Reached UnexpectedEof");
                            Err(std::io::Error::new(
                                std::io::ErrorKind::UnexpectedEof,
                                "unexpected EOF",
                            ))
                        } else {
                            Ok(())
                        }
                    });''',
    '''                    const MAX_ELECTRUM_LINE_BYTES: u64 = 32 * 1024 * 1024;
                    let read_result = (&mut *reader)
                        .take(MAX_ELECTRUM_LINE_BYTES + 1)
                        .read_line(&mut raw_resp)
                        .and_then(|bytes_read| {
                            if bytes_read == 0 {
                                trace!("Reached UnexpectedEof");
                                Err(std::io::Error::new(
                                    std::io::ErrorKind::UnexpectedEof,
                                    "unexpected EOF",
                                ))
                            } else if (bytes_read as u64) > MAX_ELECTRUM_LINE_BYTES {
                                Err(std::io::Error::new(
                                    std::io::ErrorKind::InvalidData,
                                    "Electrum response line exceeded 32 MiB limit",
                                ))
                            } else {
                                Ok(())
                            }
                        });''',
    f"{p}: bounded read_line",
)
open(p, "w", encoding="utf-8").write(s)

# 4. esplora-client: disable HTTP redirects (blocks HTTPS->HTTP downgrade & loopback SSRF)
#    and enforce explicit header / status-line caps on both GET and POST requests.
p = "patches/esplora-client/src/blocking.rs"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    '        let mut request = minreq::get(format!("{}{}", self.url, path));',
    '''        let mut request = minreq::get(format!("{}{}", self.url, path))
            .with_follow_redirects(false)
            .with_max_headers_size(64 * 1024)
            .with_max_status_line_length(8 * 1024);''',
    f"{p}: get_request hardening",
)
s = replace_once(
    s,
    '        let mut request = minreq::post(format!("{}{}", self.url, path)).with_body(body);',
    '''        let mut request = minreq::post(format!("{}{}", self.url, path))
            .with_body(body)
            .with_follow_redirects(false)
            .with_max_headers_size(64 * 1024)
            .with_max_status_line_length(8 * 1024);''',
    f"{p}: post_request hardening",
)
open(p, "w", encoding="utf-8").write(s)

# 5. minreq: defense-in-depth defaults (no redirects, 64 KiB headers, 8 KiB status line)
p = "patches/minreq/src/request.rs"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    '''            max_headers_size: None,
            max_status_line_len: None,
            max_redirects: 100,
            follow_redirects: true,''',
    '''            max_headers_size: Some(64 * 1024),
            max_status_line_len: Some(8 * 1024),
            max_redirects: 0,
            follow_redirects: false,''',
    f"{p}: safe request defaults",
)
open(p, "w", encoding="utf-8").write(s)

# 6. minreq: cap HTTP response body allocation at 32 MiB to prevent OOM DoS
p = "patches/minreq/src/response.rs"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    '''        if !is_head && parent.status_code != 204 && parent.status_code != 304 {
            for byte in &mut parent {
                let (byte, length) = byte?;
                body.reserve(length);
                body.push(byte);
            }
        }''',
    '''        if !is_head && parent.status_code != 204 && parent.status_code != 304 {
            const MAX_RESPONSE_BODY_BYTES: usize = 32 * 1024 * 1024;
            for byte in &mut parent {
                let (byte, length) = byte?;
                if body.len() >= MAX_RESPONSE_BODY_BYTES {
                    return Err(Error::IoError(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "HTTP response body exceeded 32 MiB limit",
                    )));
                }
                let remaining = MAX_RESPONSE_BODY_BYTES - body.len();
                body.reserve(length.min(remaining));
                body.push(byte);
            }
        }''',
    f"{p}: bounded response body",
)
open(p, "w", encoding="utf-8").write(s)

# 7. bdk-ffi/Cargo.toml:
#    - Remove "lib" (rlib) from crate-type so Cargo executes full fat LTO for staticlib/cdylib
#    - Drop bdk_kyoto
#    - Switch both bdk_esplora and electrum-client to native-tls (Apple Security.framework)
#    - Add secp256k1 lowmemory
#    - Enforce lto = "fat", opt-level = "z", codegen-units = 1, panic = "abort"
p = "Cargo.toml"
s = open(p, encoding="utf-8").read()
s = replace_once(
    s,
    'crate-type = ["lib", "cdylib", "staticlib"]',
    'crate-type = ["cdylib", "staticlib"]',
    f"{p}: crate-type",
)
s = replace_once(
    s,
    'bdk_esplora = { version = "0.22.3", default-features = false, features = ["std", "blocking", "blocking-https-rustls"] }',
    'bdk_esplora = { version = "=0.22.3", default-features = false, features = ["std", "blocking", "blocking-https-native"] }',
    f"{p}: bdk_esplora rustls",
)
s = replace_once(
    s,
    'bdk_electrum = { version = "0.24.1", default-features = false, features = ["use-rustls-ring"] }',
    'bdk_electrum = { version = "=0.24.1", default-features = false }\nelectrum-client = { version = "=0.25.2", default-features = false, features = ["proxy", "use-native-tls"] }',
    f"{p}: bdk_electrum native-tls",
)
s = replace_once(s, 'bdk_kyoto = { version = "0.19.0" }\n', '', f"{p}: bdk_kyoto")
s = replace_once(
    s,
    'thiserror = "2.0.17"',
    'thiserror = "2.0.17"\nsecp256k1 = { version = "0.29", default-features = false, features = ["lowmemory"] }',
    f"{p}: thiserror anchor for secp256k1 lowmemory",
)
s = replace_once(
    s,
    "opt-level = 'z'     # Optimize for size.\nlto = true          # Enable Link Time Optimization",
    'opt-level = "z"     # Optimize for size.\nlto = "fat"         # Full cross-crate Link Time Optimization',
    f"{p}: release-smaller lto=fat",
)
s += (
    '\n[patch.crates-io]\n'
    'bdk_chain = { path = "patches/bdk_chain" }\n'
    'electrum-client = { path = "patches/electrum-client" }\n'
    'esplora-client = { path = "patches/esplora-client" }\n'
    'minreq = { path = "patches/minreq" }\n'
)
open(p, "w", encoding="utf-8").write(s)

# 8. Drop mod kyoto and CbfError
p = "src/lib.rs"
s = open(p, encoding="utf-8").read()
s = replace_once(s, "mod kyoto;\n", "", f"{p}: mod kyoto")
open(p, "w", encoding="utf-8").write(s)

p = "src/error.rs"
es = open(p, encoding="utf-8").read()
es = replace_once(
    es,
    '''#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi::export(Debug, Display)]
pub enum CbfError {
    #[error("the node is no longer running")]
    NodeStopped,
}

''',
    '',
    f"{p}: CbfError enum",
)
es = replace_once(
    es,
    '''impl From<bdk_kyoto::bip157::ClientError> for CbfError {
    fn from(_value: bdk_kyoto::bip157::ClientError) -> Self {
        CbfError::NodeStopped
    }
}
''',
    '',
    f"{p}: CbfError From impl",
)
open(p, "w", encoding="utf-8").write(es)
PY

# Resolve and fetch the additional native-tls/security-framework crates needed by
# `blocking-https-native`. If an audited lockfile for the patched workspace is provided
# (via SLIM_CARGO_LOCK or scripts/bdk-ffi-v3.2.0-slim.Cargo.lock), enforce `cargo fetch --locked`
# against it; otherwise resolve once, verify zero upstream crates were mutated and every newly
# resolved crate carries a Cargo.lock SHA-256 checksum, then lock all 5 target builds offline.
SLIM_CARGO_LOCK="${SLIM_CARGO_LOCK:-$REPO_ROOT/scripts/bdk-ffi-v3.2.0-slim.Cargo.lock}"
if [ -f "$SLIM_CARGO_LOCK" ]; then
    echo "Using audited patched Cargo.lock: $SLIM_CARGO_LOCK"
    cp "$SLIM_CARGO_LOCK" Cargo.lock
    cargo fetch --locked
else
    echo "Note: no patched lockfile at $SLIM_CARGO_LOCK; resolving blocking-https-native additions and verifying Cargo.lock integrity..." >&2
    cargo fetch
fi

python3 - Cargo.lock.upstream Cargo.lock <<'PY'
import sys

def parse_lock(path: str) -> dict[tuple[str, str], dict[str, str]]:
    pkgs: dict[tuple[str, str], dict[str, str]] = {}
    current: dict[str, str] | None = None
    for raw in open(path, encoding="utf-8"):
        line = raw.strip()
        if line == "[[package]]":
            if current and "name" in current and "version" in current:
                pkgs[(current["name"], current["version"])] = current
            current = {}
        elif current is not None and "=" in line and not line.startswith("["):
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip().strip('"')
            if key in {"name", "version", "source", "checksum"}:
                current[key] = val
    if current and "name" in current and "version" in current:
        pkgs[(current["name"], current["version"])] = current
    return pkgs

upstream = parse_lock(sys.argv[1])
patched = parse_lock(sys.argv[2])
local_patches = {"bdk_chain", "electrum-client", "esplora-client", "minreq"}

# 1. Every surviving upstream crate (outside local_patches) must preserve its exact checksum.
for key, up_pkg in upstream.items():
    name, ver = key
    if name in local_patches:
        continue
    if key in patched:
        p_pkg = patched[key]
        if up_pkg.get("checksum") != p_pkg.get("checksum"):
            raise SystemExit(
                f"Error: checksum mismatch for upstream crate {name}@{ver}: "
                f"upstream={up_pkg.get('checksum')} patched={p_pkg.get('checksum')}"
            )

# 2. Existing upstream crates must not be silently upgraded to a different version.
upstream_versions: dict[str, set[str]] = {}
for name, ver in upstream:
    upstream_versions.setdefault(name, set()).add(ver)

added = []
for (name, ver), p_pkg in sorted(patched.items()):
    if (name, ver) in upstream:
        continue
    if name in local_patches:
        continue
    if name in upstream_versions:
        raise SystemExit(
            f"Error: upstream crate '{name}' changed version from {sorted(upstream_versions[name])} to {ver}"
        )
    if p_pkg.get("source", "").startswith("registry+") and not p_pkg.get("checksum"):
        raise SystemExit(f"Error: newly resolved registry crate {name}@{ver} is missing a SHA-256 checksum")
    added.append((name, ver, p_pkg.get("checksum", "<workspace>")))

if added:
    print("Verified newly resolved crates for blocking-https-native:")
    for name, ver, checksum in added:
        print(f"  + {name} {ver} (sha256={checksum[:16]}...)")
PY

if [ -n "${WRITE_SLIM_CARGO_LOCK:-}" ]; then
    cp Cargo.lock "$WRITE_SLIM_CARGO_LOCK"
    echo "Wrote resolved patched lockfile to $WRITE_SLIM_CARGO_LOCK"
fi

rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin x86_64-apple-darwin

export IPHONEOS_DEPLOYMENT_TARGET=16.0
export MACOSX_DEPLOYMENT_TARGET=13.0
# Avoid Apple ld-prime LINKEDIT misalignment when stripping host proc-macro dylibs
# under MACOSX_DEPLOYMENT_TARGET=13.0; target static libraries remain stripped.
export CARGO_PROFILE_RELEASE_SMALLER_BUILD_OVERRIDE_STRIP=none

# Remap local paths out of Rust panic/debug strings and C compilation units so
# developer usernames and workspace directories are never baked into libbdkffi.a.
# Note: rustc evaluates --remap-path-prefix last-match-wins, so broader prefixes
# ($HOME) must precede more specific ones ($CARGO_HOME, $RUSTUP_HOME, $WORK_DIR).
CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
RUSTUP_HOME_DIR="${RUSTUP_HOME:-$HOME/.rustup}"
REAL_WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"
REMAP_FLAGS="--remap-path-prefix=${HOME}=/build --remap-path-prefix=${CARGO_HOME_DIR}=/cargo --remap-path-prefix=${RUSTUP_HOME_DIR}=/rustup --remap-path-prefix=${WORK_DIR}=/src --remap-path-prefix=${REAL_WORK_DIR}=/src"
export RUSTFLAGS="${RUSTFLAGS:+${RUSTFLAGS} }${REMAP_FLAGS}"
export CFLAGS="-Os -fno-asynchronous-unwind-tables -ffile-prefix-map=${REAL_WORK_DIR}=/src -ffile-prefix-map=${WORK_DIR}=/src -ffile-prefix-map=${CARGO_HOME_DIR}=/cargo -ffile-prefix-map=${HOME}=/build"

for target in aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin x86_64-apple-darwin; do
    cargo build --locked --offline --package bdk-ffi --lib --profile release-smaller --target "$target"
    # Strip leftover DWARF and sysroot compiler_builtins LLVM bitcode sections while preserving
    # exported FFI symbols and the static archive symbol table.
    strip -S "target/$target/release-smaller/libbdkffi.a"
done

# Sanity-verify rebuilt ios-arm64 staticlib: zero bitcode, zero rustls/ring/webpki symbols, zero /Users/ paths.
IOS_LIB="target/aarch64-apple-ios/release-smaller/libbdkffi.a"
BITCODE_SECTIONS="$({ otool -l "$IOS_LIB" | grep -c "__bitcode"; } || true)"
if [ "$BITCODE_SECTIONS" -ne 0 ]; then
    echo "Error: expected 0 __LLVM,__bitcode sections in $IOS_LIB, found $BITCODE_SECTIONS." >&2
    exit 1
fi
RUSTLS_SYMS="$({ nm "$IOS_LIB" 2>/dev/null | grep -iE 'rustls|webpki|4ring[0-9]|ring_core' || true; } | wc -l | tr -d ' ')"
if [ "$RUSTLS_SYMS" -ne 0 ]; then
    echo "Error: expected 0 rustls/ring/webpki symbols in $IOS_LIB, found $RUSTLS_SYMS." >&2
    exit 1
fi
LEAKED_PATHS="$({ strings "$IOS_LIB" | grep -c '/Users/' || true; })"
if [ "$LEAKED_PATHS" -ne 0 ]; then
    echo "Error: expected 0 /Users/ strings in $IOS_LIB, found $LEAKED_PATHS." >&2
    exit 1
fi
echo "Verified $IOS_LIB: 0 __bitcode sections, 0 rustls/ring/webpki symbols, 0 /Users/ paths."

# Replace only generated bindings and XCFramework so Tests/ and Package.swift stay intact.
rm -rf "$PKG_DIR/bdkFFI.xcframework" "$PKG_DIR/Sources/BitcoinDevKit"
mkdir -p "$PKG_DIR/Sources/BitcoinDevKit" target/include/BitcoinDevKitFFI

cargo run --locked --offline --features uniffi-bindgen --bin uniffi-bindgen generate \
  --library ./target/aarch64-apple-darwin/release-smaller/libbdkffi.dylib \
  --language swift \
  --out-dir "$PKG_DIR/Sources/BitcoinDevKit" \
  --no-format

# Finalize generated Swift FFI wrapper classes and drop unused <Name>Protocol witness conformances
# on concrete FFI classes (preserving UniFFI callback-interface protocols such as Persistence and
# SyncScriptInspector). Paired with `-Osize -Xfrontend -internalize-at-link` in Release builds,
# this allows the linker to dead-strip unused Swift methods and the Rust UniFFI symbols they call.
python3 - "$PKG_DIR/Sources/BitcoinDevKit/BitcoinDevKit.swift" <<'PY'
import re, sys
path = sys.argv[1]
s = open(path, encoding="utf-8").read()
s, n_concrete = re.subn(r'(?m)^open class (\w+): \1Protocol, ', r'public final class \1: ', s)
s, n_callback = re.subn(r'(?m)^open class ', 'public final class ', s)
s, n_funcs = re.subn(r'(?m)^(\s*)open func ', r'\1public func ', s)
assert n_concrete > 0 and n_funcs > 0, f"Unexpected UniFFI Swift output: concrete={n_concrete} funcs={n_funcs}"
assert not re.search(r'(?m)^\s*open (?:class|func) ', s), "Remaining open class/func in BitcoinDevKit.swift"
open(path, "w", encoding="utf-8").write(s)
print(f"Finalized {n_concrete} concrete FFI classes, {n_callback} callback impl classes, and {n_funcs} methods.")
PY

mv "$PKG_DIR/Sources/BitcoinDevKit/BitcoinDevKitFFI.h" target/include/BitcoinDevKitFFI/BitcoinDevKitFFI.h
mv "$PKG_DIR/Sources/BitcoinDevKit/BitcoinDevKitFFI.modulemap" target/include/BitcoinDevKitFFI/module.modulemap
printf "\n" >> target/include/BitcoinDevKitFFI/module.modulemap

mkdir -p target/lipo-ios-sim/release-smaller target/lipo-macos/release-smaller
lipo target/aarch64-apple-ios-sim/release-smaller/libbdkffi.a \
     target/x86_64-apple-ios/release-smaller/libbdkffi.a \
     -create -output target/lipo-ios-sim/release-smaller/libbdkffi.a
lipo target/aarch64-apple-darwin/release-smaller/libbdkffi.a \
     target/x86_64-apple-darwin/release-smaller/libbdkffi.a \
     -create -output target/lipo-macos/release-smaller/libbdkffi.a

xcodebuild -create-xcframework \
  -library target/lipo-macos/release-smaller/libbdkffi.a \
  -headers target/include \
  -library target/aarch64-apple-ios/release-smaller/libbdkffi.a \
  -headers target/include \
  -library target/lipo-ios-sim/release-smaller/libbdkffi.a \
  -headers target/include \
  -output "$PKG_DIR/bdkFFI.xcframework"

if [ ! -f "$PKG_DIR/Package.swift" ]; then
cat > "$PKG_DIR/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BitcoinDevKitSlim",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "BitcoinDevKit",
            targets: ["BitcoinDevKit"]
        ),
    ],
    dependencies: [
        .package(path: "../WalletCore"),
    ],
    targets: [
        .binaryTarget(
            name: "bdkFFI",
            path: "bdkFFI.xcframework"
        ),
        .target(
            name: "BitcoinDevKit",
            dependencies: ["bdkFFI"],
            path: "Sources/BitcoinDevKit",
            swiftSettings: [
                .unsafeFlags(
                    ["-Osize", "-Xfrontend", "-internalize-at-link"],
                    .when(configuration: .release)
                ),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Security"),
            ]
        ),
        .testTarget(
            name: "BDKWalletCoreTests",
            dependencies: [
                "BitcoinDevKit",
                .product(name: "WalletCore", package: "WalletCore"),
            ],
            path: "Tests/BDKWalletCoreTests"
        ),
    ]
)
SWIFT
fi

echo "Built $PKG_DIR/bdkFFI.xcframework successfully."
