"""Disposable loopback fixture. Never touches a user's OpenList config or cloud."""
import json
import os
import pathlib
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request

binary = os.path.abspath(sys.argv[1])
base = "http://127.0.0.1:15847"
auth = {}
def request(path, body=None, headers=None, method=None):
    req = urllib.request.Request(base + path, body, headers or {}, method=method)
    return urllib.request.urlopen(req,timeout=12)

def post(path, payload):
    with request("/api/" + path, json.dumps(payload).encode(),
                 {**auth, "Content-Type":"application/json"}) as r:
        result = json.load(r)
    assert result["code"] == 200, (path, result.get("message"))
    return result.get("data")

with tempfile.TemporaryDirectory() as home:
    data = pathlib.Path(home) / "data"
    blobs = pathlib.Path(home) / "blobs"
    blobs.mkdir()
    password = secrets.token_hex(20)
    subprocess.run([binary,"admin","--data",str(data)],capture_output=True)
    cfg = data / "config.json"
    config = json.loads(cfg.read_text())
    config["scheme"].update({"address":"127.0.0.1","http_port":15847})
    cfg.write_text(json.dumps(config))
    proc = subprocess.Popen([binary,"server","--data",str(data)],cwd=home,
                            stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,
                            env={**os.environ,"OPENLIST_ADMIN_PASSWORD":password})
    try:
        for i in range(100):
            try:
                with request("/ping") as r:
                    if r.status == 200: break
            except OSError:
                time.sleep(.1)
        else: raise RuntimeError("fixture startup timeout")
        subprocess.run([binary,"admin","set",password,"--data",str(data)],capture_output=True,check=True)
        auth["Authorization"] = post("auth/login",{"username":"admin","password":password})["token"]
        for driver, mount, addition in [
            ("Local","/raw",{"root_folder_path":str(blobs),"thumbnail":False,"mkdir_perm":"755"}),
            ("Crypt","/photos",{"remote_path":"/raw","password":secrets.token_hex(20),
             "filename_encryption":"standard","directory_name_encryption":"true",
             "filename_encoding":"base64","encrypted_suffix":".bin","salt":"fixture","thumbnail":False})]:
            post("admin/storage/create",{"mount_path":mount,"driver":driver,"enable_sign":True,
                "webdav_policy":"native_proxy","addition":json.dumps(addition)})
        name="照片 #1+100%.jpg"
        path=urllib.parse.quote("/photos/"+name)
        raw=secrets.token_bytes(277777)
        # Seed the throwaway test fixture only. Mobile apps contain no upload path.
        with request("/api/fs/put",raw,{**auth,"File-Path":path,"As-Task":"false"},"PUT") as r:
            assert json.load(r)["code"] == 200
        initial={f.name:f.read_bytes() for f in blobs.iterdir() if f.is_file()}
        assert initial and name not in initial and raw not in initial.values()
        listing=post("fs/list",{"path":"/photos","page":1,"per_page":100,"refresh":True,"password":""})
        item=listing["content"][0]
        assert item["name"] == name and item["size"] == len(raw)
        url="/p"+path+"?"+urllib.parse.urlencode({"force":"1","d":"1","sign":item.get("sign","")})
        for start,end in [(0,98303),(100000,104095)]:
            with request(url,headers={"Range":f"bytes={start}-{end}"}) as r:
                assert r.status == 206 and r.read() == raw[start:end+1]
        assert initial == {f.name:f.read_bytes() for f in blobs.iterdir() if f.is_file()}
        print("PASS Crypt list + signed Range + seek + ciphertext unchanged")
    finally:
        proc.terminate()
        try: proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
