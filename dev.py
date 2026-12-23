#!/usr/bin/env python3
"""Run the native development bundle. No browser, network server, or app-wide process lookup."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from html.parser import HTMLParser
from uuid import uuid4

DEV_ID = "local.manducat.development"
NATIVE = ("native/ManduMain.swift", "native/DesktopWorld.swift", "native/Info.plist", "native/build.sh")
WEB = "web/pet.html"
POLL, DEBOUNCE, READY_TIMEOUT = 0.20, 0.45, 18


def atomic(path, data):
    # Use same-directory rename; a failed write never truncates the last good page.
    fd, name = tempfile.mkstemp(prefix="."+path.name+".", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def read_json(path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return {}


def save_json(path, data):
    atomic(path, (json.dumps(data, ensure_ascii=False, indent=2)+"\n").encode())


def stamp(path):
    try:
        s = path.stat()
        return (s.st_mtime_ns, s.st_size, s.st_ino)
    except OSError:
        return None


def safe_private_dir(path):
    if path.is_symlink():
        raise RuntimeError("Refusing symlink: "+str(path))
    path.mkdir(mode=0o700, exist_ok=True)
    if path.stat().st_uid != os.getuid():
        raise RuntimeError("Private directory not owned by this user: "+str(path))
    os.chmod(path, 0o700)


def watcher_active(lock):
    with lock.open("a+b") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        fcntl.flock(f, fcntl.LOCK_UN)
        return False


class PetPage(HTMLParser):
    def __init__(self):
        super().__init__()
        self.scripts, self.current = [], None
        self.stage = self.closed = False

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "canvas" and attrs.get("id") == "stage":
            self.stage = True
        if tag == "script" and "src" not in attrs:
            self.current = []

    def handle_data(self, data):
        if self.current is not None:
            self.current.append(data)

    def handle_endtag(self, tag):
        if tag == "script" and self.current is not None:
            self.scripts.append("".join(self.current))
            self.current = None
        if tag == "html":
            self.closed = True


def validated_web(raw):
    page = PetPage()
    page.feed(raw.decode("utf-8"))
    page.close()
    if not (page.stage and page.closed and any("window.ManduHost" in x for x in page.scripts)):
        raise ValueError("Mandu renderer incomplete (stage, host bridge, or closing HTML missing)")
    # This app is self-contained. No Node installation is required; when available
    # a parser pass catches JS typos without executing the page or starting a browser.
    node = shutil.which("node")
    if not node:
        node = next((p for p in ("/opt/homebrew/bin/node","/usr/local/bin/node") if os.access(p,os.X_OK)), None)
    if node:
        for source in page.scripts:
            check = subprocess.run([node,"--check"], input=source.encode(), capture_output=True, timeout=6)
            if check.returncode:
                raise ValueError(check.stderr.decode(errors="replace").strip()[-1600:])
    return raw


class Runner:
    def __init__(self, root, state, session):
        self.root, self.state, self.session = root, state, session
        self.gens, self.live = state/"generations", state/"live"
        for p in (self.gens,self.live):
            safe_private_dir(p)
        self.live_html = self.live/"pet.html"
        self.app = self.app_bundle = self.app_log = None
        self.last_good = None
        self.rollback = None
        self.build = self.current_build = self.build_key = None
        self.app_started = 0
        self.hook = self.page = False
        self.ready_generation = 0
        self.reload_pending = False
        self.sent_at = 0.0
        self.ready_before_reload = 0
        self.web_good = False
        self.want_stop = False
        self.phase = "starting"
        self.error = None
        self.native_handled = self.web_handled = None

    def log(self, detail):
        print(time.strftime("[%H:%M:%S]"),detail,flush=True)

    def update(self, phase=None, error=None, keep_error=False):
        if phase:
            self.phase=phase
        if not keep_error:
            self.error=error
        save_json(self.state/"state.json", {
            "session":self.session,"pid":os.getpid(),"app_pid":self.app.pid if self.app else None,
            "workspace":str(self.root),"state":self.phase,"error":self.error,
            "app_log":str(self.app_log) if self.app_log else None,"log":str(self.state/"runner.log"),
            "live_html":str(self.live_html),"bundle_id":DEV_ID,
        })

    def verify_visible_edits(self, native_key, web_key):
        if web_key == self.web_handled:
            return
        self.web_handled=web_key
        try:
            raw=validated_web((self.root/WEB).read_bytes())
            if stamp(self.root/WEB) != web_key:
                self.web_handled=None
                return
            if not self.live_html.exists() or self.live_html.read_bytes()!=raw:
                atomic(self.live_html,raw)
                self.reload_pending=self.app is not None
            self.web_good=True
            self.log("웹 저장본 검증 완료.")
            if self.error and self.phase=="web-error":
                self.update("running" if self.page else self.phase)
        except (OSError,ValueError,subprocess.SubprocessError) as e:
            self.log("웹 저장 오류: 기존 화면 유지. "+str(e))
            self.update("web-error",str(e))

    def start_build(self,key):
        # Give build.sh stable input copies and a brand-new bundle path under .dev.
        build_dir=Path(tempfile.mkdtemp(prefix="build-",dir=self.gens))
        ins=build_dir/"inputs"
        (ins/"native").mkdir(parents=True)
        (ins/"web").mkdir()
        for name in NATIVE:
            shutil.copyfile(self.root/name,ins/name)
        contents=plistlib.loads((ins/"native/Info.plist").read_bytes())
        contents["CFBundleIdentifier"]=DEV_ID
        contents["CFBundleName"]="ManduCat-Development"
        contents["CFBundleDisplayName"]="찐만두 개발"
        (ins/"native/Info.plist").write_bytes(plistlib.dumps(contents))
        shutil.copyfile(self.live_html,ins/"web/pet.html")
        icon=self.root/"package/Mandu.icns"
        if icon.is_file():
            (ins/"package").mkdir()
            shutil.copyfile(icon,ins/"package/Mandu.icns")
        target=build_dir/"ManduCat-Development.app"
        self.current_build=target
        self.build_key=key
        with (build_dir/"build.log").open("ab",buffering=0) as logfile:
            self.build=subprocess.Popen(
                ["/bin/bash",str(ins/"native/build.sh"),str(ins/"web"),str(target)],
                cwd=ins,stdin=subprocess.DEVNULL,stdout=logfile,stderr=subprocess.STDOUT,
                start_new_session=True)
        self.log("Swift 빌드 시작: "+str(build_dir/"build.log"))
        self.update("building")

    @staticmethod
    def stop_child(child, group=False):
        if child is None or child.poll() is not None:
            return
        def send(sig):
            try:
                # group=True only for the bash we spawned via start_new_session.
                if group:
                    os.killpg(child.pid,sig)
                else:
                    child.send_signal(sig)
            except ProcessLookupError:
                pass
        send(signal.SIGTERM)
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            send(signal.SIGKILL)
            child.wait(timeout=3)

    def launch(self,target):
        binary=target/"Contents/MacOS/ManduCat"
        manifest=plistlib.loads((target/"Contents/Info.plist").read_bytes())
        if manifest.get("CFBundleIdentifier")!=DEV_ID or not os.access(binary,os.X_OK):
            raise RuntimeError("Not a verified Mandu development executable")
        env=dict(os.environ,MANDU_DEV_WEB=str(self.live_html))
        self.app_log=target.parent/("app-"+uuid4().hex[:8]+".log")
        with self.app_log.open("xb",buffering=0) as out:
            self.app=subprocess.Popen([str(binary)],cwd=self.root,env=env,stdin=subprocess.DEVNULL,
                stdout=out,stderr=subprocess.STDOUT,start_new_session=True)
        self.app_bundle=target
        self.app_started=time.monotonic()
        self.hook=self.page=False
        self.ready_generation=0
        self.sent_at=0
        self.reload_pending=False
        self.log("개발 앱 실행: PID "+str(self.app.pid)+" · "+str(self.app_log))
        self.update("launching")

    def finish_build(self,observed_native):
        proc=self.build
        if proc is None:
            return
        code=proc.poll()
        if code is None:
            return
        target=self.current_build
        key=self.build_key
        self.build=self.current_build=self.build_key=None
        if key != observed_native:
            self.log("빌드 중 저장됨: 이전 후보는 실행하지 않음.")
            return
        if code:
            detail="빌드 실패 ({}): {}".format(code,target.parent/"build.log")
            self.log(detail+" · 실행 중인 앱은 그대로 둡니다.")
            self.update("build-error",detail)
            return
        try:
            manifest=plistlib.loads((target/"Contents/Info.plist").read_bytes())
            if manifest.get("CFBundleIdentifier")!=DEV_ID:
                raise RuntimeError("Candidate bundle ID differs")
            subprocess.run(["/usr/bin/codesign","--verify","--strict",str(target)],check=True,capture_output=True,timeout=8)
        except (OSError,ValueError,RuntimeError,subprocess.SubprocessError) as e:
            self.log("개발 번들 확인 실패: "+str(e))
            self.update("build-error",str(e))
            return
        self.rollback=self.last_good
        try:
            self.stop_child(self.app)
            self.app=None
            self.launch(target)
        except (OSError,ValueError,RuntimeError,subprocess.SubprocessError) as e:
            self.log("새 개발 앱을 실행하지 못함: "+str(e))
            self.update("launch-error",str(e))
            self.try_rollback()

    def try_rollback(self):
        old=self.rollback
        self.rollback=None
        if old is not None and old!=self.app_bundle:
            self.log("직전 개발 빌드로 복귀.")
            try:
                self.launch(old)
            except (OSError,ValueError,RuntimeError) as e:
                self.log("직전 빌드 복귀 실패: "+str(e))
                self.update("launch-error",str(e))

    def check_app(self):
        if self.app is None:
            return
        try:
            log=self.app_log.read_bytes()
        except OSError:
            log=b""
        self.hook=self.hook or b"MANDU_DEV_HOOK_READY" in log
        generations=log.count(b"MANDU_DEV_PAGE_READY generation=")
        if generations > self.ready_generation:
            self.ready_generation=generations
            if not self.page:
                self.page=True
                self.last_good=self.app_bundle
                self.rollback=None
                self.log("찐만두 화면 준비 완료.")
            if generations>self.ready_before_reload:
                self.sent_at=0
            self.update("running")
        code=self.app.poll()
        if code is not None:
            self.app=None
            if not self.page:
                detail="첫 화면 준비 전 앱 종료 ({})".format(code)
                self.log(detail)
                self.update("launch-error",detail)
                self.try_rollback()
            elif code==0:
                self.log("개발 앱이 종료되어 감시도 멈춥니다.")
                self.want_stop=True
            else:
                detail="개발 앱 종료 ({}) · 다음 네이티브 저장 때 다시 시도".format(code)
                self.log(detail)
                self.update("launch-error",detail)
            return
        if not self.page and time.monotonic()-self.app_started>READY_TIMEOUT:
            self.log("화면 준비 시간 초과. 앱 로그를 확인하세요.")
            self.stop_child(self.app)
            self.app=None
            self.update("launch-error","WKWebView 화면 준비 확인 실패")
            self.try_rollback()
            return
        if self.reload_pending and self.hook and self.page:
            self.reload_pending=False
            self.ready_before_reload=self.ready_generation
            try:
                self.app.send_signal(signal.SIGUSR1)
                self.sent_at=time.monotonic()
                self.log("웹만 다시 불러오기 요청. 개발 앱 PID 유지: "+str(self.app.pid))
                self.update("reloading")
            except ProcessLookupError:
                self.log("웹 새로고침 전에 앱이 종료되었습니다.")
        if self.sent_at and time.monotonic()-self.sent_at>READY_TIMEOUT:
            self.sent_at=0
            self.log("웹 새로고침의 화면 준비를 확인하지 못했습니다. 앱 로그를 확인하세요.")
            self.update("reload-error","새 WKWebView ready 미수신")

    def run(self):
        self.update("starting")
        self.log("찐만두 네이티브 개발 감시 시작: "+str(self.root))
        observed=None
        changed_at=0.
        try:
            while not self.want_stop:
                if read_json(self.state/"stop.json").get("session")==self.session:
                    break
                self.check_app()
                now=time.monotonic()
                native_key=tuple(stamp(self.root/n) for n in NATIVE)
                web_key=stamp(self.root/WEB)
                changes=(native_key,web_key)
                if changes != observed:
                    observed=changes
                    changed_at=now
                if now-changed_at>=DEBOUNCE:
                    self.verify_visible_edits(native_key,web_key)
                    if self.native_handled!=native_key and self.build is None and self.web_good:
                        self.native_handled=native_key
                        try:
                            self.start_build(native_key)
                        except (OSError,ValueError,RuntimeError) as e:
                            self.log("빌드 시작 오류: "+str(e))
                            self.update("build-error",str(e))
                self.finish_build(observed[0])
                time.sleep(POLL)
        finally:
            self.update("stopping")
            self.stop_child(self.build,group=True)
            self.stop_child(self.app)
            self.app=None
            self.update("stopped")
            self.log("개발 감시 중지. 다른 찐만두에는 영향 없음.")


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace",type=Path,default=Path(__file__).resolve().parent)
    parser.add_argument("command",choices=("start","run","stop","status"),nargs="?",default="run")
    parser.add_argument("--session",default=None,help=argparse.SUPPRESS)
    args=parser.parse_args()
    root=args.workspace.expanduser().resolve()
    if not all((root/n).is_file() for n in (*NATIVE,WEB)):
        parser.error("workspace must contain native/{ManduMain.swift, Info.plist, build.sh} and web/pet.html")
    state=root/".dev"
    safe_private_dir(state)
    lock=state/"runner.lock"
    if args.command=="status":
        info=read_json(state/"state.json")
        if watcher_active(lock):
            print(json.dumps(info,ensure_ascii=False,indent=2))
        else:
            print("찐만두 개발 실행 꺼짐 · 로그: "+str(state/"runner.log"))
        return 0
    if args.command=="stop":
        if not watcher_active(lock):
            print("찐만두 개발 실행이 꺼져 있습니다.")
            return 0
        info=read_json(state/"state.json")
        if not info.get("session") or info.get("state")=="stopped":
            print("감시 시작 중입니다. 잠시 뒤 stop을 다시 실행하세요.",file=sys.stderr)
            return 1
        save_json(state/"stop.json",{"session":info["session"]})
        print("현재 작업공간의 개발 앱 종료 요청 완료.")
        return 0
    if args.command=="start":
        if watcher_active(lock):
            print("찐만두 개발 실행이 이미 켜져 있습니다. · "+str(state/"runner.log"))
            return 0
        nonce=uuid4().hex
        with (state/"runner.log").open("ab",buffering=0) as out:
            worker=subprocess.Popen(
                [sys.executable,str(Path(__file__).resolve()),"--workspace",str(root),"run","--session",nonce],
                stdin=subprocess.DEVNULL,stdout=out,stderr=subprocess.STDOUT,cwd=root,start_new_session=True)
        deadline=time.monotonic()+3
        while time.monotonic()<deadline and worker.poll() is None:
            if read_json(state/"state.json").get("session")==nonce:
                print("찐만두 개발 실행 시작. 첫 빌드 후 네이티브 창이 열립니다. · "+str(state/"runner.log"))
                return 0
            time.sleep(.10)
        if watcher_active(lock):
            print("찐만두 개발 감시가 켜져 있습니다. · "+str(state/"runner.log"))
            return 0
        print("찐만두 개발 감시 시작 실패 · "+str(state/"runner.log"),file=sys.stderr)
        return 1
    with lock.open("a+b") as hold:
        try:
            fcntl.flock(hold,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:
            print("찐만두 개발 실행이 이미 켜져 있습니다.",flush=True)
            return 0
        runner=Runner(root,state,args.session or uuid4().hex)
        def finish(*_):
            runner.want_stop=True
        signal.signal(signal.SIGINT,finish)
        signal.signal(signal.SIGTERM,finish)
        runner.run()
    return 0

if __name__=="__main__":
    raise SystemExit(main())
