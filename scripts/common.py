from pathlib import Path
import hashlib, os, subprocess

ROOT = Path(__file__).resolve().parents[1]
CACHE = Path(os.environ.get('UBOX_CACHE', Path.home()/'.cache/ubox')).resolve()
CACHE.mkdir(parents=True, exist_ok=True)
RUNNER = CACHE/'runner'
BLINK = CACHE/'blink'
DARWIN = Path(os.environ.get('DARWIN_SDK', Path.home()/'.swiftpm/swift-sdks/darwin.artifactbundle'))
SDK = DARWIN/'Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk'
KD = Path(os.environ.get('KUDROID', '/mnt/c/Users/Retoshi Kuzei/Documents/Kudroid'))

def run(*args, cwd=CACHE, timeout=240, **kwargs):
    return subprocess.run(list(map(str,args)), check=True, cwd=cwd, timeout=timeout, **kwargs)

def download(path, url, digest):
    path.parent.mkdir(parents=True,exist_ok=True)
    if not path.exists():
        tmp = path.with_suffix('.part')
        run('curl','-fLsS','--retry','2','--max-time','180',url,'-o',tmp,timeout=550)
        tmp.replace(path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError(f'Checksum mismatch for {path}')
    return path

def checkout(path, repo, commit):
    if not path.exists():
        run('git','init','-q',path)
        run('git','remote','add','origin',f'https://github.com/{repo}.git',cwd=path)
    head = subprocess.run(['git','rev-parse','HEAD'],cwd=path, capture_output=True,timeout=10)
    if head.stdout.decode().strip() != commit:
        run('git','fetch','--depth=1','origin',commit,cwd=path)
        run('git','checkout','--detach',commit,cwd=path)

def runner():
    checkout(RUNNER,'mxhm11cr/LinuxRunner','f97a5264a55344002222c26d5fa8732aac3c6f6c')
