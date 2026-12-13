"""Single-user ephemeral 127.0.0.1 fixture. No contact with actual devices.
Protocol reference: janten/dpt-rp1-py (MIT, Jan-Gerd Tenberge); independent
loopback implementation. DH modulus derived from RFC 3526 §3 formula.
"""

import hashlib
import hmac
import io
import ipaddress
import json
import secrets
import ssl
import tempfile
import threading
import uuid
from base64 import b64decode, b64encode
from datetime import datetime, timedelta, timezone
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from socketserver import TCPServer
from urllib.parse import unquote_plus, urlsplit

from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, padding
from cryptography.hazmat.primitives import serialization as ser
from cryptography.hazmat.primitives.asymmetric import padding as rsaPad
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from PIL import Image, ImageDraw
from reportlab.pdfgen.canvas import Canvas

HOST = "127.0.0.1"
PIN = b"1234"
INFO = dict(serial_number="MOCK-DPT-001", model_name="DPT-RP1", device_name="Loopback Paper")
P = int(
    "ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74020bbea63b139b22514a08798e3404ddef9519b3cd3a431b302b0a6df25f14374fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7edee386bfb5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf0598da48361c55d39a69163fa8fd24cf5f83655d23dca3ad961c62f356208552bb9ed529077096966d670c354e4abc9804f1746c08ca18217c32905e462e36ce3be39e772c180e86039b2783a2ec07a28fb5c55df06f4c52c9de2bcbf6955817183995497cea956ae515d2261898fa051015728e5a8aacaa68ffffffffffffffff",
    16,
)


class Problem(Exception):
    pass


def check(condition, status=403):
    if not condition:
        raise Problem(status)


def random_bytes(n=16):
    return secrets.token_bytes(n)


def enc(b):
    return b64encode(b).decode("ascii")


def dec(s):
    return b64decode(s, validate=True)


def digest(k, b):
    return hmac.digest(k, b, "sha256")


def match(a, b):
    check(hmac.compare_digest(a, b))


def tag(msg, k, prev):
    return msg + digest(k, prev + msg)


def wrapped(auth, key, data):
    iv = random_bytes()
    pad = padding.PKCS7(128).padder()
    data = pad.update(data + digest(auth, data)[:8]) + pad.finalize()
    op = Cipher(algorithms.AES(key), modes.CBC(iv)).encryptor()
    return op.update(data) + op.finalize() + iv


def unwrapped(auth, key, blob):
    check(len(blob) >= 32 and len(blob) % 16 == 0)
    op = Cipher(algorithms.AES(key), modes.CBC(blob[-16:])).decryptor()
    pad = padding.PKCS7(128).unpadder()
    data = pad.update(op.update(blob[:-16]) + op.finalize()) + pad.finalize()
    match(digest(auth, data[:-8])[:8], data[-8:])
    return data[:-8]


class Pairing:
    def __init__(self):
        # Alternate 257- and 256-byte Java integer representations.
        global pair_count
        pair_count += 1
        while True:
            self.priv = secrets.randbits(256)
            g = pow(2, self.priv, P)
            n = (g.bit_length() + 8) // 8
            if n == 256 + pair_count % 2:
                break
        self.yb = g.to_bytes(n, "big")
        self.n1 = random_bytes()
        self.mac = bytes.fromhex("020000000001")
        self.stage = 1

    def start(self):
        self.previous = self.n1 + self.mac + self.yb
        return dict(a=enc(self.n1), b=enc(self.mac), c=enc(self.yb))

    def verify(self, fields, value, stage):
        check(self.stage == stage)
        check(set(fields) == set(value + "e"))
        msg = b"".join(dec(fields[k]) for k in value)
        match(dec(fields["a"]), self.n1)
        match(tag(msg, self.auth, self.previous), msg + dec(fields["e"]))
        self.previous = msg + dec(fields["e"])
        self.stage += 2

    def reply(self, payload, field):
        self.previous = tag(self.n2 + payload, self.auth, self.previous)
        return {"a": enc(self.n2), field: enc(payload), "e": enc(self.previous[-32:])}

    def handshake(self, fields):
        self.n2 = dec(fields["b"])
        self.ya = dec(fields["d"])
        match(dec(fields["c"]), self.mac)
        check(len(self.n2) == 16 and len(self.ya) == 257 and self.ya[0] == 0)
        gy = int.from_bytes(self.ya, "big")
        check(1 < gy < P - 1 and pow(gy, (P - 1) // 2, P) == 1)
        z = pow(gy, self.priv, P).to_bytes(256, "big")
        keys = hashlib.pbkdf2_hmac("sha256", z, self.n1 + self.mac + self.n2, 10000, 48)
        self.auth = keys[:32]
        self.wrap = keys[32:]
        self.verify(fields, "abcd", 1)
        self.commit = digest(self.auth, PIN) + self.yb + self.ya
        self.es = random_bytes()
        return self.reply(digest(self.auth, self.es + self.commit), "b")

    def certificate(self, fields):
        self.verify(fields, "abd", 3)
        rs = unwrapped(self.auth, self.wrap, dec(fields["d"]))
        check(len(rs) == 16)
        match(digest(self.auth, rs + self.commit), dec(fields["b"]))
        return self.reply(wrapped(self.auth, self.wrap, self.es + ca_pem), "d")

    def register(self, fields):
        self.verify(fields, "ad", 5)
        payload = unwrapped(self.auth, self.wrap, dec(fields["d"]))
        uid = str(uuid.UUID(payload[:36].decode()))
        check(payload[36:].startswith(b"-----BEGIN PUBLIC KEY-----"))
        key = ser.load_pem_public_key(payload[36:])
        check(isinstance(key, rsa.RSAPublicKey) and key.key_size == 2048)
        clients[uid] = key
        return {}


def make_tls():
    now = datetime.now(timezone.utc)

    def cert(subject, issuer=None, signer=None):
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, subject)])
        ca = issuer is None
        item = (
            x509.CertificateBuilder()
            .subject_name(name)
            .issuer_name(name if ca else issuer.subject)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(days=1))
            .not_valid_after(now + timedelta(days=30))
            .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True)
            .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), False)
            .add_extension(
                x509.AuthorityKeyIdentifier.from_issuer_public_key((signer or key).public_key()), False
            )
            .add_extension(x509.KeyUsage(True, False, not ca, False, False, ca, ca, None, None), True)
        )
        if not ca:
            item = item.add_extension(
                x509.ExtendedKeyUsage([x509.ExtendedKeyUsageOID.SERVER_AUTH]), False
            ).add_extension(
                x509.SubjectAlternativeName(
                    [x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address(HOST))]
                ),
                False,
            )
        return item.sign(signer or key, hashes.SHA256()), key

    ca, secret = cert("Ephemeral PaperDesk test root")
    leaf, key = cert("localhost", ca, secret)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    with tempfile.TemporaryDirectory() as work:
        chain = Path(work) / "chain.pem"
        chain.write_bytes(
            leaf.public_bytes(ser.Encoding.PEM)
            + ca.public_bytes(ser.Encoding.PEM)
            + key.private_bytes(ser.Encoding.PEM, ser.PrivateFormat.PKCS8, ser.NoEncryption())
        )
        ctx.load_cert_chain(chain)
    return ctx, ca.public_bytes(ser.Encoding.PEM)


def pdf(note="Saved ink test note"):
    buf = io.BytesIO()
    c = Canvas(buf, pagesize=(595, 842), invariant=True)
    c.drawString(50, 780, "PaperDesk loopback document")
    c.textAnnotation(note, Rect=(50, 700, 80, 730))
    c.showPage()
    c.save()
    return buf.getvalue()


def screenshot(fmt):
    global frame
    frame += 1
    im = Image.new("RGB", (700, 930), "white")
    g = ImageDraw.Draw(im)
    g.rectangle((25, 25, 675, 905), outline="black", width=3)
    g.text((50, 100), "PaperDesk", fill="black", font_size=60)
    g.text((50, 200), f"Loopback frame {frame}", fill="black", font_size=38)
    g.line((50, 520, 50 + frame * 10 % 580, 360), fill="black", width=4)
    data = io.BytesIO()
    im.save(data, format=fmt)
    return data.getvalue()


def stamp():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def add(key, path, folder, parent):
    item = dict(
        entry_id=key,
        entry_path=path,
        entry_type="folder" if folder else "document",
        parent_folder_id=parent,
        modified_date=stamp(),
        created_date=stamp(),
    )
    item["folder_name" if folder else "file_name"] = path.rsplit("/", 1)[-1]
    if not folder:
        item["file_size"] = len(files.get(key, b""))
    entries[key] = item
    return item


entries = {}
clients = {}
sessions = set()
nonces = {}
frame = 0
files = {"pdf": pdf()}
add("root", "Document", True, None)
add("notes", "Document/Notes", True, "root")
add("pdf", "Document/Notes/sample.pdf", False, "notes")
pending = None
pair_count = 0
lock = threading.RLock()


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, value={}, code=200, fmt="application/json", cookie=None):
        data = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Type", fmt)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        if cookie:
            self.send_header("Set-Cookie", f"Credentials={cookie}; Path=/; Secure; HttpOnly")
        self.end_headers()
        self.wfile.write(data)
        print(self.command, self.route, code, flush=True)

    def handle_request(self):
        self.route = "unknown"
        try:
            n = int(self.headers.get("Content-Length", "0"))
            check(0 <= n <= 64 * 1024 * 1024, 413)
            raw = self.rfile.read(n)
            query = urlsplit(self.path)
            path = query.path
            self.route = "/" + path.split("/")[1]
            body = json.loads(raw) if raw and raw.lstrip().startswith(b"{") else {}
            with lock:
                if self.server.server_port == 8080:
                    self.pair(path, body)
                else:
                    self.secure(path, query.query, body, raw)
        except (ValueError, TypeError, KeyError, InvalidSignature, UnicodeError, Problem) as e:
            self.reply(
                dict(message="Fixture rejected request"), e.args[0] if isinstance(e, Problem) else 403
            )

    do_PUT = do_GET = do_POST = do_DELETE = handle_request

    def pair(self, path, data):
        global pending
        cmd = self.command
        if cmd == "GET" and path == "/api_version":
            return self.reply(dict(value="1.4"))
        if cmd == "GET" and path == "/register/information":
            return self.reply(INFO)
        if cmd == "PUT" and path == "/register/cleanup":
            pending = None
            return self.reply()
        check(cmd == "POST", 405)
        if path == "/register/pin":
            pending = Pairing()
            return self.reply(pending.start())
        check(pending is not None, 409)
        if path == "/register/hash":
            return self.reply(pending.handshake(data))
        if path == "/register/ca":
            return self.reply(pending.certificate(data))
        if path == "/register":
            return self.reply(pending.register(data))
        raise Problem(404)

    def secure(self, path, query, body, raw):
        cmd = self.command
        if cmd == "GET" and path.startswith("/auth/nonce/"):
            uid = path.split("/")[-1]
            check(uid in clients)
            nonces[uid] = enc(random_bytes(32))
            return self.reply(dict(nonce=nonces[uid]))
        if cmd == "PUT" and path == "/auth":
            uid = body["client_id"]
            clients[uid].verify(
                dec(body["nonce_signed"]), nonces.pop(uid).encode(), rsaPad.PKCS1v15(), hashes.SHA256()
            )
            cookie = secrets.token_hex(24)
            # Model a reader that expires the previous session on a fresh sign-in.
            sessions.clear()
            sessions.add(cookie)
            return self.reply(cookie=cookie)
        check(
            any("Credentials=" + t in self.headers.get("Cookie", "").split("; ") for t in sessions), 401
        )
        if cmd == "GET":
            if path == "/register/information":
                return self.reply(INFO)
            if path == "/ping":
                return self.reply()
            if path == "/system/status/storage":
                return self.reply(dict(total=1073741824, available=536870912))
            if path == "/system/status/battery":
                return self.reply(dict(level=90, status="discharging"))
            if path == "/system/controls/screen_shot":
                return self.reply(screenshot("PNG"), fmt="image/png")
            if path == "/system/controls/screen_shot2":
                return self.reply(screenshot("JPEG"), fmt="image/jpeg")
            if path.startswith("/resolve/entry/path/"):
                full = unquote_plus(path[len("/resolve/entry/path/") :])
                for e in entries.values():
                    if e["entry_path"] == full:
                        return self.reply(e)
                raise Problem(404)
            if path == "/documents2":
                check("entry_type=all" in query, 400)
                return self.reply(dict(entry_list=list(entries.values()), count=len(entries)))
            if path.startswith("/folders/") and path.endswith(("/entries", "/entries2")):
                parent = path.split("/")[2]
                check(parent in entries, 404)
                sub = [item for item in entries.values() if item["parent_folder_id"] == parent]
                return self.reply(dict(entry_list=sub, count=len(sub)))
        if cmd == "DELETE" and path.startswith(("/folders/", "/documents/")):
            _, kind, key = path.split("/")
            check(key in entries, 404)
            check(key not in {"root", "notes", "pdf"}, 403)
            target = entries[key]
            check(target["entry_type"] == ("folder" if kind == "folders" else "document"), 409)
            prefix = target["entry_path"] + "/"
            for child, item in list(entries.items()):
                if child == key or item["entry_path"].startswith(prefix):
                    entries.pop(child)
                    files.pop(child, None)
            return self.reply()
        if cmd == "POST" and path in ("/folders2", "/documents2"):
            folder = path == "/folders2"
            name = body["folder_name" if folder else "file_name"]
            parent = body["parent_folder_id"]
            check(parent in entries and entries[parent]["entry_type"] == "folder", 404)
            check(name not in ("", ".", "..") and "/" not in name, 400)
            dest = entries[parent]["entry_path"] + "/" + name
            check(not any(v["entry_path"] == dest for v in entries.values()), 409)
            key = str(uuid.uuid4())
            add(key, dest, folder, parent)
            return self.reply({"folder_id" if folder else "document_id": key}, 201)
        if cmd == "PUT" and path == "/viewer/controls/open2":
            check(body["document_id"] in files and body["page"] >= 1, 400)
            # Simulate a pen edit made after the Mac preview was opened.
            # Keep the length and modification stamp unchanged.
            if body["document_id"] == "pdf":
                files["pdf"] = pdf("Fresh ink test note")
            return self.reply()
        if path.startswith("/documents/") and path.endswith("/file"):
            key = path.split("/")[2]
            if cmd == "GET" and key == "declared-large":
                self.send_response(200)
                self.send_header("Content-Length", "300000001")
                self.send_header("Content-Type", "application/pdf")
                self.end_headers()
                # Offer only a small prefix, then wait for the client to cancel.
                self.wfile.write(files["pdf"])
                self.connection.settimeout(3)
                try:
                    self.connection.recv(1)
                except OSError:
                    pass
                return
            if cmd == "GET" and key == "partial":
                return self.reply(files["pdf"], code=206, fmt="application/pdf")
            check(key in entries and entries[key]["entry_type"] == "document", 404)
            if cmd == "GET":
                check(key in files, 404)
                return self.reply(files[key], fmt="application/pdf")
            if cmd == "PUT":
                # Only documents created by the test client support in-place updates.
                check(key != "pdf", 409)
                msg = BytesParser(policy=default).parsebytes(
                    b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + raw
                )
                check(msg.get_content_type() == "multipart/form-data", 400)
                parts = list(msg.iter_parts())
                check(
                    len(parts) == 1
                    and parts[0].get_param("name", header="Content-Disposition") == "file"
                    and parts[0].get_filename(),
                    400,
                )
                payload = parts[0].get_payload(decode=True)
                check(payload.startswith(b"%PDF-"), 400)
                files[key] = payload
                entries[key].update(file_size=len(payload), modified_date=stamp())
                return self.reply()
        raise Problem(404)


class LoopbackServer(ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer normally performs reverse DNS on bind. The fixture only
        # needs a numeric loopback address, even on runners without DNS.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address


if __name__ == "__main__":
    print("Generating ephemeral test certificates", flush=True)
    context, ca_pem = make_tls()
    with (
        LoopbackServer((HOST, 8080), Fixture) as http,
        LoopbackServer((HOST, 8443), Fixture) as https,
    ):
        https.socket = context.wrap_socket(https.socket, server_side=True)
        threading.Thread(target=http.serve_forever, daemon=True).start()
        print("Ready on 127.0.0.1:8080 + 8443", flush=True)
        try:
            https.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            http.shutdown()
