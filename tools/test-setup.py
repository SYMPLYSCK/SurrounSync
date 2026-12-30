"""Builds tools/test-setup.cs with the setup (installer/Setup.cs + the bridge's shared code) and runs it.
Uses the csc.exe that ships with Windows (.NET Framework 4). Works in a temp folder only."""
import os
import re
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CSC = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), r"Microsoft.NET\Framework64\v4.0.30319\csc.exe")

# What antivirus takes for malware stays out of the setup and the connector (GitHub #3, #7): a hidden cmd, deleting the
# download mark, keyboard polling, dumping another process, a baked-in webhook, downloading and starting an exe.
# Checked in the code, comments and their explanations left out.
BANNED = ["cmd.exe", "Zone.Identifier", "GetAsyncKeyState", "MiniDumpWriteDump", "mklink", "clip.exe", "wevtutil",
          "api/webhooks", "Release.Download(", "ping 127", "WScript"]


def code(path):
    with open(path, encoding="utf-8-sig") as f:
        src = f.read()
    return re.sub(r'@"(?:""|[^"])*"|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/',
                  lambda m: m.group(0) if m.group(0)[0] in '"@' else "", src, flags=re.S)


bad = []
for rel in ["installer/Setup.cs", "bridge/Common.cs", "bridge/Diagnose.cs", "bridge/Realms.cs", "bridge/MemLink.cs", "bridge/SurrounSyncBridge.cs"]:
    c = code(os.path.join(REPO, rel)).lower()
    bad += ["%s: %s" % (rel, b) for b in BANNED if b.lower() in c]
print(("FAIL " if bad else "ok   ") + "nothing antivirus takes for malware in the setup or the connector"
      + (" (" + ", ".join(bad) + ")" if bad else ""))

work = tempfile.mkdtemp(prefix="test-setup-")
stub = os.path.join(work, "ReportTarget.cs")
with open(stub, "w") as f:
    f.write('namespace SurrounSyncShared { static class ReportTarget { public const string Store = ""; } }\n')
exe = os.path.join(work, "test-setup.exe")
cmd = [CSC, "/nologo", "/target:exe", "/out:" + exe, "/main:SetupTest",
       "/r:System.Windows.Forms.dll", "/r:System.Drawing.dll", "/r:System.IO.Compression.dll",
       "/r:System.IO.Compression.FileSystem.dll", "/r:Microsoft.VisualBasic.dll",
       os.path.join(REPO, "tools", "test-setup.cs"), os.path.join(REPO, "installer", "Setup.cs"),
       os.path.join(REPO, "bridge", "Common.cs"), os.path.join(REPO, "bridge", "Diagnose.cs"), stub]
b = subprocess.run(cmd, capture_output=True, text=True)
if b.returncode != 0:
    print(b.stdout, b.stderr)
    print("BUILD FAILED")
    sys.exit(1)
rc = subprocess.run([exe]).returncode
sys.exit(rc or (1 if bad else 0))
