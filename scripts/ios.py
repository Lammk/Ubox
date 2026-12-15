import json, shutil, tarfile, zipfile, plistlib, tempfile
from common import *
import engine, rootfs

identifier = os.getenv('UBOX_ID','com.kuzei.ubox')
shell = KD/'ios-app/KuDroidShell'
work = CACHE/'ios'
work.mkdir(exist_ok=True)
headers = shell/'JITSupport/include'
notifications = shell/'JITNotifications/include'
framework = RUNNER/'deps/StikJIT/StikJIT.xcframework/ios-arm64/StikJIT.framework'
info = json.loads((DARWIN/'swift-sdk.json').read_text())['targetTriples']['arm64-apple-ios']
resources = DARWIN/info['swiftResourcesPath']
clangrt = next((resources.parent/'clang').glob('*/lib/darwin/libclang_rt.ios.a'))

def pairing():
    if os.getenv('UBOX_PAIRING'): return Path(os.environ['UBOX_PAIRING'])
    src = work/'pairing'
    shutil.copytree(KD/'src/ios-pairing',src,dirs_exist_ok=True,ignore=shutil.ignore_patterns('target','.git'))
    run(Path.home()/'.cargo/bin/cargo','build','--release','--locked','-j2','--target','aarch64-apple-ios',cwd=src,timeout=1200,
        env=dict(os.environ,SDKROOT=str(SDK),IPHONEOS_DEPLOYMENT_TARGET='15.0',CC_aarch64_apple_ios='clang',
             AR_aarch64_apple_ios='llvm-ar',CFLAGS_aarch64_apple_ios=f'--target=arm64-apple-ios15.0 -isysroot {SDK}'))
    return src/'target/aarch64-apple-ios/release/libkudroid_pairing.a'

def swift(name,version,target,*args):
    obj = work/(name+'.swift.o')
    objects = [p for p in args if str(p).endswith(('.o','.a'))]
    src = [p for p in args if p not in objects]
    run('swiftc','-parse-as-library','-emit-object','-swift-version','5','-module-name',name,'-target',f'arm64-apple-ios{version}',
        '-module-cache-path',work/'modules','-sdk',SDK,'-resource-dir',resources,'-I',DARWIN/info['includeSearchPaths'][0],'-L',DARWIN/info['librarySearchPaths'][0],
        '-tools-directory',DARWIN/'toolset/bin','-use-ld=lld','-Xfrontend','-enable-cross-import-overlays',
        '-framework','Foundation','-I',notifications,'-I',headers,'-I',ROOT/'runtime','-O','-whole-module-optimization',
        shell/'JITProtocol/JITMessages.swift',*src,'-o',obj,timeout=800)
    links = ['-e','_NSExtensionMain','-F',framework.parent,'-framework','StikJIT','-rpath','@executable_path/../../Frameworks'] if name=='UboxJIT' else [
        '-lc++','-lsqlite3','-lz','-lresolv','-framework','Security','-framework','UIKit','-framework','WebKit','-framework','AVFoundation','-framework','SystemConfiguration','-rpath','@executable_path/Frameworks']
    run(DARWIN/'toolset/bin/orig/ld64.lld','-arch','arm64','-platform_version','ios',version,'27.1','-syslibroot',SDK,
        '-L',resources/'iphoneos','-L',SDK/'usr/lib/swift','-L',DARWIN/info['librarySearchPaths'][0],'-rpath','/usr/lib/swift',
        '-framework','Foundation','-lSystem','-lobjc','-lswiftCore','-dead_strip',obj,*objects,*links,clangrt,'-o',target/name)

def plist(target,name,kind,ident,version,**extra):
    (target/'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleName=name,CFBundleExecutable=name,CFBundleIdentifier=ident,
        CFBundleSupportedPlatforms=['iPhoneOS'],CFBundleInfoDictionaryVersion='6.0',CFBundlePackageType=kind,
        MinimumOSVersion=version,CFBundleShortVersionString='1.0',CFBundleVersion='1',CFBundleDevelopmentRegion='en',**extra)))

def helper(app):
    plugin = app/'PlugIns/UboxJIT.appex'
    plugin.mkdir(parents=True)
    source = (shell/'JITHelper/JITService.swift').read_text()
    (work/'Helper.swift').write_text(source)
    # The built-in self-pair flow uses the project's standalone bootstrap.
    # StikDebug keeps its separate universal.js entry point on iOS 26/27.
    shutil.copy(shell/'JITHelper/jit-bootstrap.js',plugin/'jit-bootstrap.js')
    shutil.copy(framework/'universal.js',plugin/'universal.js')
    ext = plistlib.loads((shell/'JITHelper/Info.plist').read_bytes())['NSExtension']
    plist(plugin,'UboxJIT','XPC!',identifier+'.JITHelper','26.0',CFBundleDisplayName='Ubox JIT',NSExtension=ext,UIDeviceFamily=[1,2])
    dest = app/'Frameworks/StikJIT.framework'
    dest.mkdir(parents=True)
    shutil.copy(framework/'StikJIT',dest)
    plist(dest,'StikJIT','FMWK','org.stikdebug.StikJIT','17.4')
    run('clang','-target','arm64-apple-ios26.0','-isysroot',SDK,'-I',notifications,'-c',shell/'JITNotifications/JITNotifications.c','-o',work/'notify.o')
    swift('UboxJIT','26.0',plugin,'-application-extension','-F',framework.parent,'-framework','StikJIT','-Xlinker','-e',
          '-Xlinker','_NSExtensionMain','-Xlinker','-rpath','-Xlinker','@executable_path/../../Frameworks',work/'Helper.swift',work/'notify.o')

def main_binary(app,archive):
    flags,out,lib = engine.build(True)
    bridge = (shell/'JITSupport/JITBridge.mm').read_text().replace('#include "kudroid/ExecMemory.h"','').replace('kudroid::ExecMemory::TxmPresent()', 'true')
    (work/'Extension.mm').write_text(bridge)
    setup = (shell/'JITSetup.swift').read_text().split('@available(iOS 26.0, *)\nstruct JITSetupView:')[0]
    setup = setup.replace('StandaloneConfiguration.isStandalone','false').replace('KuDroidJITHelper.appex','UboxJIT.appex')
    setup = setup.replace('import JITSupport','').replace('.documentDirectory','.applicationSupportDirectory').replace('com.kudroid.shell',identifier)
    setup = setup.replace('IOSDiagnostics.shared.applicationPhase("jit-helper-" + phase.rawValue)','')
    setup = setup.replace('External debugger','Debugger')
    (work/'Setup.swift').write_text(setup)
    run('clang','-target','arm64-apple-ios15.0','-isysroot',SDK,'-I',notifications,'-c',shell/'JITNotifications/JITNotifications.c','-o',work/'notify-main.o')
    objects=[work/'notify-main.o']
    for src in (ROOT/'runtime/pty.c',ROOT/'runtime/install.c',ROOT/'ios/flags.m',work/'Extension.mm'):
        obj = out/(src.name+'.o')
        opts = flags if src.suffix=='.c' else ['-target','arm64-apple-ios15.0','-isysroot',SDK,'-fobjc-arc','-I',ROOT/'runtime']
        run('clang',*opts,'-I',headers,'-c',src,'-o',obj)
        objects.append(obj)
    swift('ubox','15.0',app,'-import-objc-header',ROOT/'ios/bridge.h',*sorted((ROOT/'ios').glob('*.swift')),
          work/'Setup.swift',shell/'JITStartup.swift',shell/'JITReadiness.swift',shell/'PairingNotifications.swift',
          *objects,lib,archive,'-framework','Security','-framework','UIKit','-framework','WebKit','-framework','AVFoundation',
          '-framework','SystemConfiguration','-lc++','-lsqlite3','-lz','-lresolv','-Xlinker','-dead_strip',
          '-Xlinker','-rpath','-Xlinker','@executable_path/Frameworks')
    plist(app,'ubox','APPL',identifier,'15.0',CFBundleDisplayName='Ubox',UIDeviceFamily=[1,2],UILaunchScreen={},
          CFBundleIcons={'CFBundlePrimaryIcon':{'CFBundleIconFiles':['AppIcon60x60']}},
          **{'CFBundleIcons~ipad':{'CFBundlePrimaryIcon':{'CFBundleIconFiles':['AppIcon76x76','AppIcon83.5x83.5']}}},
          UIFileSharingEnabled=True,LSSupportsOpeningDocumentsInPlace=True,UIBackgroundModes=['audio'],
          LSRequiresIPhoneOS=True,UIRequiredDeviceCapabilities=['arm64'],UIUserInterfaceStyle='Dark',
          UISupportedInterfaceOrientations=['UIInterfaceOrientation'+s for s in ('Portrait','PortraitUpsideDown','LandscapeLeft','LandscapeRight')],
          NSBonjourServices=['_remotepairing-pairable-host._tcp'],NSLocalNetworkUsageDescription='Connect to your own device to enable JIT.',
          LSApplicationQueriesSchemes=['stikdebug','localdevvpn'],BGTaskSchedulerPermittedIdentifiers=[identifier+'.pairing.session'],
          CFBundleURLTypes=[dict(CFBundleURLName='JIT Setup',CFBundleURLSchemes=['ubox-jit-'+identifier.replace('.','-')])])

def assets(app):
    for icon in (ROOT/'ios/AppIcon').glob('*.png'):
        shutil.copy(icon,app/icon.name)
    web = app/'Web'
    shutil.copytree(ROOT/'web',web)
    for dest,url,sha,files in [('xterm','xterm/-/xterm-6.0.0.tgz','908e66e04af6c8dc6b00dd3b54de088e2e81e5ed866284fd6c2fb3c2d1c7a3f6',['lib/xterm.js','css/xterm.css']),
          ('fit','addon-fit/-/addon-fit-0.11.0.tgz','26003b4517a132b64e4ff228fd88a5fda3fff5e606c76093f6dcff772e9ecec0',['lib/addon-fit.js']),
          ('web-links','addon-web-links/-/addon-web-links-0.12.0.tgz','bf463cfff1af4bb1903509830c62ed06bcd0589039f15ea5fba71d7bae5a86da',['lib/addon-web-links.js'])]:
        with tarfile.open(download(CACHE/(dest+'.tgz'),'https://registry.npmjs.org/@xterm/'+url,sha)) as tar:
            for file in files+['LICENSE']:
                name=Path(file).name if file!='LICENSE' else dest+'-LICENSE.txt'
                (web/name).write_bytes(tar.extractfile('package/'+file).read())
    shutil.copy(rootfs.build(),app)
    notices=app/'Licenses'
    notices.mkdir()
    for file,name in [(KD/'LICENSE','Kudroid.txt'),(BLINK/'LICENSE','Blink.txt'),(RUNNER/'LICENSE.md','LinuxRunner.txt'),
                      (RUNNER/'LICENSE.IOS','iSH-iOS.txt'),(RUNNER/'licenses/GPL-3.0.txt','GPL-3.0.txt'),(RUNNER/'deps/StikJIT/LICENSE','StikJIT.txt')]:
        shutil.copy(file,notices/name)
    notice=(shell/'Resources/licenses/JIT-NOTICES.txt').read_text().splitlines()
    (notices/'JIT.txt').write_text('\n'.join(notice[:2]+notice[3:]))

def package():
    runner()
    archive=pairing()
    assert archive.exists()
    dist=ROOT/'dist'
    dist.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        app=Path(tmp)/'Payload/ubox.app'
        app.mkdir(parents=True)
        helper(app)
        main_binary(app,archive)
        assets(app)
        with zipfile.ZipFile(work/'ubox.ipa','w',zipfile.ZIP_DEFLATED,compresslevel=3) as z:
            for item in sorted(app.rglob('*')):
                if item.is_file(): z.write(item,item.relative_to(tmp),compress_type=zipfile.ZIP_STORED if item.suffix=='.ubz' else zipfile.ZIP_DEFLATED)
    shutil.copy(work/'ubox.ipa',dist)
    print(dist/'ubox.ipa')

if __name__=='__main__': package()
