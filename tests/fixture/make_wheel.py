"""Build a tiny pure-Python wheel offline: make_wheel.py OUTDIR NAME VERSION [REQUIRES...]."""
import base64, hashlib, os, sys, zipfile

out, name, version = sys.argv[1:4]
requires = "".join("Requires-Dist: %s\n" % r for r in sys.argv[4:])
mod = name.replace("-", "_")
dist = "%s-%s" % (mod, version)
# pyb-demo also carries what the module-wrapper tests read.
DEMO = '''
import asyncio

def set_value(v):
    global VALUE
    VALUE = v

def add(a, b=10, *, scale=1):
    """Add a and b, times scale."""
    return (a + b) * scale

def join_all(*parts, sep='-'):
    return sep.join(parts)

def minus(a, b=2, /):
    return a - b

def options(a, **kw):
    return sorted(kw)

def getTotalCount(maxItems=3):
    return maxItems

class Greeter:
    """Greets someone."""
    def __init__(self, name, punct='!'):
        self.name = name
        self.punct = punct
    def greet(self):
        return 'hello ' + self.name + self.punct

async def slow_add(a, b):
    """Add after a short sleep."""
    await asyncio.sleep(0.01)
    return a + b

def _hidden():
    return 0
'''
demo = name == "pyb-demo"
files = {
    "%s/__init__.py" % mod: "VALUE = %r\n" % name + (DEMO if demo else ""),
    **({"%s/sub.py" % mod: "def triple(x):\n    return 3 * x\n"} if demo else {}),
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
