"""Build a tiny pure-Python wheel offline: make_wheel.py OUTDIR NAME VERSION [REQUIRES...]."""
import base64, hashlib, os, sys, zipfile

out, name, version = sys.argv[1:4]
requires = "".join("Requires-Dist: %s\n" % r for r in sys.argv[4:])
mod = name.replace("-", "_")
dist = "%s-%s" % (mod, version)
files = {
    "%s/__init__.py" % mod: "VALUE = %r\n" % name,
    "%s.dist-info/METADATA" % dist: "Metadata-Version: 2.1\nName: %s\nVersion: %s\n%s" % (name, version, requires),
    "%s.dist-info/WHEEL" % dist: "Wheel-Version: 1.0\nGenerator: asdf-python-tests\n"
                                 "Root-Is-Purelib: true\nTag: py3-none-any\n",
}


def digest(data):
    return "sha256=" + base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()


record = "%s.dist-info/RECORD" % dist
path = os.path.join(out, "%s-py3-none-any.whl" % dist)
with zipfile.ZipFile(path, "w") as z:
    lines = []
    for n, text in files.items():
        data = text.encode()
        z.writestr(n, data)
        lines.append("%s,%s,%d" % (n, digest(data), len(data)))
    lines.append("%s,," % record)
    z.writestr(record, "\n".join(lines) + "\n")
print(path)
