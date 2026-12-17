"""Stage the same offline cinema engine on both native platforms. No npm install."""
import hashlib, shutil, subprocess, sys, tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
dest = Path(sys.argv[1]) / 'Cinema'
arch = sys.argv[2]
mac = sys.platform == 'darwin'
if mac and arch != 'arm64':
    raise SystemExit("Cinema macOS packaging currently requires Apple Silicon")
dest.mkdir(parents=True, exist_ok=True)
for f in (root/'shared/cinema').iterdir():
    if f.suffix in ('.mjs','.lua','.json') and not f.name.endswith('.test.mjs'):
        shutil.copy2(f, dest/f.name)

def run(*args, **opts):
    subprocess.run([str(x) for x in args], check=True, **opts)

def download(url, target, sha):
    run('curl' if mac else 'curl.exe','-fsSL','--retry','4','--max-time','240',url,'-o',target)
    if sha and hashlib.sha256(target.read_bytes()).hexdigest() != sha:
        raise RuntimeError('Digest mismatch for '+target.name)

version = 'v24.14.1'
base = f'https://nodejs.org/dist/{version}/'
name = f'node-{version}-' + ('darwin-arm64.tar.gz' if mac else f'win-{arch}.zip')
binary = 'node' if mac else 'node.exe'
players = {
 'mac': ('macos-15-arm','be1b8d2445e6880860869c080b8710dee189721f1fa4689840db6a2c10d7be69'),
 'x64': ('x86_64-w64-mingw32-full','c7d4ff6a67dd33659f71d81efa56335fea2213c7522fd67235f3abf0d9ea1dbd'),
 'arm64': ('aarch64-w64-mingw32-full','6ea73a506a9c4372b253494c84b1a58d7b2cd09bcd290e4521cddee1f74401c6')
}
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    download(base+'SHASUMS256.txt', tmp/'checksums', None)
    sha = next(line.split()[0] for line in (tmp/'checksums').read_text().splitlines() if line.endswith(' '+name))
    download(base+name, tmp/name, sha)
    prefix = name.removesuffix('.tar.gz').removesuffix('.zip')
    rel = 'bin/node' if mac else binary
    run('tar','-xf',tmp/name,'-C',tmp,prefix+'/'+rel,prefix+'/LICENSE')
    shutil.copy2(tmp/prefix/rel,dest/binary)
    shutil.copy2(tmp/prefix/'LICENSE',dest/'NODE-LICENSE')
    if mac or arch=='x64':
        run(dest/binary, '--version')
        tests = list((root/'shared/cinema').glob('*.test.mjs'))
        if tests: run(dest/binary,'--test',*tests)
    suffix,sha = players['mac' if mac else arch]
    download('https://github.com/mpv-player/mpv/releases/download/v0.42.0/mpv-v0.42.0-'+suffix+'.zip',tmp/'player.zip',sha)
    player = dest/'player'
    player.mkdir(exist_ok=True)
    if mac: run('ditto','-x','-k',tmp/'player.zip',player)
    else: run('tar','-xf',tmp/'player.zip','-C',player)
    if mac:
        for f in player.rglob('mpv.tar.gz'):
            run('tar','-xf',f,'-C',player)
            f.unlink()
        app = next(player.rglob('mpv.app'))
        run('codesign','--force','--deep','--sign','-',app)
        run('codesign','--force','--sign','-',dest/binary)
        exe = app/'Contents/MacOS/mpv'
    else:
        exe = next(player.rglob('mpv.exe'))
    (dest/'player-path.txt').write_text(exe.relative_to(dest).as_posix(),encoding='utf-8')
    if mac or arch=='x64':
        run(exe,'--no-config','--version',timeout=30)
    print("Verified Cinema runtime",binary,exe)
    if mac or arch=='x64':
        server = root/'Vendor'/('openlist/openlist' if mac else 'openlist-win/openlist.exe')
        if server.exists():
            run(dest/binary,root/'scripts/verify-cinema.mjs',dest,server,timeout=90)
