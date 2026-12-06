"""Test NBD STARTTLS, resize and multi-connection with independent peers."""

import os
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

OPTION = 0x49484156454F5054
REPLY = 0x0003E889045565A9
SIMPLE = 0x67446698


def run(*args, expected=True):
    result = subprocess.run([str(x) for x in args], capture_output=True, timeout=15)
    if (result.returncode == 0) != expected:
        raise AssertionError(result.stdout.decode(errors="replace") + result.stderr.decode(errors="replace"))
    return result


def keys(root):
    ca = root / "ca-cert.pem"
    key = root / "server-key.pem"
    cert = root / "server-cert.pem"
    ca_key = root / "ca-key.pem"
    csr = root / "server.csr"
    extensions = root / "extensions.cnf"
    extensions.write_text("subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n")
    run("openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "2",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign",
        "-subj", "/CN=MoonNBD test CA", "-keyout", ca_key, "-out", ca)
    run("openssl", "req", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=localhost",
        "-keyout", key, "-out", csr)
    run("openssl", "x509", "-req", "-in", csr, "-CA", ca, "-CAkey", ca_key,
        "-CAcreateserial", "-extfile", extensions, "-days", "2", "-out", cert)
    os.chmod(key, 0o600)
    return ca, key, cert


def start(command):
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    process = subprocess.Popen([str(x) for x in command(port)], stdout=subprocess.DEVNULL)
    for _ in range(60):
        if process.poll() is not None:
            raise RuntimeError("NBD child exited during startup")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return process, port
        except OSError:
            time.sleep(0.05)
    stop(process)
    raise TimeoutError("NBD server did not listen")


def stop(process):
    process.terminate()
    try:
        process.wait(timeout=3)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def read_exact(sock, n):
    data = bytearray()
    while len(data) < n:
        block = sock.recv(n - len(data))
        if not block:
            raise EOFError("short NBD reply")
        data += block
    return bytes(data)


def greet(port):
    peer = socket.create_connection(("127.0.0.1", port), timeout=5)
    assert read_exact(peer, 18) == b"NBDMAGICIHAVEOPT\x00\x03"
    peer.sendall(struct.pack(">I", 3))
    return peer


def option(peer, code, payload=b""):
    peer.sendall(struct.pack(">QII", OPTION, code, len(payload)) + payload)


def open_secure(port, ca):
    sock = greet(port)
    try:
        option(sock, 5)
        assert struct.unpack(">QIII", read_exact(sock, 20)) == (REPLY, 5, 1, 0)
        context = ssl.create_default_context(cafile=ca)
        context.verify_flags |= ssl.VERIFY_X509_STRICT
        tls = context.wrap_socket(sock, server_hostname="localhost")
    except Exception:
        sock.close()
        raise
    try:
        option(tls, 1)
        size, flags = struct.unpack(">QH", read_exact(tls, 10))
        return tls, size, flags
    except Exception:
        tls.close()
        raise


def request(peer, command, offset=0, length=0, payload=b"", cookie=65, expected=0):
    peer.sendall(struct.pack(">IHHQQI", 0x25609513, 0, command, cookie, offset, length) + payload)
    if command == 2:
        return b""
    assert struct.unpack(">IIQ", read_exact(peer, 16)) == (SIMPLE, expected, cookie)
    return read_exact(peer, length) if command == 0 and expected == 0 else b""


def test_client(cli, root, ca, path):
    process, port = start(lambda port: [
        "qemu-nbd", "--persistent", "--shared=4", "--read-only", "--format=raw",
        "--bind=127.0.0.1", "--port", port, "--object",
        f"tls-creds-x509,id=creds,endpoint=server,dir={root},verify-peer=off",
        "--tls-creds=creds", path,
    ])
    try:
        target = root / "client.bin"
        run(cli, "read", "127.0.0.1", port, 0, 512, target, "--tls-ca", ca, "--tls-name", "localhost")
        assert target.read_bytes() == b"A" * 512
        rejected = root / "rejected.bin"
        bad_name = run(cli, "read", "127.0.0.1", port, 0, 512, rejected,
                       "--tls-ca", ca, "--tls-name", "wrong.invalid", expected=False)
        assert not rejected.exists() and bad_name.stderr
        run(cli, "info", "127.0.0.1", port, expected=False)
    finally:
        stop(process)


def test_server(cli, path, ca, cert, key):
    process, port = start(lambda port: [
        cli, "serve", path, port, "--write", "--max-size", "4096",
        "--tls-cert", cert, "--tls-key", key,
    ])
    try:
        with greet(port) as plain:
            option(plain, 3)
            assert struct.unpack(">QIII", read_exact(plain, 20)) == (REPLY, 3, 0x80000005, 0)
        first, old_size, flags = open_secure(port, ca)
        second, second_size, second_flags = open_secure(port, ca)
        with first, second:
            assert old_size == second_size == 1024
            for capability in (4, 256, 512):
                assert flags & capability and second_flags & capability
            request(first, 1, 0, 512, b"B" * 512)
            request(first, 3)
            assert request(second, 0, 0, 512) == b"B" * 512
            request(second, 1, 512, 512, b"C" * 512)
            request(second, 3)
            assert request(first, 0, 512, 512) == b"C" * 512
            request(first, 8, 2048)
            assert request(second, 0, 1024, 1024) == bytes(1024)
            request(second, 8, 1024, expected=1)
            request(second, 8, 8192, expected=28)
            assert request(first, 0, 0, 1024) == b"B" * 512 + b"C" * 512
        reconnected, size, _ = open_secure(port, ca)
        with reconnected:
            assert size == 2048
        resized = run(cli, "resize", "127.0.0.1", port, "3072", "--tls-ca", ca, "--tls-name", "localhost")
        assert b"size=3072" in resized.stdout
        assert path.read_bytes() == b"B" * 512 + b"C" * 512 + bytes(2048)
        run("qemu-io", "--object",
            f"tls-creds-x509,id=creds,endpoint=client,dir={ca.parent}",
            "--image-opts", "-r",
            "-c", "read -P 0x42 0 512", "-c", "read -P 0x43 512 512",
            "-c", "read -P 0 1024 2048",
            f"driver=nbd,server.type=inet,server.host=127.0.0.1,server.port={port},tls-creds=creds")
    finally:
        stop(process)


def main():
    cli = Path(sys.argv[1] if len(sys.argv) > 1 else "_build/native/debug/build/cmd/nbd/nbd.exe").resolve()
    assert cli.is_file(), cli
    assert all(shutil.which(tool) for tool in ("qemu-nbd", "qemu-io", "openssl"))
    with tempfile.TemporaryDirectory(prefix="moon-nbd-starttls-") as temp:
        root = Path(temp)
        ca, key, cert = keys(root)
        image = root / "disk.raw"
        image.write_bytes(b"A" * 1024)
        test_client(cli, root, ca, image)
        test_server(cli, image, ca, cert, key)
    print("QEMU STARTTLS in both directions, growth, and multi-connection FLUSH visibility passed")


if __name__ == "__main__":
    main()
